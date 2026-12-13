package client

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

const tusTestKey = "bdk_tus_test_key_0123456789abcdefABCDEF" // pragma: allowlist secret

type tusUpload struct {
	length int64
	data   []byte
	meta   map[string]string
}

// tusServer implements the subset of tus 1.0.0 branchDAM serves on the
// agent mount, keeping uploads in memory.
type tusServer struct {
	t *testing.T

	mu      sync.Mutex
	uploads map[string]*tusUpload
	nextID  int
	// result headers for the completing PATCH; nodeUUID "" sends none.
	nodeUUID, status, blake3 string
	// relativePath, when set, is sent raw as X-Relative-Path.
	relativePath string
	// patchDone receives once per PATCH after its body has been stored.
	patchDone chan struct{}
}

func newTusServer(t *testing.T) (*tusServer, *httptest.Server) {
	t.Helper()
	ts := &tusServer{
		t:         t,
		uploads:   map[string]*tusUpload{},
		nodeUUID:  "0190f1a2-3b4c-7d5e-8f6a-1b2c3d4e5f60",
		status:    "UPLOADED",
		patchDone: make(chan struct{}, 16),
	}
	srv := httptest.NewServer(http.HandlerFunc(ts.serve))
	t.Cleanup(srv.Close)
	return ts, srv
}

func decodeTusMetadata(t *testing.T, h string) map[string]string {
	t.Helper()
	out := map[string]string{}
	for _, pair := range strings.Split(h, ",") {
		k, v, _ := strings.Cut(strings.TrimSpace(pair), " ")
		dec, err := base64.StdEncoding.DecodeString(v)
		if err != nil {
			t.Errorf("metadata %q: value is not base64: %v", k, err)
		}
		out[k] = string(dec)
	}
	return out
}

func (ts *tusServer) serve(w http.ResponseWriter, r *http.Request) {
	if r.Header.Get("X-API-Key") != tusTestKey {
		ts.t.Errorf("%s %s: X-API-Key = %q", r.Method, r.URL.Path, r.Header.Get("X-API-Key"))
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	if r.Header.Get("Tus-Resumable") != "1.0.0" {
		ts.t.Errorf("%s %s: Tus-Resumable = %q", r.Method, r.URL.Path, r.Header.Get("Tus-Resumable"))
	}
	if r.Header.Get("X-Signature") != "" {
		ts.t.Errorf("%s %s: tus requests must not be signed", r.Method, r.URL.Path)
	}
	w.Header().Set("Tus-Resumable", "1.0.0")

	if r.Method == http.MethodPost && r.URL.Path == tusPath {
		length, err := strconv.ParseInt(r.Header.Get("Upload-Length"), 10, 64)
		if err != nil {
			http.Error(w, "bad Upload-Length", http.StatusBadRequest)
			return
		}
		ts.mu.Lock()
		ts.nextID++
		id := fmt.Sprintf("u%d", ts.nextID)
		ts.uploads[id] = &tusUpload{length: length, meta: decodeTusMetadata(ts.t, r.Header.Get("Upload-Metadata"))}
		ts.mu.Unlock()
		w.Header().Set("Location", tusPath+"/"+id) // relative, as branchDAM may send it
		w.WriteHeader(http.StatusCreated)
		return
	}

	id, ok := strings.CutPrefix(r.URL.Path, tusPath+"/")
	ts.mu.Lock()
	up := ts.uploads[id]
	ts.mu.Unlock()
	if !ok || up == nil {
		http.Error(w, "unknown upload", http.StatusNotFound)
		return
	}

	switch r.Method {
	case http.MethodHead:
		ts.mu.Lock()
		w.Header().Set("Upload-Offset", strconv.Itoa(len(up.data)))
		ts.mu.Unlock()
		w.WriteHeader(http.StatusOK)
	case http.MethodDelete:
		ts.mu.Lock()
		delete(ts.uploads, id)
		ts.mu.Unlock()
		w.WriteHeader(http.StatusNoContent)
	case http.MethodPatch:
		defer func() { ts.patchDone <- struct{}{} }()
		if ct := r.Header.Get("Content-Type"); ct != "application/offset+octet-stream" {
			ts.t.Errorf("PATCH Content-Type = %q", ct)
		}
		if slices.Contains(r.TransferEncoding, "chunked") {
			ts.t.Errorf("PATCH sent chunked")
		}
		offset, err := strconv.ParseInt(r.Header.Get("Upload-Offset"), 10, 64)
		ts.mu.Lock()
		have := int64(len(up.data))
		ts.mu.Unlock()
		if err != nil || offset != have {
			http.Error(w, "offset mismatch", http.StatusConflict)
			return
		}
		if r.ContentLength != up.length-offset {
			ts.t.Errorf("PATCH Content-Length = %d, want %d", r.ContentLength, up.length-offset)
		}
		body, _ := io.ReadAll(r.Body) // keeps what arrived before an interruption
		ts.mu.Lock()
		up.data = append(up.data, body...)
		done := int64(len(up.data)) == up.length
		ts.mu.Unlock()
		if done && ts.nodeUUID != "" {
			w.Header().Set("X-Node-Uuid", ts.nodeUUID)
			w.Header().Set("X-Upload-Status", ts.status)
			if ts.blake3 != "" {
				w.Header().Set("X-Blake3-Hash", ts.blake3)
			}
			if ts.relativePath != "" {
				w.Header().Set("X-Relative-Path", ts.relativePath)
			}
		}
		w.Header().Set("Upload-Offset", strconv.Itoa(int(offset)+len(body)))
		w.WriteHeader(http.StatusNoContent)
	default:
		w.WriteHeader(http.StatusMethodNotAllowed)
	}
}

func (ts *tusServer) upload(id string) *tusUpload {
	ts.mu.Lock()
	defer ts.mu.Unlock()
	return ts.uploads[id]
}

func newTusClient(baseURL string) *Client {
	return New(Config{BaseURL: baseURL, APIKey: tusTestKey, AgentID: "agent-1"})
}

func randomBytes(t *testing.T, n int) []byte {
	t.Helper()
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		t.Fatal(err)
	}
	return b
}

const tusTestHash = "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262" // pragma: allowlist secret

func TestTusCreate_Metadata(t *testing.T) {
	ts, srv := newTusServer(t)
	c := newTusClient(srv.URL)
	sph := strings.Repeat("ab", 32)

	uploadURL, err := c.TusCreate(context.Background(), 1234, "IMG 0001.dng", UploadOptions{
		CameraModel:    "Pixel 9 Pro",
		CapturedAtUnix: 1700000000,
		Blake3Hash:     tusTestHash,
		SourcePathHash: strings.ToUpper(sph),
		FastHash:       "ignored",
	})
	if err != nil {
		t.Fatalf("TusCreate: %v", err)
	}
	if want := srv.URL + tusPath + "/u1"; uploadURL != want {
		t.Fatalf("upload URL = %q, want %q (relative Location resolved against the base URL)", uploadURL, want)
	}
	up := ts.upload("u1")
	if up.length != 1234 {
		t.Fatalf("Upload-Length = %d", up.length)
	}
	want := map[string]string{
		"filename":       "IMG 0001.dng",
		"cameraModel":    "Pixel 9 Pro",
		"capturedAt":     "1700000000",
		"blake3":         tusTestHash,
		"sourcePathHash": sph,
	}
	if len(up.meta) != len(want) {
		t.Fatalf("metadata = %v, want %v", up.meta, want)
	}
	for k, v := range want {
		if up.meta[k] != v {
			t.Errorf("metadata %s = %q, want %q", k, up.meta[k], v)
		}
	}

	if _, err := c.TusCreate(context.Background(), 5, "a.jpg", UploadOptions{}); err != nil {
		t.Fatalf("TusCreate (no options): %v", err)
	}
	if got := ts.upload("u2").meta; len(got) != 1 || got["filename"] != "a.jpg" {
		t.Fatalf("empty options not omitted: metadata = %v", got)
	}
}

func TestTusCreate_InvalidInput(t *testing.T) {
	_, srv := newTusServer(t)
	c := newTusClient(srv.URL)
	if _, err := c.TusCreate(context.Background(), 5, "a.jpg", UploadOptions{SourcePathHash: "not-hex"}); err == nil {
		t.Fatal("invalid SourcePathHash accepted")
	}
	if _, err := c.TusCreate(context.Background(), 5, "", UploadOptions{}); err == nil {
		t.Fatal("empty filename accepted")
	}
}

// failingReader returns its data up to failAt, then an error.
type failingReader struct {
	r      io.Reader
	left   int
	failed bool
}

func (f *failingReader) Read(p []byte) (int, error) {
	if f.left <= 0 {
		f.failed = true
		return 0, errors.New("simulated connection drop")
	}
	if len(p) > f.left {
		p = p[:f.left]
	}
	n, err := f.r.Read(p)
	f.left -= n
	return n, err
}

func TestTusInterruptAndResume(t *testing.T) {
	ts, srv := newTusServer(t)
	c := newTusClient(srv.URL)
	ctx := context.Background()
	file := randomBytes(t, 1<<20)
	size := int64(len(file))

	uploadURL, err := c.TusCreate(ctx, size, "clip.mp4", UploadOptions{})
	if err != nil {
		t.Fatalf("TusCreate: %v", err)
	}

	fr := &failingReader{r: bytes.NewReader(file), left: 600 << 10}
	_, err = c.TusPatch(ctx, uploadURL, fr, 0, size, UploadOptions{})
	var ce *ClientError
	if !errors.As(err, &ce) || ce.Code != CodeNetworkError {
		t.Fatalf("interrupted TusPatch err = %v, want a network error", err)
	}
	select {
	case <-ts.patchDone:
	case <-time.After(5 * time.Second):
		t.Fatal("server never finished the interrupted PATCH")
	}

	offset, err := c.TusOffset(ctx, uploadURL)
	if err != nil {
		t.Fatalf("TusOffset: %v", err)
	}
	if held := int64(len(ts.upload("u1").data)); offset != held {
		t.Fatalf("TusOffset = %d, server holds %d bytes", offset, held)
	}
	if offset <= 0 || offset >= size {
		t.Fatalf("offset after interruption = %d, want 0 < offset < %d", offset, size)
	}

	var lastSent, lastTotal int64
	res, err := c.TusPatch(ctx, uploadURL, bytes.NewReader(file[offset:]), offset, size, UploadOptions{
		ProgressFn: func(sent, total int64) { lastSent, lastTotal = sent, total },
	})
	if err != nil {
		t.Fatalf("resumed TusPatch: %v", err)
	}
	if res.NodeUUID == "" {
		t.Fatal("no node UUID on completion")
	}
	if lastSent != size || lastTotal != size {
		t.Fatalf("progress ended at %d/%d, want absolute %d/%d", lastSent, lastTotal, size, size)
	}
	if !bytes.Equal(ts.upload("u1").data, file) {
		t.Fatal("server-side bytes differ from the file")
	}
}

func TestTusPatch_CompletionResult(t *testing.T) {
	for _, tc := range []struct {
		status string
		dedup  bool
	}{{"UPLOADED", false}, {"DEDUPLICATED", true}} {
		t.Run(tc.status, func(t *testing.T) {
			ts, srv := newTusServer(t)
			ts.status = tc.status
			ts.blake3 = strings.ToUpper(tusTestHash) // case is not a different digest
			c := newTusClient(srv.URL)
			ctx := context.Background()
			uploadURL, err := c.TusCreate(ctx, 4, "a.jpg", UploadOptions{})
			if err != nil {
				t.Fatal(err)
			}
			res, err := c.TusPatch(ctx, uploadURL, strings.NewReader("data"), 0, 4, UploadOptions{Blake3Hash: tusTestHash})
			if err != nil {
				t.Fatalf("TusPatch: %v", err)
			}
			if res.NodeUUID != ts.nodeUUID || res.Status != tc.status || res.Blake3Hash != ts.blake3 || res.IsDedup != tc.dedup {
				t.Fatalf("result = %+v", res)
			}
		})
	}
}

// TestTusPatch_RelativePath: X-Relative-Path is unescaped per segment; an
// absent header or one that does not unescape leaves RelativePath empty and
// does not fail the upload.
func TestTusPatch_RelativePath(t *testing.T) {
	cases := map[string]struct{ header, want string }{
		"escaped segments": {header: "2025/a%20b/c.MOV", want: "2025/a b/c.MOV"},
		"missing":          {header: "", want: ""},
		"invalid escape":   {header: "2025/a%zzb/c.MOV", want: ""},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			ts, srv := newTusServer(t)
			ts.blake3 = tusTestHash
			ts.relativePath = tc.header
			c := newTusClient(srv.URL)
			ctx := context.Background()
			uploadURL, err := c.TusCreate(ctx, 4, "c.MOV", UploadOptions{})
			if err != nil {
				t.Fatal(err)
			}
			res, err := c.TusPatch(ctx, uploadURL, strings.NewReader("data"), 0, 4, UploadOptions{Blake3Hash: tusTestHash})
			if err != nil {
				t.Fatalf("TusPatch: %v", err)
			}
			if res.RelativePath != tc.want {
				t.Fatalf("RelativePath = %q, want %q", res.RelativePath, tc.want)
			}
			if res.NodeUUID != ts.nodeUUID {
				t.Fatalf("result = %+v", res)
			}
		})
	}
}

func TestTusPatch_UnverifiedCompletion(t *testing.T) {
	cases := map[string]struct {
		nodeUUID, blake3 string
		wantCode         string
		wantIs           error
	}{
		"hash missing":      {nodeUUID: "n", blake3: "", wantCode: CodeHashMismatch},
		"hash different":    {nodeUUID: "n", blake3: strings.Repeat("0", 64), wantCode: CodeHashMismatch},
		"no result headers": {nodeUUID: "", wantIs: ErrTusResultUnknown},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			ts, srv := newTusServer(t)
			ts.nodeUUID, ts.blake3 = tc.nodeUUID, tc.blake3
			c := newTusClient(srv.URL)
			ctx := context.Background()
			uploadURL, err := c.TusCreate(ctx, 4, "a.jpg", UploadOptions{})
			if err != nil {
				t.Fatal(err)
			}
			res, err := c.TusPatch(ctx, uploadURL, strings.NewReader("data"), 0, 4, UploadOptions{Blake3Hash: tusTestHash})
			if res != nil {
				t.Fatalf("result returned alongside an unverified completion: %+v", res)
			}
			if tc.wantIs != nil {
				if !errors.Is(err, tc.wantIs) {
					t.Fatalf("err = %v, want %v", err, tc.wantIs)
				}
				return
			}
			var ce *ClientError
			if !errors.As(err, &ce) || ce.Code != tc.wantCode {
				t.Fatalf("err = %v, want code %s", err, tc.wantCode)
			}
		})
	}
}

// TestTusPatch_DeduplicatedHashMismatchOrEmpty: a DEDUPLICATED tus completion answer
// whose BLAKE3 differs from the client hash or is empty (issue #401) is accepted as already present.
func TestTusPatch_DeduplicatedHashMismatchOrEmpty(t *testing.T) {
	cases := map[string]struct {
		status string
		blake3 string
	}{
		"status DEDUPLICATED with different hash": {status: "DEDUPLICATED", blake3: "different_hash"},
		"status DEDUPLICATED with empty hash":     {status: "DEDUPLICATED", blake3: ""},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			ts, srv := newTusServer(t)
			ts.nodeUUID, ts.blake3, ts.status = "dedup-node-uuid", tc.blake3, tc.status
			c := newTusClient(srv.URL)
			ctx := context.Background()
			uploadURL, err := c.TusCreate(ctx, 4, "a.jpg", UploadOptions{})
			if err != nil {
				t.Fatal(err)
			}
			res, err := c.TusPatch(ctx, uploadURL, strings.NewReader("data"), 0, 4, UploadOptions{Blake3Hash: tusTestHash})
			if err != nil {
				t.Fatalf("TusPatch unexpected error: %v", err)
			}
			if !res.IsDedup {
				t.Fatal("expected IsDedup to be true")
			}
			if res.NodeUUID != "dedup-node-uuid" {
				t.Fatalf("NodeUUID = %q, want %q", res.NodeUUID, "dedup-node-uuid")
			}
		})
	}
}

func TestTusStatusErrors(t *testing.T) {
	longBody := strings.Repeat("x", 2*MaxErrorBodyBytes)
	cases := []struct {
		status   int
		wantIs   error
		wantCode string
	}{
		{http.StatusNotFound, ErrTusUploadGone, CodeNetworkError},
		{http.StatusGone, ErrTusUploadGone, CodeNetworkError},
		{http.StatusConflict, ErrTusOffsetMismatch, CodeNetworkError},
		{http.StatusBadRequest, ErrTusUploadRejected, CodeNetworkError},
		{http.StatusForbidden, ErrTusUploadRejected, CodeNetworkError}, // not AUTH_FAILED
		{http.StatusRequestEntityTooLarge, ErrTusUploadRejected, CodeNetworkError},
		{http.StatusTooManyRequests, nil, CodeNetworkError},
		{http.StatusServiceUnavailable, nil, CodeNetworkError},
		{http.StatusUnauthorized, nil, CodeAuthFailed},
	}
	sentinels := []error{ErrTusUploadGone, ErrTusOffsetMismatch, ErrTusUploadRejected, ErrTusResultUnknown}

	for _, tc := range cases {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.Copy(io.Discard, r.Body)
			http.Error(w, longBody, tc.status)
		}))
		t.Cleanup(srv.Close)
		c := newTusClient(srv.URL)
		ctx := context.Background()
		uploadURL := srv.URL + tusPath + "/u1"

		calls := map[string]func() error{
			"POST": func() error { _, err := c.TusCreate(ctx, 4, "a.jpg", UploadOptions{}); return err },
			"HEAD": func() error { _, err := c.TusOffset(ctx, uploadURL); return err },
			"PATCH": func() error {
				_, err := c.TusPatch(ctx, uploadURL, strings.NewReader("data"), 0, 4, UploadOptions{})
				return err
			},
			"DELETE": func() error { return c.TusDelete(ctx, uploadURL) },
		}
		for method, call := range calls {
			t.Run(fmt.Sprintf("%d %s", tc.status, method), func(t *testing.T) {
				err := call()
				var ce *ClientError
				if !errors.As(err, &ce) {
					t.Fatalf("err = %v, want *ClientError", err)
				}
				if ce.StatusCode != tc.status || ce.Code != tc.wantCode {
					t.Fatalf("StatusCode/Code = %d/%s, want %d/%s", ce.StatusCode, ce.Code, tc.status, tc.wantCode)
				}
				for _, s := range sentinels {
					if errors.Is(err, s) != (s == tc.wantIs) {
						t.Fatalf("errors.Is(err, %v) = %v", s, errors.Is(err, s))
					}
				}
				if len(ce.Body) > MaxErrorBodyBytes {
					t.Fatalf("Body is %d bytes, want at most %d", len(ce.Body), MaxErrorBodyBytes)
				}
				if method != "HEAD" && ce.Body == "" {
					t.Fatal("response body not kept on the error")
				}
			})
		}
	}
}

func TestTusDelete(t *testing.T) {
	ts, srv := newTusServer(t)
	c := newTusClient(srv.URL)
	ctx := context.Background()
	uploadURL, err := c.TusCreate(ctx, 4, "a.jpg", UploadOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if err := c.TusDelete(ctx, uploadURL); err != nil {
		t.Fatalf("TusDelete: %v", err)
	}
	if ts.upload("u1") != nil {
		t.Fatal("upload still present after DELETE")
	}
	if _, err := c.TusOffset(ctx, uploadURL); !errors.Is(err, ErrTusUploadGone) {
		t.Fatalf("TusOffset after DELETE err = %v, want ErrTusUploadGone", err)
	}
}

func TestTusRefusesOtherHost(t *testing.T) {
	var hits int
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { hits++ }))
	t.Cleanup(other.Close)
	_, srv := newTusServer(t)
	c := newTusClient(srv.URL)
	ctx := context.Background()
	foreign := other.URL + tusPath + "/u1"

	if _, err := c.TusOffset(ctx, foreign); err == nil {
		t.Fatal("TusOffset sent to another host")
	}
	if _, err := c.TusPatch(ctx, foreign, strings.NewReader("data"), 0, 4, UploadOptions{}); err == nil {
		t.Fatal("TusPatch sent to another host")
	}
	if err := c.TusDelete(ctx, foreign); err == nil {
		t.Fatal("TusDelete sent to another host")
	}
	if hits != 0 {
		t.Fatalf("the other host got %d requests carrying the API key", hits)
	}
}

// TestTusCreateRefusesForeignLocation: a create answer whose Location
// points at another host is not followed.
func TestTusCreateRefusesForeignLocation(t *testing.T) {
	var hits int
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { hits++ }))
	t.Cleanup(other.Close)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Location", other.URL+tusPath+"/u1")
		w.WriteHeader(http.StatusCreated)
	}))
	t.Cleanup(srv.Close)
	c := newTusClient(srv.URL)

	uploadURL, err := c.TusCreate(context.Background(), 4, "a.jpg", UploadOptions{})
	var ce *ClientError
	if !errors.As(err, &ce) || ce.Code != CodeInvalidInput {
		t.Fatalf("TusCreate = %q, %v; want CodeInvalidInput", uploadURL, err)
	}
	if hits != 0 {
		t.Fatalf("the other host got %d requests", hits)
	}
}

// TestTusRefusesPathOutsideMount: an upload URL on the right host but
// outside the tus mount (another agent route) is refused before sending.
func TestTusRefusesPathOutsideMount(t *testing.T) {
	var hits int
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { hits++ }))
	t.Cleanup(srv.Close)
	c := newTusClient(srv.URL)
	ctx := context.Background()

	for _, target := range []string{
		srv.URL + "/api/v1/agent/upload",
		srv.URL + tusPath,
		srv.URL + tusPath + "x/u1",
		srv.URL + tusPath + "/%2e%2e/upload",
		"/api/v1/agent/upload",
	} {
		if _, err := c.TusOffset(ctx, target); err == nil {
			t.Errorf("TusOffset(%s) sent", target)
		}
		if _, err := c.TusPatch(ctx, target, strings.NewReader("data"), 0, 4, UploadOptions{}); err == nil {
			t.Errorf("TusPatch(%s) sent", target)
		}
		if err := c.TusDelete(ctx, target); err == nil {
			t.Errorf("TusDelete(%s) sent", target)
		}
	}
	if hits != 0 {
		t.Fatalf("the server got %d requests outside the tus mount", hits)
	}
}

// TestTusPatchRefusalRevertsKey: a PATCH refused on a freshly adopted key
// is not replayed, but the 401 reaches observeAuth and the client goes back
// to the old key. A HEAD refused the same way is retried once with it.
func TestTusPatchRefusalRevertsKey(t *testing.T) {
	k1, k2 := randomKey(t), randomKey(t)
	rs, srv := newRotationServer(t, k1, k2)
	rs.failNext[k2] = http.StatusServiceUnavailable
	c := newRotationClient(srv.URL, k1, func(context.Context, string) error { return nil })
	handshake(t, c)
	if c.currentKey() != k2 {
		t.Fatal("client should be on the stored rotated key")
	}

	rs.mu.Lock()
	rs.refuse[k2] = true
	rs.mu.Unlock()
	uploadURL := srv.URL + tusPath + "/u1"
	_, err := c.TusPatch(context.Background(), uploadURL, strings.NewReader("data"), 0, 4, UploadOptions{})
	var ce *ClientError
	if !errors.As(err, &ce) || ce.StatusCode != http.StatusUnauthorized || ce.Code != CodeAuthFailed {
		t.Fatalf("TusPatch err = %v, want 401 AUTH_FAILED", err)
	}
	if c.currentKey() != k1 {
		t.Fatal("refused PATCH did not revert the client to the old key")
	}
	entries := rs.entries()
	if got := entries[len(entries)-1]; got != tusPath+"/u1 k2" {
		t.Fatalf("last request = %q: the PATCH must not be replayed", got)
	}

	// Put the client back on k2 as an adoption in flight and check HEAD is retried.
	k3 := randomKey(t)
	rs2, srv2 := newRotationServer(t, k1, k3)
	rs2.failNext[k3] = http.StatusServiceUnavailable
	c2 := newRotationClient(srv2.URL, k1, func(context.Context, string) error { return nil })
	handshake(t, c2)
	rs2.mu.Lock()
	rs2.refuse[k3] = true
	rs2.mu.Unlock()
	offset, err := c2.TusOffset(context.Background(), srv2.URL+tusPath+"/u1")
	if err != nil || offset != 0 {
		t.Fatalf("TusOffset = (%d, %v), want a retry on the old key", offset, err)
	}
	entries = rs2.entries()
	if !slices.Equal(entries[len(entries)-2:], []string{tusPath + "/u1 k2", tusPath + "/u1 k1"}) {
		t.Fatalf("HEAD requests = %v, want refused on the new key then retried on the old", entries)
	}
}

// TestTusPatch_PartialNoContent: a 204 whose Upload-Offset is short of the
// length did not complete the upload and must not read as committed.
func TestTusPatch_PartialNoContent(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		w.Header().Set("Upload-Offset", "2")
		w.WriteHeader(http.StatusNoContent)
	}))
	t.Cleanup(srv.Close)
	c := newTusClient(srv.URL)
	_, err := c.TusPatch(context.Background(), srv.URL+tusPath+"/u1", strings.NewReader("data"), 0, 4, UploadOptions{})
	if !errors.Is(err, ErrTusOffsetMismatch) || errors.Is(err, ErrTusResultUnknown) {
		t.Fatalf("err = %v, want ErrTusOffsetMismatch", err)
	}
}
