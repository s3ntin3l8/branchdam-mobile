package engine

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

const tusMount = "/api/v1/agent/uploads/tus"

// tusTestThreshold stands in for tusThresholdBytes so the tests send
// kilobytes, not 64 MiB.
const tusTestThreshold = 1024

type fakeTusUpload struct {
	length int64
	data   []byte
	meta   map[string]string
}

// tusServer is a mock agent server that speaks the tus subset the engine
// uses (POST, HEAD, PATCH, DELETE under tusMount), plus check-content and
// the one-shot /upload route.
type tusServer struct {
	mu      sync.Mutex
	uploads map[string]*fakeTusUpload
	nextID  int

	creates, heads, deletes, streamUploads int
	patchOffsets                           []int64 // Upload-Offset of every PATCH
	patchBodies                            []int64 // bytes the server read per PATCH
	deleted                                []string

	// cutNextPatch, when > 0, makes the next PATCH store that many bytes
	// and then drop the connection mid-body.
	cutNextPatch int64
	// onPatch, when set, answers a PATCH before the default handling;
	// true means it did.
	onPatch func(w http.ResponseWriter, r *http.Request) bool
	// staleHeads makes that many HEADs report offset 0 whatever the
	// upload holds (a server that answered before a commit landed).
	staleHeads int
	// omitResult completes uploads without the X-Node-Uuid /
	// X-Blake3-Hash result headers (a recovered upload).
	omitResult bool

	// checkContent answers the nth (1-based) check-content call; nil
	// answers "not found".
	checkContent func(n int) client.ContentCheckResult
	checkCalls   int
}

func newTusServer() *tusServer {
	return &tusServer{uploads: map[string]*fakeTusUpload{}}
}

// tusStats is a copy of the server's counters, taken under its lock (the
// race detector does not see the HTTP round trip as synchronisation).
type tusStats struct {
	creates, heads, deletes, streamUploads, checkCalls int
	patchOffsets, patchBodies                          []int64
	deleted                                            []string
}

func (s *tusServer) snap() tusStats {
	s.mu.Lock()
	defer s.mu.Unlock()
	return tusStats{
		creates: s.creates, heads: s.heads, deletes: s.deletes,
		streamUploads: s.streamUploads, checkCalls: s.checkCalls,
		patchOffsets: append([]int64(nil), s.patchOffsets...),
		patchBodies:  append([]int64(nil), s.patchBodies...),
		deleted:      append([]string(nil), s.deleted...),
	}
}

func (st tusStats) tusRequests() int {
	return st.creates + st.heads + len(st.patchOffsets) + st.deletes
}

// addUpload registers an upload the server already holds (as if created
// by an earlier run) and returns its path.
func (s *tusServer) addUpload(length int64, data []byte) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.nextID++
	id := fmt.Sprintf("u%d", s.nextID)
	s.uploads[id] = &fakeTusUpload{length: length, data: append([]byte(nil), data...), meta: map[string]string{}}
	return tusMount + "/" + id
}

// uploadData returns a copy of the bytes the server holds for the upload
// at path, or nil if it does not know it.
func (s *tusServer) uploadData(path string) []byte {
	s.mu.Lock()
	defer s.mu.Unlock()
	u := s.uploads[strings.TrimPrefix(path, tusMount+"/")]
	if u == nil {
		return nil
	}
	return append([]byte{}, u.data...)
}

func parseTusMetadata(raw string) map[string]string {
	out := map[string]string{}
	for _, pair := range strings.Split(raw, ",") {
		k, v, _ := strings.Cut(strings.TrimSpace(pair), " ")
		dec, _ := base64.StdEncoding.DecodeString(v)
		out[k] = string(dec)
	}
	return out
}

func (s *tusServer) handler(w http.ResponseWriter, r *http.Request) {
	switch {
	case r.URL.Path == "/api/v1/agent/check-content":
		s.mu.Lock()
		s.checkCalls++
		n := s.checkCalls
		fn := s.checkContent
		s.mu.Unlock()
		res := client.ContentCheckResult{}
		if fn != nil {
			res = fn(n)
		}
		_ = json.NewEncoder(w).Encode(res)
	case r.URL.Path == "/api/v1/agent/upload":
		body, _ := io.ReadAll(r.Body)
		s.mu.Lock()
		s.streamUploads++
		s.mu.Unlock()
		w.WriteHeader(http.StatusCreated)
		_ = json.NewEncoder(w).Encode(client.UploadResponse{
			OK: true, NodeUUID: "stream-node", Blake3Hash: blake3Hex(body),
		})
	case r.URL.Path == tusMount && r.Method == http.MethodPost:
		length, err := strconv.ParseInt(r.Header.Get("Upload-Length"), 10, 64)
		if err != nil {
			http.Error(w, "bad Upload-Length", http.StatusBadRequest)
			return
		}
		s.mu.Lock()
		s.creates++
		s.nextID++
		id := fmt.Sprintf("u%d", s.nextID)
		s.uploads[id] = &fakeTusUpload{length: length, meta: parseTusMetadata(r.Header.Get("Upload-Metadata"))}
		s.mu.Unlock()
		w.Header().Set("Location", tusMount+"/"+id)
		w.WriteHeader(http.StatusCreated)
	case strings.HasPrefix(r.URL.Path, tusMount+"/"):
		s.handleUpload(w, r, strings.TrimPrefix(r.URL.Path, tusMount+"/"))
	default:
		http.NotFound(w, r)
	}
}

func (s *tusServer) handleUpload(w http.ResponseWriter, r *http.Request, id string) {
	s.mu.Lock()
	u := s.uploads[id]
	switch r.Method {
	case http.MethodHead:
		s.heads++
		if u == nil {
			s.mu.Unlock()
			w.WriteHeader(http.StatusNotFound)
			return
		}
		offset := int64(len(u.data))
		if s.staleHeads > 0 {
			s.staleHeads--
			offset = 0
		}
		s.mu.Unlock()
		w.Header().Set("Upload-Offset", strconv.FormatInt(offset, 10))
		w.Header().Set("Upload-Length", strconv.FormatInt(u.length, 10))
		w.WriteHeader(http.StatusOK)
		return
	case http.MethodDelete:
		s.deletes++
		s.deleted = append(s.deleted, id)
		delete(s.uploads, id)
		s.mu.Unlock()
		w.WriteHeader(http.StatusNoContent)
		return
	case http.MethodPatch:
	default:
		s.mu.Unlock()
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}

	// PATCH
	offset, _ := strconv.ParseInt(r.Header.Get("Upload-Offset"), 10, 64)
	s.patchOffsets = append(s.patchOffsets, offset)
	s.patchBodies = append(s.patchBodies, 0)
	idx := len(s.patchBodies) - 1
	cut := s.cutNextPatch
	s.cutNextPatch = 0
	onPatch := s.onPatch
	s.mu.Unlock()

	if onPatch != nil && onPatch(w, r) {
		return
	}
	if u == nil {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	s.mu.Lock()
	held := int64(len(u.data))
	s.mu.Unlock()
	if offset != held {
		w.WriteHeader(http.StatusConflict)
		return
	}
	if cut > 0 {
		buf := make([]byte, cut)
		n, _ := io.ReadFull(r.Body, buf)
		s.mu.Lock()
		u.data = append(u.data, buf[:n]...)
		s.patchBodies[idx] = int64(n)
		s.mu.Unlock()
		conn, _, err := w.(http.Hijacker).Hijack()
		if err == nil {
			_ = conn.Close()
		}
		return
	}
	body, _ := io.ReadAll(r.Body)
	s.mu.Lock()
	s.patchBodies[idx] = int64(len(body))
	u.data = append(u.data, body...)
	held = int64(len(u.data))
	complete := held == u.length
	omit := s.omitResult
	got := blake3Hex(u.data)
	s.mu.Unlock()

	w.Header().Set("Upload-Offset", strconv.FormatInt(held, 10))
	if complete && !omit {
		if want := u.meta["blake3"]; want != "" && want != got {
			http.Error(w, "blake3 mismatch", http.StatusBadRequest)
			return
		}
		w.Header().Set("X-Node-Uuid", "tus-node-"+id)
		w.Header().Set("X-Blake3-Hash", got)
		w.Header().Set("X-Upload-Status", "UPLOADED")
	}
	w.WriteHeader(http.StatusNoContent)
}

type tusEnv struct {
	srv    *tusServer
	ts     *httptest.Server
	c      *client.Client
	dbPath string
	dir    string
	q      *queue.Queue
	eng    *Engine
}

func newTusEnv(t *testing.T, srv *tusServer) *tusEnv {
	t.Helper()
	dir := t.TempDir()
	env := &tusEnv{srv: srv, dir: dir, dbPath: filepath.Join(dir, "q.db")}
	env.ts = httptest.NewServer(http.HandlerFunc(srv.handler))
	t.Cleanup(env.ts.Close)
	env.c = client.New(client.Config{BaseURL: env.ts.URL, APIKey: "k", AgentID: "pixel"})
	env.open(t)
	t.Cleanup(func() { _ = env.q.Close() })
	return env
}

// open (re)opens the queue and builds a fresh engine over it, as an app
// restart does.
func (env *tusEnv) open(t *testing.T) {
	t.Helper()
	q, err := queue.Open(env.dbPath)
	if err != nil {
		t.Fatalf("queue.Open: %v", err)
	}
	env.q = q
	env.eng = New(q, env.c)
	env.eng.tusThreshold = tusTestThreshold
}

func (env *tusEnv) restart(t *testing.T) {
	t.Helper()
	if err := env.q.Close(); err != nil {
		t.Fatalf("queue.Close: %v", err)
	}
	env.open(t)
}

// claimableNow lifts the retry backoff a failed attempt started, so the
// next sync claims the row at once.
func claimableNow(t *testing.T, q *queue.Queue, id int64) {
	t.Helper()
	if _, err := q.DB().Exec(`UPDATE upload_queue SET last_attempt_unix = 0 WHERE id = ?`, id); err != nil {
		t.Fatalf("reset last_attempt_unix: %v", err)
	}
}

func tusPayload(n int) []byte {
	b := make([]byte, n)
	for i := range b {
		b[i] = byte(i*7 + i/251)
	}
	return b
}

func assertCompletedWithNode(t *testing.T, q *queue.Queue, item *queue.UploadItem, localID, wantNode string) {
	t.Helper()
	row := uploadRow(t, q, item.ID)
	if row.Status != queue.UploadCompleted || row.NodeUUID != wantNode {
		t.Fatalf("row = %s node %q, want COMPLETED node %q", row.Status, row.NodeUUID, wantNode)
	}
	if row.TusUploadURL != "" {
		t.Errorf("completed row still holds tus URL %q", row.TusUploadURL)
	}
	media, err := q.GetMediaByLocalID(localID)
	if err != nil || media == nil || media.NodeUUID != wantNode {
		t.Fatalf("local media = %+v, %v; want node %q", media, err, wantNode)
	}
}

// TestSyncUploads_TusInterruptThenResume: a PATCH cut off mid-body leaves
// the row PENDING with its tus URL; the next sync (in the same process, or
// after a restart that reopens queue.db) HEADs the upload, sends only the
// remaining bytes from the server's offset, and completes the row.
func TestSyncUploads_TusInterruptThenResume(t *testing.T) {
	for _, restart := range []bool{false, true} {
		name := "same process"
		if restart {
			name = "after restart"
		}
		t.Run(name, func(t *testing.T) {
			srv := newTusServer()
			srv.cutNextPatch = 4000
			env := newTusEnv(t, srv)
			data := tusPayload(10000)
			item := enqueueFile(t, env.eng, env.dir, "big.mp4", data)

			// What queue.db holds when the first PATCH arrives: the URL
			// must already be on record before any byte is sent.
			var urlAtFirstPatch []string
			srv.mu.Lock()
			q := env.q
			srv.onPatch = func(http.ResponseWriter, *http.Request) bool {
				var u string
				_ = q.DB().QueryRow(`SELECT tus_upload_url FROM upload_queue WHERE id = ?`, item.ID).Scan(&u)
				srv.mu.Lock()
				urlAtFirstPatch = append(urlAtFirstPatch, u)
				srv.onPatch = nil
				srv.mu.Unlock()
				return false
			}
			srv.mu.Unlock()

			n, err := env.eng.SyncUploads(context.Background(), 10)
			if err != nil || n != 0 {
				t.Fatalf("first SyncUploads = %d, %v; want 0, nil", n, err)
			}
			row := uploadRow(t, env.q, item.ID)
			if row.Status != queue.UploadPending || row.TusUploadURL == "" {
				t.Fatalf("after cut-off: %s url %q; want PENDING with a tus URL", row.Status, row.TusUploadURL)
			}
			assertNoInProgress(t, env.q)
			saved := row.TusUploadURL
			srv.mu.Lock()
			if len(urlAtFirstPatch) != 1 || urlAtFirstPatch[0] != saved {
				t.Errorf("tus_upload_url when the first PATCH arrived = %q, want %q", urlAtFirstPatch, saved)
			}
			srv.mu.Unlock()

			if restart {
				env.restart(t)
			}
			claimableNow(t, env.q, item.ID)
			n, err = env.eng.SyncUploads(context.Background(), 10)
			if err != nil || n != 1 {
				t.Fatalf("second SyncUploads = %d, %v; want 1, nil", n, err)
			}

			st := srv.snap()
			if st.creates != 1 || st.heads != 1 {
				t.Errorf("creates=%d heads=%d, want 1 and 1 (the resume HEADs, never re-creates)", st.creates, st.heads)
			}
			if fmt.Sprint(st.patchOffsets) != "[0 4000]" || fmt.Sprint(st.patchBodies) != "[4000 6000]" {
				t.Errorf("PATCH offsets %v bodies %v, want [0 4000] / [4000 6000]", st.patchOffsets, st.patchBodies)
			}
			path := saved[strings.Index(saved, tusMount):]
			if got := srv.uploadData(path); !bytes.Equal(got, data) {
				t.Fatalf("server did not assemble the file at the saved upload %s", saved)
			}
			assertCompletedWithNode(t, env.q, item, "local:big.mp4", "tus-node-"+strings.TrimPrefix(path, tusMount+"/"))
		})
	}
}

// TestSyncUploads_TusExpiredUploadRecreated: a saved URL the server no
// longer knows (404 on HEAD) is dropped and a fresh upload created and
// completed in the same attempt.
func TestSyncUploads_TusExpiredUploadRecreated(t *testing.T) {
	srv := newTusServer()
	env := newTusEnv(t, srv)
	data := tusPayload(5000)
	item := enqueueFile(t, env.eng, env.dir, "old.mov", data)
	if err := env.q.SetTusUploadURL(item.ID, env.ts.URL+tusMount+"/expired"); err != nil {
		t.Fatal(err)
	}

	n, err := env.eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 1 {
		t.Fatalf("SyncUploads = %d, %v; want 1", n, err)
	}
	if st := srv.snap(); st.heads != 1 || st.creates != 1 || fmt.Sprint(st.patchOffsets) != "[0]" {
		t.Errorf("heads=%d creates=%d patches=%v; want 1, 1, [0]", st.heads, st.creates, st.patchOffsets)
	}
	assertCompletedWithNode(t, env.q, item, "local:old.mov", "tus-node-u1")
}

// TestSyncUploads_TusRejectedFinalPatch: a 400 on the final PATCH is
// terminal for that upload: it is DELETEd (freeing the device's slot), the
// URL cleared, and the attempt counted.
func TestSyncUploads_TusRejectedFinalPatch(t *testing.T) {
	srv := newTusServer()
	srv.onPatch = func(w http.ResponseWriter, r *http.Request) bool {
		_, _ = io.Copy(io.Discard, r.Body)
		http.Error(w, "invalid metadata", http.StatusBadRequest)
		return true
	}
	env := newTusEnv(t, srv)
	item := enqueueFile(t, env.eng, env.dir, "bad.mp4", tusPayload(3000))

	n, err := env.eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 0 {
		t.Fatalf("SyncUploads = %d, %v; want 0, nil", n, err)
	}
	if st := srv.snap(); fmt.Sprint(st.deleted) != "[u1]" {
		t.Errorf("server deletes %v, want [u1]", st.deleted)
	}
	row := uploadRow(t, env.q, item.ID)
	if row.Status != queue.UploadPending || row.RetryCount != 1 || row.TusUploadURL != "" {
		t.Fatalf("row = %s retries %d url %q; want PENDING, 1 retry, no URL", row.Status, row.RetryCount, row.TusUploadURL)
	}
	assertNoInProgress(t, env.q)
}

// TestSyncUploads_TusResultUnknown: a final PATCH that completes without
// result headers is resolved by check-content, and only a "found" with a
// node completes the row; anything else is a failed attempt that counts a
// retry and keeps the URL.
func TestSyncUploads_TusResultUnknown(t *testing.T) {
	cases := []struct {
		name     string
		answer   client.ContentCheckResult
		complete bool
	}{
		{"found with node", client.ContentCheckResult{Found: true, NodeUUID: "resolved-node"}, true},
		{"found without node", client.ContentCheckResult{Found: true}, false},
		{"not found", client.ContentCheckResult{Found: false, NodeUUID: "ignored"}, false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			srv := newTusServer()
			srv.omitResult = true
			srv.checkContent = func(n int) client.ContentCheckResult {
				if n == 1 { // the pre-screen, before any byte is sent
					return client.ContentCheckResult{}
				}
				return c.answer
			}
			env := newTusEnv(t, srv)
			item := enqueueFile(t, env.eng, env.dir, "lost.mp4", tusPayload(2048))

			n, err := env.eng.SyncUploads(context.Background(), 10)
			if err != nil {
				t.Fatalf("SyncUploads: %v", err)
			}
			if st := srv.snap(); st.checkCalls != 2 {
				t.Errorf("check-content calls = %d, want 2 (pre-screen, then resolve)", st.checkCalls)
			}
			if c.complete {
				if n != 1 {
					t.Fatalf("SyncUploads = %d, want 1", n)
				}
				assertCompletedWithNode(t, env.q, item, "local:lost.mp4", "resolved-node")
				return
			}
			if n != 0 {
				t.Fatalf("SyncUploads = %d, want 0", n)
			}
			row := uploadRow(t, env.q, item.ID)
			if row.Status != queue.UploadPending || row.RetryCount != 1 || row.NodeUUID != "" || row.TusUploadURL == "" {
				t.Fatalf("row = %s retries %d node %q url %q; want PENDING, 1 retry, no node, URL kept",
					row.Status, row.RetryCount, row.NodeUUID, row.TusUploadURL)
			}
			if st := srv.snap(); st.deletes != 0 {
				t.Errorf("deletes = %d, want 0 (a retry is left)", st.deletes)
			}
			assertNoInProgress(t, env.q)
		})
	}
}

// TestSyncUploads_TusSavedUploadAlreadyComplete: a saved upload whose
// bytes are all on the server sends none: a HEAD at offset == size, or a
// 409 on the PATCH followed by such a HEAD, is resolved by check-content.
// While the server has not ingested it, each sync is a failed attempt that
// keeps the URL, so once the ingest finishes a later sync (within the retry
// budget) completes the row, and the upload is never DELETEd.
func TestSyncUploads_TusSavedUploadAlreadyComplete(t *testing.T) {
	for _, staleHead := range []bool{false, true} {
		name := "HEAD at size"
		if staleHead {
			name = "409 then HEAD at size"
		}
		t.Run(name, func(t *testing.T) {
			srv := newTusServer()
			// foundFrom is the first check-content call that finds the
			// node; 0 means none does.
			var foundFrom atomic.Int64
			srv.checkContent = func(n int) client.ContentCheckResult {
				if f := foundFrom.Load(); f > 0 && int64(n) >= f {
					return client.ContentCheckResult{Found: true, NodeUUID: "ingested-node"}
				}
				return client.ContentCheckResult{}
			}
			env := newTusEnv(t, srv)
			data := tusPayload(4096)
			item := enqueueFile(t, env.eng, env.dir, "done.mp4", data)
			path := srv.addUpload(int64(len(data)), data)
			if err := env.q.SetTusUploadURL(item.ID, env.ts.URL+path); err != nil {
				t.Fatal(err)
			}

			// Not ingested yet, over several syncs: each counts a retry.
			for i := 0; i < 3; i++ {
				claimableNow(t, env.q, item.ID)
				srv.mu.Lock()
				if staleHead {
					srv.staleHeads = 1
				}
				srv.mu.Unlock()
				n, err := env.eng.SyncUploads(context.Background(), 10)
				if err != nil || n != 0 {
					t.Fatalf("sync %d = %d, %v; want 0, nil", i, n, err)
				}
				row := uploadRow(t, env.q, item.ID)
				if row.Status != queue.UploadPending || row.RetryCount != i+1 || row.TusUploadURL != env.ts.URL+path {
					t.Fatalf("sync %d: row = %s retries %d url %q; want PENDING, %d retries, URL kept",
						i, row.Status, row.RetryCount, row.TusUploadURL, i+1)
				}
			}

			// Ingested now, but after this sync's pre-screen: the node
			// is resolved by the check-content that follows the tus
			// requests, not by the pre-screen.
			foundFrom.Store(int64(srv.snap().checkCalls) + 2)
			claimableNow(t, env.q, item.ID)
			srv.mu.Lock()
			if staleHead {
				srv.staleHeads = 1
			}
			srv.mu.Unlock()
			n, err := env.eng.SyncUploads(context.Background(), 10)
			if err != nil || n != 1 {
				t.Fatalf("final sync = %d, %v; want 1", n, err)
			}
			assertCompletedWithNode(t, env.q, item, "local:done.mp4", "ingested-node")

			wantPatches := 0
			if staleHead {
				wantPatches = 4 // one 409 PATCH per sync
			}
			st := srv.snap()
			if st.creates != 0 || len(st.patchOffsets) != wantPatches || st.deletes != 0 {
				t.Errorf("creates=%d patches=%d deletes=%d, want 0, %d, 0", st.creates, len(st.patchOffsets), st.deletes, wantPatches)
			}
			for i, b := range st.patchBodies {
				if b != 0 {
					t.Errorf("PATCH %d stored %d bytes, want none", i, b)
				}
			}
			if got := srv.uploadData(path); !bytes.Equal(got, data) {
				t.Error("server upload changed")
			}
		})
	}
}

// TestSyncUploads_TusUnresolvedCompletionBounded: a saved upload at offset
// == size that check-content never finds is a failed attempt on every
// sync, so the row reaches FAILED after MaxRetries syncs instead of being
// claimed first forever. Only the last attempt DELETEs the upload and
// clears the URL. With a batch of one, the row queued behind it still
// uploads once it has failed.
func TestSyncUploads_TusUnresolvedCompletionBounded(t *testing.T) {
	srv := newTusServer() // check-content never finds anything
	env := newTusEnv(t, srv)
	data := tusPayload(4096)
	stuck := enqueueFile(t, env.eng, env.dir, "never.mp4", data)
	path := srv.addUpload(int64(len(data)), data)
	if err := env.q.SetTusUploadURL(stuck.ID, env.ts.URL+path); err != nil {
		t.Fatal(err)
	}
	next := enqueueFile(t, env.eng, env.dir, "next.jpg", tusPayload(500))

	for i := 1; i <= DefaultMaxRetries; i++ {
		claimableNow(t, env.q, stuck.ID)
		n, err := env.eng.SyncUploads(context.Background(), 1)
		if err != nil || n != 0 {
			t.Fatalf("sync %d = %d, %v; want 0, nil", i, n, err)
		}
		row := uploadRow(t, env.q, stuck.ID)
		st := srv.snap()
		if i < DefaultMaxRetries {
			if row.Status != queue.UploadPending || row.RetryCount != i || row.TusUploadURL != env.ts.URL+path || st.deletes != 0 {
				t.Fatalf("sync %d: row = %s retries %d url %q deletes %d; want PENDING, %d retries, URL kept, no DELETE",
					i, row.Status, row.RetryCount, row.TusUploadURL, st.deletes, i)
			}
			continue
		}
		if row.Status != queue.UploadFailed || row.RetryCount != i || row.TusUploadURL != "" || row.NodeUUID != "" {
			t.Fatalf("last sync: row = %s retries %d url %q node %q; want FAILED, %d retries, no URL, no node",
				row.Status, row.RetryCount, row.TusUploadURL, row.NodeUUID, i)
		}
		if fmt.Sprint(st.deleted) != "[u1]" {
			t.Fatalf("last sync: deleted = %v, want [u1]", st.deleted)
		}
	}
	if got := uploadRow(t, env.q, next.ID); got.Status != queue.UploadPending || got.RetryCount != 0 {
		t.Fatalf("queued row = %s retries %d before the stuck row failed; want PENDING, untouched", got.Status, got.RetryCount)
	}

	n, err := env.eng.SyncUploads(context.Background(), 1)
	if err != nil || n != 1 {
		t.Fatalf("sync after FAILED = %d, %v; want 1 (the queued row)", n, err)
	}
	assertCompletedWithNode(t, env.q, next, "local:next.jpg", "stream-node")
	if st := srv.snap(); st.creates != 0 || len(st.patchOffsets) != 0 {
		t.Errorf("creates=%d patches=%d, want none", st.creates, len(st.patchOffsets))
	}
	assertNoInProgress(t, env.q)
}

// TestSyncUploads_TusPreScreenDeletesSavedUpload: a row with a saved
// partial upload that the pre-screen completes (the server already holds
// the content) DELETEs that upload, since completing the row forgets its
// URL and nothing else would free the device's slot.
func TestSyncUploads_TusPreScreenDeletesSavedUpload(t *testing.T) {
	srv := newTusServer()
	srv.checkContent = func(int) client.ContentCheckResult {
		return client.ContentCheckResult{Found: true, NodeUUID: "known-node"}
	}
	env := newTusEnv(t, srv)
	data := tusPayload(3000)
	item := enqueueFile(t, env.eng, env.dir, "known.mp4", data)
	path := srv.addUpload(int64(len(data)), data[:1200])
	if err := env.q.SetTusUploadURL(item.ID, env.ts.URL+path); err != nil {
		t.Fatal(err)
	}

	n, err := env.eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 1 {
		t.Fatalf("SyncUploads = %d, %v; want 1", n, err)
	}
	st := srv.snap()
	if fmt.Sprint(st.deleted) != "[u1]" || st.heads != 0 || st.creates != 0 || len(st.patchOffsets) != 0 {
		t.Errorf("deleted=%v heads=%d creates=%d patches=%d; want [u1], 0, 0, 0",
			st.deleted, st.heads, st.creates, len(st.patchOffsets))
	}
	assertCompletedWithNode(t, env.q, item, "local:known.mp4", "known-node")
}

// TestSyncUploads_TusRefreshFailureLastRetryDeletesUpload: a row with a
// saved upload whose file grew past the hash bound fails its re-hash. A
// failed attempt with retries left keeps the URL; the one that uses up the
// last retry DELETEs the upload and leaves the row FAILED with no URL.
func TestSyncUploads_TusRefreshFailureLastRetryDeletesUpload(t *testing.T) {
	srv := newTusServer()
	env := newTusEnv(t, srv)
	data := tusPayload(2000)
	item := enqueueFile(t, env.eng, env.dir, "grown.mp4", data)
	path := srv.addUpload(int64(len(data)), data[:500])
	if err := env.q.SetTusUploadURL(item.ID, env.ts.URL+path); err != nil {
		t.Fatal(err)
	}
	env.eng.hashSizeLimit = 3000
	if err := os.WriteFile(filepath.Join(env.dir, "grown.mp4"), tusPayload(4000), 0o644); err != nil {
		t.Fatal(err)
	}
	// Two retries left.
	if _, err := env.q.DB().Exec(`UPDATE upload_queue SET retry_count = ? WHERE id = ?`, DefaultMaxRetries-2, item.ID); err != nil {
		t.Fatal(err)
	}

	n, err := env.eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 0 {
		t.Fatalf("first SyncUploads = %d, %v; want 0, nil", n, err)
	}
	row := uploadRow(t, env.q, item.ID)
	if row.Status != queue.UploadPending || row.TusUploadURL != env.ts.URL+path || srv.snap().deletes != 0 {
		t.Fatalf("retry left: row = %s url %q deletes %d; want PENDING, URL kept, no DELETE",
			row.Status, row.TusUploadURL, srv.snap().deletes)
	}

	claimableNow(t, env.q, item.ID)
	n, err = env.eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 0 {
		t.Fatalf("last SyncUploads = %d, %v; want 0, nil", n, err)
	}
	row = uploadRow(t, env.q, item.ID)
	if row.Status != queue.UploadFailed || row.TusUploadURL != "" {
		t.Fatalf("last retry: row = %s url %q; want FAILED, no URL", row.Status, row.TusUploadURL)
	}
	if st := srv.snap(); fmt.Sprint(st.deleted) != "[u1]" || st.creates != 0 || len(st.patchOffsets) != 0 {
		t.Errorf("deleted=%v creates=%d patches=%d; want [u1], 0, 0", st.deleted, st.creates, len(st.patchOffsets))
	}
	assertNoInProgress(t, env.q)
}

// TestSyncUploads_TusSecondOffsetMismatchFails: a 409, a re-HEAD and a
// second 409 is a failed attempt: a retry is counted, the URL kept for the
// next attempt, and no more than two PATCHes sent.
func TestSyncUploads_TusSecondOffsetMismatchFails(t *testing.T) {
	srv := newTusServer()
	env := newTusEnv(t, srv)
	data := tusPayload(3000)
	item := enqueueFile(t, env.eng, env.dir, "racy.mp4", data)
	path := srv.addUpload(int64(len(data)), data[:100])
	if err := env.q.SetTusUploadURL(item.ID, env.ts.URL+path); err != nil {
		t.Fatal(err)
	}
	srv.mu.Lock()
	srv.staleHeads = 2 // both HEADs disagree with the PATCH answer
	srv.mu.Unlock()

	n, err := env.eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 0 {
		t.Fatalf("SyncUploads = %d, %v; want 0, nil", n, err)
	}
	if st := srv.snap(); st.heads != 2 || fmt.Sprint(st.patchOffsets) != "[0 0]" || st.deletes != 0 || st.creates != 0 {
		t.Errorf("heads=%d patches=%v deletes=%d creates=%d; want 2, [0 0], 0, 0", st.heads, st.patchOffsets, st.deletes, st.creates)
	}
	row := uploadRow(t, env.q, item.ID)
	if row.Status != queue.UploadPending || row.RetryCount != 1 || row.TusUploadURL != env.ts.URL+path {
		t.Fatalf("row = %s retries %d url %q; want PENDING, 1 retry, URL kept", row.Status, row.RetryCount, row.TusUploadURL)
	}
}

// TestSyncUploads_TusURLNotPersisted: if the new upload's URL cannot be
// recorded, no byte is sent, the upload is DELETEd so it does not hold a
// partial-upload slot, and the row goes back without a retry.
func TestSyncUploads_TusURLNotPersisted(t *testing.T) {
	srv := newTusServer()
	env := newTusEnv(t, srv)
	item := enqueueFile(t, env.eng, env.dir, "nodb.mp4", tusPayload(3000))
	if _, err := env.q.DB().Exec(`CREATE TRIGGER refuse_tus_url BEFORE UPDATE OF tus_upload_url ON upload_queue
		WHEN NEW.tus_upload_url != '' BEGIN SELECT RAISE(ABORT, 'disk full'); END`); err != nil {
		t.Fatal(err)
	}

	n, err := env.eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 0 {
		t.Fatalf("SyncUploads = %d, %v; want 0, nil", n, err)
	}
	if st := srv.snap(); st.creates != 1 || len(st.patchOffsets) != 0 || fmt.Sprint(st.deleted) != "[u1]" {
		t.Errorf("creates=%d patches=%v deleted=%v; want 1, none, [u1]", st.creates, st.patchOffsets, st.deleted)
	}
	row := uploadRow(t, env.q, item.ID)
	if row.Status != queue.UploadPending || row.RetryCount != 0 || row.TusUploadURL != "" {
		t.Fatalf("row = %s retries %d url %q; want PENDING, 0 retries, no URL", row.Status, row.RetryCount, row.TusUploadURL)
	}
	assertNoInProgress(t, env.q)
}

// TestSyncUploads_TusAuthFailureKeepsURL: a 401 on the PATCH stops the
// batch with AUTH_FAILED, hands the row back without a retry, keeps the
// URL for the next attempt, and sends exactly one PATCH.
func TestSyncUploads_TusAuthFailureKeepsURL(t *testing.T) {
	srv := newTusServer()
	srv.onPatch = func(w http.ResponseWriter, r *http.Request) bool {
		_, _ = io.Copy(io.Discard, r.Body)
		http.Error(w, `{"error":"invalid api key"}`, http.StatusUnauthorized)
		return true
	}
	env := newTusEnv(t, srv)
	item := enqueueFile(t, env.eng, env.dir, "auth.mp4", tusPayload(2000))

	n, err := env.eng.SyncUploads(context.Background(), 10)
	if n != 0 || !client.IsAuthError(err) {
		t.Fatalf("SyncUploads = %d, %v; want 0 and AUTH_FAILED", n, err)
	}
	row := uploadRow(t, env.q, item.ID)
	if row.Status != queue.UploadPending || row.RetryCount != 0 || row.TusUploadURL == "" {
		t.Fatalf("row = %s retries %d url %q; want PENDING, 0 retries, URL kept", row.Status, row.RetryCount, row.TusUploadURL)
	}
	if st := srv.snap(); len(st.patchOffsets) != 1 || st.deletes != 0 {
		t.Errorf("patches=%d deletes=%d, want 1 and 0", len(st.patchOffsets), st.deletes)
	}
	assertNoInProgress(t, env.q)
}

// TestSyncUploads_TusChangedFileDropsSavedUpload: a file rewritten after
// a partial upload is re-hashed; the saved upload (holding the old bytes)
// is DELETEd and forgotten, and the new bytes go to a fresh upload.
func TestSyncUploads_TusChangedFileDropsSavedUpload(t *testing.T) {
	srv := newTusServer()
	env := newTusEnv(t, srv)
	old := tusPayload(3000)
	item := enqueueFile(t, env.eng, env.dir, "edit.mp4", old)
	stale := srv.addUpload(int64(len(old)), old[:1000])
	if err := env.q.SetTusUploadURL(item.ID, env.ts.URL+stale); err != nil {
		t.Fatal(err)
	}
	edited := append(tusPayload(3500), 'x')
	if err := os.WriteFile(filepath.Join(env.dir, "edit.mp4"), edited, 0o644); err != nil {
		t.Fatal(err)
	}

	n, err := env.eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 1 {
		t.Fatalf("SyncUploads = %d, %v; want 1", n, err)
	}
	if st := srv.snap(); fmt.Sprint(st.deleted) != "[u1]" || st.creates != 1 || st.heads != 0 {
		t.Errorf("deleted=%v creates=%d heads=%d; want [u1], 1, 0", st.deleted, st.creates, st.heads)
	}
	row := uploadRow(t, env.q, item.ID)
	if row.Blake3Hash != blake3Hex(edited) {
		t.Fatalf("row hash %s, want the edited bytes' hash", row.Blake3Hash)
	}
	assertCompletedWithNode(t, env.q, item, "local:edit.mp4", "tus-node-u2")
	if got := srv.uploadData(tusMount + "/u2"); !bytes.Equal(got, edited) {
		t.Fatal("fresh upload does not hold the edited bytes")
	}
}

// TestSyncUploads_TusFinalPatchWithoutHash: a final PATCH whose answer
// carries a node but no X-Blake3-Hash is not verified: the row is not
// completed, a retry is counted, and the upload (whose bytes are committed,
// so nothing is left to resume) is DELETEd and forgotten.
func TestSyncUploads_TusFinalPatchWithoutHash(t *testing.T) {
	srv := newTusServer()
	srv.onPatch = func(w http.ResponseWriter, r *http.Request) bool {
		n, _ := io.Copy(io.Discard, r.Body)
		w.Header().Set("Upload-Offset", strconv.FormatInt(n, 10))
		w.Header().Set("X-Node-Uuid", "unverified-node")
		w.WriteHeader(http.StatusNoContent)
		return true
	}
	env := newTusEnv(t, srv)
	item := enqueueFile(t, env.eng, env.dir, "nohash.mp4", tusPayload(2500))

	n, err := env.eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 0 {
		t.Fatalf("SyncUploads = %d, %v; want 0, nil", n, err)
	}
	row := uploadRow(t, env.q, item.ID)
	if row.Status != queue.UploadPending || row.RetryCount != 1 || row.NodeUUID != "" || row.TusUploadURL != "" {
		t.Fatalf("row = %s retries %d node %q url %q; want PENDING, 1 retry, no node, no URL",
			row.Status, row.RetryCount, row.NodeUUID, row.TusUploadURL)
	}
	if st := srv.snap(); fmt.Sprint(st.deleted) != "[u1]" {
		t.Errorf("deleted = %v, want [u1]", st.deleted)
	}
	if media, _ := env.q.GetMediaByLocalID("local:nohash.mp4"); media != nil && media.NodeUUID != "" {
		t.Errorf("local media got node %q from an unverified upload", media.NodeUUID)
	}
}

// TestSyncUploads_TusTerminalFailureDeletesUpload: when a failed attempt
// moves the row to FAILED, its partial upload is DELETEd, since nothing
// will resume it.
func TestSyncUploads_TusTerminalFailureDeletesUpload(t *testing.T) {
	srv := newTusServer()
	srv.onPatch = func(w http.ResponseWriter, r *http.Request) bool {
		_, _ = io.Copy(io.Discard, r.Body)
		http.Error(w, "unavailable", http.StatusServiceUnavailable)
		return true
	}
	env := newTusEnv(t, srv)
	item := enqueueFile(t, env.eng, env.dir, "doomed.mp4", tusPayload(2000))

	n, err := env.eng.SyncUploadsWithPolicy(context.Background(), 10, SyncPolicy{MaxRetries: 1})
	if err != nil || n != 0 {
		t.Fatalf("SyncUploads = %d, %v; want 0, nil", n, err)
	}
	row := uploadRow(t, env.q, item.ID)
	if row.Status != queue.UploadFailed || row.TusUploadURL != "" {
		t.Fatalf("row = %s url %q; want FAILED with no URL", row.Status, row.TusUploadURL)
	}
	if st := srv.snap(); fmt.Sprint(st.deleted) != "[u1]" {
		t.Errorf("deleted = %v, want [u1]", st.deleted)
	}
}

// TestSyncUploads_TusTouchedFileKeepsUpload: a file whose mtime changed
// but whose bytes did not is re-hashed to the same BLAKE3; its saved
// upload stays valid and is resumed, not deleted.
func TestSyncUploads_TusTouchedFileKeepsUpload(t *testing.T) {
	srv := newTusServer()
	env := newTusEnv(t, srv)
	data := tusPayload(3000)
	item := enqueueFile(t, env.eng, env.dir, "touched.mp4", data)
	path := srv.addUpload(int64(len(data)), data[:1000])
	if err := env.q.SetTusUploadURL(item.ID, env.ts.URL+path); err != nil {
		t.Fatal(err)
	}
	later := time.Now().Add(time.Hour)
	if err := os.Chtimes(filepath.Join(env.dir, "touched.mp4"), later, later); err != nil {
		t.Fatal(err)
	}

	n, err := env.eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 1 {
		t.Fatalf("SyncUploads = %d, %v; want 1", n, err)
	}
	if st := srv.snap(); st.deletes != 0 || st.creates != 0 || fmt.Sprint(st.patchOffsets) != "[1000]" {
		t.Errorf("deletes=%d creates=%d patches=%v; want 0, 0, [1000]", st.deletes, st.creates, st.patchOffsets)
	}
	if got := srv.uploadData(path); !bytes.Equal(got, data) {
		t.Fatal("resumed upload does not hold the file")
	}
	assertCompletedWithNode(t, env.q, item, "local:touched.mp4", "tus-node-"+strings.TrimPrefix(path, tusMount+"/"))
}

// TestSyncUploads_TusDedupCompletes: a final PATCH the server answers as
// DEDUPLICATED (with the existing node and a matching hash) completes the
// row through the same path as an upload: both the upload row and the
// local media row carry the node, and the URL is cleared.
func TestSyncUploads_TusDedupCompletes(t *testing.T) {
	srv := newTusServer()
	data := tusPayload(2200)
	srv.onPatch = func(w http.ResponseWriter, r *http.Request) bool {
		n, _ := io.Copy(io.Discard, r.Body)
		w.Header().Set("Upload-Offset", strconv.FormatInt(n, 10))
		w.Header().Set("X-Node-Uuid", "existing-node")
		w.Header().Set("X-Blake3-Hash", blake3Hex(data))
		w.Header().Set("X-Upload-Status", "DEDUPLICATED")
		w.WriteHeader(http.StatusNoContent)
		return true
	}
	env := newTusEnv(t, srv)
	item := enqueueFile(t, env.eng, env.dir, "dup.mp4", data)

	n, err := env.eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 1 {
		t.Fatalf("SyncUploads = %d, %v; want 1", n, err)
	}
	assertCompletedWithNode(t, env.q, item, "local:dup.mp4", "existing-node")
}

// TestSyncUploads_TusHashMismatchResolvedByContentCheck: a final PATCH
// whose X-Blake3-Hash does not match leaves no partial upload to resume.
// When check-content then finds our full hash with a node, the row
// completes from that, and the finalized upload is not DELETEd.
func TestSyncUploads_TusHashMismatchResolvedByContentCheck(t *testing.T) {
	srv := newTusServer()
	srv.onPatch = func(w http.ResponseWriter, r *http.Request) bool {
		n, _ := io.Copy(io.Discard, r.Body)
		w.Header().Set("Upload-Offset", strconv.FormatInt(n, 10))
		w.Header().Set("X-Node-Uuid", "mismatch-node")
		w.Header().Set("X-Blake3-Hash", strings.Repeat("0", 64))
		w.WriteHeader(http.StatusNoContent)
		return true
	}
	srv.checkContent = func(n int) client.ContentCheckResult {
		if n == 1 { // the pre-screen
			return client.ContentCheckResult{}
		}
		return client.ContentCheckResult{Found: true, NodeUUID: "found-node"}
	}
	env := newTusEnv(t, srv)
	item := enqueueFile(t, env.eng, env.dir, "mismatch.mp4", tusPayload(2100))

	n, err := env.eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 1 {
		t.Fatalf("SyncUploads = %d, %v; want 1", n, err)
	}
	if st := srv.snap(); st.deletes != 0 || st.checkCalls != 2 {
		t.Errorf("deletes=%d checkCalls=%d; want 0, 2", st.deletes, st.checkCalls)
	}
	assertCompletedWithNode(t, env.q, item, "local:mismatch.mp4", "found-node")
}

// TestSyncUploads_TusForeignHostURLRecreated: a saved URL on another host
// (as after re-pairing with a different server) is refused by the client
// without a request; the URL is cleared and a fresh upload created here.
func TestSyncUploads_TusForeignHostURLRecreated(t *testing.T) {
	srv := newTusServer()
	env := newTusEnv(t, srv)
	item := enqueueFile(t, env.eng, env.dir, "repaired.mov", tusPayload(3300))
	if err := env.q.SetTusUploadURL(item.ID, "https://other.invalid"+tusMount+"/u9"); err != nil {
		t.Fatal(err)
	}

	n, err := env.eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 1 {
		t.Fatalf("SyncUploads = %d, %v; want 1", n, err)
	}
	if st := srv.snap(); st.heads != 0 || st.creates != 1 || fmt.Sprint(st.patchOffsets) != "[0]" {
		t.Errorf("heads=%d creates=%d patches=%v; want 0, 1, [0]", st.heads, st.creates, st.patchOffsets)
	}
	assertCompletedWithNode(t, env.q, item, "local:repaired.mov", "tus-node-u1")
}

func TestSyncUploads_TusOmitsUnknownCameraModel(t *testing.T) {
	srv := newTusServer()
	env := newTusEnv(t, srv)
	enqueueFile(t, env.eng, env.dir, "photo.jpg", tusPayload(tusTestThreshold))

	n, err := env.eng.SyncUploads(context.Background(), 1)
	if err != nil || n != 1 {
		t.Fatalf("SyncUploads = %d, %v; want 1, nil", n, err)
	}

	srv.mu.Lock()
	defer srv.mu.Unlock()
	upload := srv.uploads["u1"]
	if upload == nil {
		t.Fatal("expected a tus upload")
	}
	if model, ok := upload.meta["cameraModel"]; ok {
		t.Errorf("tus metadata contains cameraModel = %q, want omitted", model)
	}
}

// TestSyncUploads_BelowTusThresholdUsesStream: a file under the threshold
// goes to /api/v1/agent/upload and no tus request is made.
func TestSyncUploads_BelowTusThresholdUsesStream(t *testing.T) {
	srv := newTusServer()
	env := newTusEnv(t, srv)
	env.eng.tusThreshold = 0 // the production threshold
	item := enqueueFile(t, env.eng, env.dir, "photo.jpg", tusPayload(tusTestThreshold*4))

	n, err := env.eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 1 {
		t.Fatalf("SyncUploads = %d, %v; want 1", n, err)
	}
	if st := srv.snap(); st.streamUploads != 1 || st.tusRequests() != 0 {
		t.Fatalf("stream uploads=%d tus requests=%d, want 1 and 0", st.streamUploads, st.tusRequests())
	}
	assertCompletedWithNode(t, env.q, item, "local:photo.jpg", "stream-node")
}

// TestUsesTus pins the production threshold: 64 MiB and up goes over tus.
func TestUsesTus(t *testing.T) {
	e := &Engine{}
	if e.usesTus(tusThresholdBytes-1) || !e.usesTus(tusThresholdBytes) || tusThresholdBytes != 64<<20 {
		t.Fatalf("threshold is not 64 MiB inclusive")
	}
}
