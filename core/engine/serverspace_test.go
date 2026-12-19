package engine

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// spaceServer is a mock agent server whose handshake advertises an
// ingestTarget and whose upload route answers 507 while full is set.
type spaceServer struct {
	mu      sync.Mutex
	target  *client.IngestTarget // nil: no ingestTarget in the handshake
	full    atomic.Bool
	uploads atomic.Int64
	shakes  atomic.Int64
}

func (s *spaceServer) setTarget(t *client.IngestTarget) {
	s.mu.Lock()
	s.target = t
	s.mu.Unlock()
}

func (s *spaceServer) handler(w http.ResponseWriter, r *http.Request) {
	switch r.URL.Path {
	case "/api/v1/agent/handshake":
		s.shakes.Add(1)
		s.mu.Lock()
		resp := client.HandshakeResponse{OK: true, IngestTarget: s.target}
		s.mu.Unlock()
		_ = json.NewEncoder(w).Encode(resp)
	case "/api/v1/agent/check-content":
		_ = json.NewEncoder(w).Encode(client.ContentCheckResult{Found: false})
	case "/api/v1/agent/upload":
		n := s.uploads.Add(1)
		if s.full.Load() {
			w.WriteHeader(http.StatusInsufficientStorage)
			_, _ = w.Write([]byte(`{"error":"STORAGE_FULL"}`))
			return
		}
		w.WriteHeader(http.StatusCreated)
		_ = json.NewEncoder(w).Encode(client.UploadResponse{
			OK: true, NodeUUID: "node-" + string(rune('a'+n)), Blake3Hash: r.Header.Get("X-Blake3-Hash"),
		})
	default:
		http.NotFound(w, r)
	}
}

func newSpaceTestEngine(t *testing.T, srv *spaceServer) (*Engine, *queue.Queue, string) {
	t.Helper()
	dir := t.TempDir()
	q, err := queue.Open(filepath.Join(dir, "q.db"))
	if err != nil {
		t.Fatalf("queue.Open: %v", err)
	}
	t.Cleanup(func() { _ = q.Close() })
	ts := httptest.NewServer(http.HandlerFunc(srv.handler))
	t.Cleanup(ts.Close)
	c := client.New(client.Config{BaseURL: ts.URL, APIKey: "k", AgentID: "pixel"})
	return New(q, c), q, dir
}

const gib = int64(1) << 30

// A 507 STORAGE_FULL leaves every claimed item pending with its retry count
// unchanged, stops the batch, and reports the paused state; the next sync
// does not touch the queue while the server stays full.
func TestSyncUploads_StorageFullPausesWithoutUsingRetries(t *testing.T) {
	srv := &spaceServer{}
	srv.full.Store(true)
	eng, q, dir := newSpaceTestEngine(t, srv)
	items := []*queue.UploadItem{
		enqueueFile(t, eng, dir, "a.dng", []byte("aaaa")),
		enqueueFile(t, eng, dir, "b.dng", []byte("bbbb")),
	}

	n, err := eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 0 {
		t.Fatalf("SyncUploads = %d, %v; want 0, nil", n, err)
	}
	if got := srv.uploads.Load(); got != 1 {
		t.Errorf("uploads attempted = %d, want 1 (the batch stops at the first 507)", got)
	}
	assertNoInProgress(t, q)
	assertUploadsPendingUntouched(t, q, items...)
	if !eng.ServerStorage().Paused {
		t.Error("ServerStorage().Paused = false after a 507")
	}

	// Still full, and now the handshake says so: a later sync stays paused and does not try an upload.
	srv.setTarget(&client.IngestTarget{FreeBytes: 0, TotalBytes: 100 * gib, LowSpace: true})
	if n, err := eng.SyncUploads(context.Background(), 10); err != nil || n != 0 {
		t.Fatalf("second SyncUploads = %d, %v", n, err)
	}
	if got := srv.uploads.Load(); got != 1 {
		t.Errorf("uploads attempted = %d while paused, want still 1", got)
	}
	assertUploadsPendingUntouched(t, q, items...)
}

// The pause lifts by itself when a later handshake no longer reports lowSpace.
func TestSyncUploads_ResumesWhenHandshakeShowsRoom(t *testing.T) {
	srv := &spaceServer{}
	srv.full.Store(true)
	srv.setTarget(&client.IngestTarget{StorageLocationID: 3, FreeBytes: 0, TotalBytes: 100 * gib, LowSpace: true})
	eng, q, dir := newSpaceTestEngine(t, srv)
	item := enqueueFile(t, eng, dir, "a.dng", []byte("aaaa"))

	if _, err := eng.SyncUploads(context.Background(), 10); err != nil {
		t.Fatal(err)
	}
	st := eng.ServerStorage()
	if !st.Paused || !st.Known || !st.LowSpace {
		t.Fatalf("ServerStorage = %+v, want known, low and paused", st)
	}

	// Space is freed.
	srv.full.Store(false)
	srv.setTarget(&client.IngestTarget{StorageLocationID: 3, FreeBytes: 60 * gib, TotalBytes: 100 * gib})
	n, err := eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 1 {
		t.Fatalf("SyncUploads after space was freed = %d, %v; want 1, nil", n, err)
	}
	if eng.ServerStorage().Paused {
		t.Error("still paused after the handshake showed room")
	}
	if row := uploadRow(t, q, item.ID); row.Status != queue.UploadCompleted {
		t.Errorf("item status = %s, want COMPLETED", row.Status)
	}

	// The auto-resume handshake is fresh, so the next sync must not repeat it.
	shakes := srv.shakes.Load()
	if _, err := eng.SyncUploads(context.Background(), 10); err != nil {
		t.Fatal(err)
	}
	if got := srv.shakes.Load(); got != shakes {
		t.Errorf("handshakes = %d after a follow-up sync, want still %d", got, shakes)
	}
}

// A manual retry (ResetFailedUploads) lifts the pause without a handshake.
func TestResetFailedUploads_LiftsServerFullPause(t *testing.T) {
	srv := &spaceServer{}
	srv.full.Store(true)
	srv.setTarget(&client.IngestTarget{FreeBytes: 0, TotalBytes: 100 * gib, LowSpace: true})
	eng, _, dir := newSpaceTestEngine(t, srv)
	enqueueFile(t, eng, dir, "a.dng", []byte("aaaa"))
	if _, err := eng.SyncUploads(context.Background(), 10); err != nil {
		t.Fatal(err)
	}
	if !eng.ServerStorage().Paused {
		t.Fatal("not paused after a 507")
	}
	if _, err := eng.ResetFailedUploads(); err != nil {
		t.Fatal(err)
	}
	if eng.ServerStorage().Paused {
		t.Error("manual retry did not lift the pause")
	}
	srv.full.Store(false)
	srv.setTarget(nil)
	if n, err := eng.SyncUploads(context.Background(), 10); err != nil || n != 1 {
		t.Fatalf("SyncUploads after the manual retry = %d, %v; want 1, nil", n, err)
	}
}

// A batch larger than the advertised free space (less the margin) is not
// started: no upload is attempted, the items stay pending, uploads pause.
func TestSyncUploads_BatchLargerThanFreeSpaceIsNotStarted(t *testing.T) {
	srv := &spaceServer{}
	// 4 KiB free beyond the margin; the two 3 KiB files need 6 KiB.
	srv.setTarget(&client.IngestTarget{StorageLocationID: 3, FreeBytes: ServerSpaceMargin + 4096, TotalBytes: 100 * gib})
	eng, q, dir := newSpaceTestEngine(t, srv)
	items := []*queue.UploadItem{
		enqueueFile(t, eng, dir, "a.dng", bytes.Repeat([]byte("a"), 3072)),
		enqueueFile(t, eng, dir, "b.dng", bytes.Repeat([]byte("b"), 3072)),
	}

	n, err := eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 0 {
		t.Fatalf("SyncUploads = %d, %v; want 0, nil", n, err)
	}
	if got := srv.uploads.Load(); got != 0 {
		t.Errorf("uploads attempted = %d, want 0", got)
	}
	assertNoInProgress(t, q)
	assertUploadsPendingUntouched(t, q, items...)
	st := eng.ServerStorage()
	if !st.Paused || st.FreeBytes != ServerSpaceMargin+4096 {
		t.Errorf("ServerStorage = %+v, want paused with the advertised free space", st)
	}

	// Still too little room: the pause holds.
	if _, err := eng.SyncUploads(context.Background(), 10); err != nil {
		t.Fatal(err)
	}
	if got := srv.uploads.Load(); got != 0 {
		t.Errorf("uploads attempted = %d while paused, want 0", got)
	}

	// Room for the batch: it resumes and uploads both.
	srv.setTarget(&client.IngestTarget{StorageLocationID: 3, FreeBytes: ServerSpaceMargin + 8192, TotalBytes: 100 * gib, LowSpace: true})
	if n, err := eng.SyncUploads(context.Background(), 10); err != nil || n != 2 {
		t.Fatalf("SyncUploads with room = %d, %v; want 2, nil", n, err)
	}
}

// A batch that fits goes out, and a server without an ingestTarget is
// "unknown", never "full".
func TestSyncUploads_FittingBatchAndUnknownSpaceUpload(t *testing.T) {
	srv := &spaceServer{}
	srv.setTarget(&client.IngestTarget{FreeBytes: 50 * gib, TotalBytes: 100 * gib})
	eng, _, dir := newSpaceTestEngine(t, srv)
	enqueueFile(t, eng, dir, "a.dng", []byte("aaaa"))
	if n, err := eng.SyncUploads(context.Background(), 10); err != nil || n != 1 {
		t.Fatalf("fitting batch = %d, %v; want 1, nil", n, err)
	}

	srv2 := &spaceServer{}
	eng2, _, dir2 := newSpaceTestEngine(t, srv2)
	enqueueFile(t, eng2, dir2, "b.dng", []byte("bbbb"))
	if n, err := eng2.SyncUploads(context.Background(), 10); err != nil || n != 1 {
		t.Fatalf("unknown space = %d, %v; want 1, nil", n, err)
	}
	if st := eng2.ServerStorage(); st.Known || st.Paused {
		t.Errorf("ServerStorage = %+v, want unknown and not paused", st)
	}
}
