package branchdam

import (
	"bytes"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/s3ntin3l8/branchdam-mobile/core/hasher"
)

const dlNodeUUID = "0b6f6c9e-1f0a-4c1e-8a57-3f1d2b9c7a10"

func blake3Of(t *testing.T, b []byte) string {
	t.Helper()
	h, err := hasher.FullHash(bytes.NewReader(b))
	if err != nil {
		t.Fatal(err)
	}
	return h
}

// downloadHandler serves content with Range support; hdrHash is sent as
// X-Blake3-Hash ("" = omitted).
func downloadHandler(content []byte, hdrHash string, body func([]byte) []byte) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/agent/assets/"+dlNodeUUID+"/content" {
			http.NotFound(w, r)
			return
		}
		served := content
		if body != nil {
			served = body(content)
		}
		if hdrHash != "" {
			w.Header().Set("X-Blake3-Hash", hdrHash)
		}
		if rg := r.Header.Get("Range"); rg != "" {
			var off int
			_, _ = fmt.Sscanf(rg, "bytes=%d-", &off)
			w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", off, len(served)-1, len(served)))
			w.Header().Set("Content-Length", strconv.Itoa(len(served)-off))
			w.WriteHeader(http.StatusPartialContent)
			_, _ = w.Write(served[off:])
			return
		}
		w.Header().Set("Content-Length", strconv.Itoa(len(served)))
		_, _ = w.Write(served)
	}
}

func TestDownloadServerAsset_FullAndResume(t *testing.T) {
	content := bytes.Repeat([]byte("branchdam-"), 5000)
	sum := blake3Of(t, content)
	e := newListAssetsEngine(t, downloadHandler(content, sum, nil))
	dest := filepath.Join(t.TempDir(), "out.bin")

	// A stale part file from an earlier attempt is resumed, hashed again.
	if err := os.WriteFile(dest+".part", content[:12345], 0o600); err != nil {
		t.Fatal(err)
	}
	if err := e.DownloadServerAsset(dlNodeUUID, strings.ToUpper(sum), dest); err != nil {
		t.Fatalf("resume: %v", err)
	}
	got, err := os.ReadFile(dest)
	if err != nil || !bytes.Equal(got, content) {
		t.Fatalf("dest differs (err %v, %d bytes)", err, len(got))
	}
	noPart(t, dest)

	// Fresh download over an existing dest replaces it.
	_ = os.Remove(dest)
	if err := e.DownloadServerAsset(dlNodeUUID, sum, dest); err != nil {
		t.Fatalf("full: %v", err)
	}
	if got, _ := os.ReadFile(dest); !bytes.Equal(got, content) {
		t.Fatal("full download differs")
	}
	noPart(t, dest)
	if p := ServerDownloadProgress(); p != "{}" {
		t.Fatalf("progress after finish = %s", p)
	}
}

func TestDownloadServerAsset_CorruptPartIsNotTrusted(t *testing.T) {
	content := bytes.Repeat([]byte("abcdefgh"), 4000)
	sum := blake3Of(t, content)
	e := newListAssetsEngine(t, downloadHandler(content, sum, nil))
	dest := filepath.Join(t.TempDir(), "out.bin")
	bad := append([]byte("XXXX"), content[4:9000]...)
	if err := os.WriteFile(dest+".part", bad, 0o600); err != nil {
		t.Fatal(err)
	}
	err := e.DownloadServerAsset(dlNodeUUID, sum, dest)
	if be, ok := err.(*Error); !ok || be.Code != CodeHashMismatch {
		t.Fatalf("err = %v, want HASH_MISMATCH", err)
	}
	noPart(t, dest)
	if _, statErr := os.Stat(dest); !os.IsNotExist(statErr) {
		t.Fatal("dest exists after a mismatch")
	}
}

func TestDownloadServerAsset_HashMismatches(t *testing.T) {
	content := bytes.Repeat([]byte("z"), 3000)
	sum := blake3Of(t, content)
	other := strings.Repeat("0", 64)
	cases := []struct {
		name, expected, header string
		body                   func([]byte) []byte
	}{
		{"server header differs", sum, other, nil},
		{"expected differs", other, sum, nil},
		{"body differs from header and expected", sum, sum, func(b []byte) []byte { return append([]byte("Q"), b[1:]...) }},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			e := newListAssetsEngine(t, downloadHandler(content, tc.header, tc.body))
			dest := filepath.Join(t.TempDir(), "out.bin")
			err := e.DownloadServerAsset(dlNodeUUID, tc.expected, dest)
			if be, ok := err.(*Error); !ok || be.Code != CodeHashMismatch {
				t.Fatalf("err = %v, want HASH_MISMATCH", err)
			}
			noPart(t, dest)
			if _, statErr := os.Stat(dest); !os.IsNotExist(statErr) {
				t.Fatal("dest exists")
			}
		})
	}
}

func TestDownloadServerAsset_InputAndServerErrors(t *testing.T) {
	sum := strings.Repeat("a", 64)
	e := newListAssetsEngine(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusNotFound)
		_, _ = w.Write([]byte(`{"error":"not found"}`))
	})
	dest := filepath.Join(t.TempDir(), "out.bin")
	for name, args := range map[string][3]string{
		"empty dest": {dlNodeUUID, sum, ""},
		"short hash": {dlNodeUUID, "abc", dest},
		"bad uuid":   {"../x", sum, dest},
		"non-hex":    {dlNodeUUID, strings.Repeat("g", 64), dest},
	} {
		err := e.DownloadServerAsset(args[0], args[1], args[2])
		if be, ok := err.(*Error); !ok || be.Code != CodeInvalidInput {
			t.Errorf("%s: err = %v", name, err)
		}
	}
	if _, err := os.Stat(dest + ".part"); !os.IsNotExist(err) {
		t.Errorf("invalid input left a part file behind: %v", err)
	}
	err := e.DownloadServerAsset(dlNodeUUID, sum, dest)
	if be, ok := err.(*Error); !ok || be.Code != CodeNotFound {
		t.Fatalf("404 envelope: err = %v", err)
	}
	noPart(t, dest)
}

func TestDownloadServerAsset_CancelKeepsPartAndResumes(t *testing.T) {
	content := bytes.Repeat([]byte("0123456789abcdef"), 1000)
	sum := blake3Of(t, content)
	var mu sync.Mutex
	hang := true
	entered := make(chan struct{}, 1)
	full := downloadHandler(content, sum, nil)
	e := newListAssetsEngine(t, func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		h := hang
		mu.Unlock()
		if !h {
			full(w, r)
			return
		}
		w.Header().Set("Content-Length", strconv.Itoa(len(content)))
		_, _ = w.Write(content[:4000])
		w.(http.Flusher).Flush()
		entered <- struct{}{}
		<-r.Context().Done()
	})
	dest := filepath.Join(t.TempDir(), "out.bin")

	errCh := make(chan error, 1)
	go func() { errCh <- e.DownloadServerAsset(dlNodeUUID, sum, dest) }()
	<-entered
	// Wait for the bytes to land, then check progress and the one-at-a-time rule.
	deadline := time.Now().Add(5 * time.Second)
	for !strings.Contains(ServerDownloadProgress(), `"bytes":4000`) && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if p := ServerDownloadProgress(); p != fmt.Sprintf(`{"nodeUuid":%q,"bytes":4000,"total":%d}`, dlNodeUUID, len(content)) {
		t.Fatalf("progress = %s", p)
	}
	if err := e.DownloadServerAsset(dlNodeUUID, sum, dest+"2"); err == nil ||
		!strings.Contains(err.Error(), "INVALID_INPUT") || !strings.Contains(err.Error(), "download already running") {
		t.Fatalf("second download: %v", err)
	}
	CancelServerDownload()
	err := <-errCh
	if be, ok := err.(*Error); !ok || be.Code != CodeContextCanceled {
		t.Fatalf("err = %v, want CONTEXT_CANCELED", err)
	}
	part, rerr := os.ReadFile(dest + ".part")
	if rerr != nil || len(part) == 0 || !bytes.Equal(part, content[:len(part)]) {
		t.Fatalf("part not kept (err %v, %d bytes)", rerr, len(part))
	}
	if _, statErr := os.Stat(dest); !os.IsNotExist(statErr) {
		t.Fatal("dest exists after cancel")
	}

	mu.Lock()
	hang = false
	mu.Unlock()
	if err := e.DownloadServerAsset(dlNodeUUID, sum, dest); err != nil {
		t.Fatalf("resume after cancel: %v", err)
	}
	if got, _ := os.ReadFile(dest); !bytes.Equal(got, content) {
		t.Fatal("resumed file differs")
	}
}

func TestDownloadServerAsset_RangeIgnoredRestarts(t *testing.T) {
	content := bytes.Repeat([]byte("range-"), 2000)
	sum := blake3Of(t, content)
	e := newListAssetsEngine(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Blake3-Hash", sum)
		_, _ = w.Write(content) // ignores Range: always 200
	})
	dest := filepath.Join(t.TempDir(), "out.bin")
	if err := os.WriteFile(dest+".part", content[:777], 0o600); err != nil {
		t.Fatal(err)
	}
	if err := e.DownloadServerAsset(dlNodeUUID, sum, dest); err != nil {
		t.Fatalf("err = %v", err)
	}
	if got, _ := os.ReadFile(dest); !bytes.Equal(got, content) {
		t.Fatal("file differs")
	}
}

func TestBindingDownloadServerAsset_AndProgressIdle(t *testing.T) {
	sum := blake3Of(t, []byte("small master"))
	if p := BindingGetServerDownloadProgress(); p != "{}" {
		t.Fatalf("idle progress = %s", p)
	}
	BindingCancelServerDownload() // no-op without a download or engine
	if err := BindingDownloadServerAsset(dlNodeUUID, sum, filepath.Join(t.TempDir(), "x")); err == nil {
		t.Fatal("expected an error without an open binding engine")
	}
}

func newBindingDownloadEngine(t *testing.T, h http.HandlerFunc) {
	t.Helper()
	e := newListAssetsEngine(t, h)
	bindingMu.Lock()
	bindingEngine = e
	bindingMu.Unlock()
	t.Cleanup(func() {
		bindingMu.Lock()
		bindingEngine = nil
		bindingMu.Unlock()
	})
}

func TestBindingRecordDownloadedMedia_CountsAsBackedUp(t *testing.T) {
	content := []byte("saved from the server")
	sum := blake3Of(t, content)
	oldID := "content://media/external/images/media/1"
	newID := "content://media/external/images/media/99"
	newBindingDownloadEngine(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/v1/agent/assets" {
			_, _ = w.Write([]byte(`{"items":[{"nodeUuid":"` + dlNodeUUID + `","fullHash":"` + sum + `","fileName":"p.jpg","sizeBytes":21,"indexedAtUnix":5,"lifecycleState":"ACTIVE"}],"nextCursor":""}`))
			return
		}
		downloadHandler(content, sum, nil)(w, r)
	})
	// This phone reclaimed the asset earlier: an old offloaded row, same hash.
	q := bindingEngine.queue
	if err := q.RecordLocalMediaWithBaseline(oldID, dlNodeUUID, sum, "ACTIVE", 21, 1); err != nil {
		t.Fatal(err)
	}
	if err := q.SetMediaOffloaded(oldID, true); err != nil {
		t.Fatal(err)
	}
	dest := filepath.Join(t.TempDir(), "p.jpg")
	if err := BindingDownloadServerAsset(dlNodeUUID, sum, dest); err != nil {
		t.Fatal(err)
	}

	for name, args := range map[string][5]any{
		"empty local id": {"", dlNodeUUID, sum, int64(1), int64(1)},
		"empty node":     {newID, "", sum, int64(1), int64(1)},
		"short hash":     {newID, dlNodeUUID, "abc", int64(1), int64(1)},
		"non-hex hash":   {newID, dlNodeUUID, strings.Repeat("z", 64), int64(1), int64(1)},
	} {
		err := BindingRecordDownloadedMedia(args[0].(string), args[1].(string), args[2].(string), args[3].(int64), args[4].(int64))
		if be, ok := err.(*Error); !ok || be.Code != CodeInvalidInput {
			t.Errorf("%s: err = %v", name, err)
		}
	}

	if err := BindingRecordDownloadedMedia(newID, dlNodeUUID, strings.ToUpper(sum), 0, 0); err != nil {
		t.Fatal(err)
	}
	// A second record updates only the baseline.
	if err := BindingRecordDownloadedMedia(newID, dlNodeUUID, sum, 21, 1700000000); err != nil {
		t.Fatal(err)
	}
	m, err := bindingEngine.queue.GetMediaByLocalID(newID)
	if err != nil || m.SizeBytes != 21 || m.ModifiedUnix != 1700000000 || m.IsOffloaded ||
		m.LifecycleState != "ACTIVE" || m.NodeUUID != dlNodeUUID || m.Blake3Hash != sum {
		t.Fatalf("row = %+v, %v", m, err)
	}

	statuses, err := BindingGetAllMediaStatuses()
	if err != nil || !strings.Contains(statuses, `"`+newID+`":"COMPLETED"`) {
		t.Fatalf("statuses = %s, %v", statuses, err)
	}
	var uploads, events int
	db := bindingEngine.queue.DB()
	_ = db.QueryRow(`SELECT COUNT(*) FROM upload_queue`).Scan(&uploads)
	_ = db.QueryRow(`SELECT COUNT(*) FROM event_queue`).Scan(&events)
	if uploads != 0 || events != 0 {
		t.Fatalf("uploads=%d events=%d, want none", uploads, events)
	}

	page, err := BindingListServerAssetsPage()
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(page, `"localId":"`+newID+`"`) || !strings.Contains(page, `"isOffloaded":false`) ||
		!strings.Contains(page, `"serverOnly":false`) {
		t.Fatalf("page = %s", page)
	}
}

func TestBindingIsDownloadedCopyAndForget(t *testing.T) {
	sum := strings.Repeat("c", 64)
	newBindingDownloadEngine(t, func(w http.ResponseWriter, r *http.Request) {})
	if err := bindingEngine.queue.RecordLocalMediaWithBaseline("up://1", "node-up", sum, "ACTIVE", 10, 20); err != nil {
		t.Fatal(err)
	}
	if err := BindingRecordDownloadedMedia("dl://1", dlNodeUUID, sum, 1, 2); err != nil {
		t.Fatal(err)
	}
	for id, want := range map[string]bool{"dl://1": true, "up://1": false, "nope": false} {
		if got, err := BindingIsDownloadedCopy(id); err != nil || got != want {
			t.Errorf("IsDownloadedCopy(%q) = %v, %v; want %v", id, got, err, want)
		}
	}
	if _, err := BindingIsDownloadedCopy(""); err == nil {
		t.Error("empty id accepted")
	}
	// Enqueueing a localID that was once a downloaded copy clears the mark.
	if err := BindingRecordDownloadedMedia("dl://2", dlNodeUUID, sum, 1, 2); err != nil {
		t.Fatal(err)
	}
	if err := bindingEngine.queue.RecordLocalMediaWithBaseline("dl://2", dlNodeUUID, sum, "ACTIVE", 10, 20); err != nil {
		t.Fatal(err)
	}
	if ok, _ := BindingIsDownloadedCopy("dl://2"); ok {
		t.Fatal("re-recorded row still marked as a downloaded copy")
	}
	if err := BindingForgetDownloadedMedia("up://1"); err != nil {
		t.Fatal(err)
	}
	if m, err := bindingEngine.queue.GetMediaByLocalID("up://1"); err != nil || m.NodeUUID != "node-up" || m.SizeBytes != 10 {
		t.Fatalf("uploaded row touched: %+v %v", m, err)
	}
	if err := BindingForgetDownloadedMedia("dl://1"); err != nil {
		t.Fatal(err)
	}
	if ok, _ := BindingIsDownloadedCopy("dl://1"); ok {
		t.Fatal("downloaded row survived forget")
	}
}
