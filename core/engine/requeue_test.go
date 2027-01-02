package engine

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// EnqueueLocalCaptureWithBaseline must release e.uploadRecordMu before calling
// TusDelete for a requeued upload's stale URL, so a slow/unreachable server
// cannot stall concurrent enqueues or upload completions.
func TestEnqueueLocalCapture_ReleasesUploadRecordMuBeforeTusDelete(t *testing.T) {
	deleteStarted := make(chan string, 1)
	releaseDelete := make(chan struct{})
	var deleteCalls atomic.Int32

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodDelete {
			deleteCalls.Add(1)
			deleteStarted <- r.URL.Path
			<-releaseDelete
			w.WriteHeader(http.StatusNoContent)
			return
		}
		http.NotFound(w, r)
	}))
	defer srv.Close()

	dir := t.TempDir()
	q, err := queue.Open(filepath.Join(dir, "queue.db"))
	if err != nil {
		t.Fatalf("queue.Open: %v", err)
	}
	defer func() { _ = q.Close() }()

	c := client.New(client.Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})
	eng := New(q, c)

	filePath := filepath.Join(dir, "photo.jpg")
	if err := os.WriteFile(filePath, []byte("test-photo-bytes"), 0o644); err != nil {
		t.Fatal(err)
	}

	first, err := eng.EnqueueLocalCaptureWithBaseline(filePath, "photo.jpg", 1000, "L1", "Pixel", "", LocalFileState{})
	if err != nil {
		t.Fatalf("initial enqueue: %v", err)
	}
	staleURL := srv.URL + "/api/v1/agent/uploads/tus/stale-123"
	if err := q.SetTusUploadURL(first.ID, staleURL); err != nil {
		t.Fatalf("SetTusUploadURL: %v", err)
	}
	if err := q.RequestReupload("L1"); err != nil {
		t.Fatalf("RequestReupload: %v", err)
	}

	done := make(chan error, 1)
	go func() {
		_, err := eng.EnqueueLocalCaptureWithBaseline(filePath, "photo.jpg", 1000, "L1", "Pixel", "", LocalFileState{})
		done <- err
	}()

	select {
	case path := <-deleteStarted:
		if path != "/api/v1/agent/uploads/tus/stale-123" {
			close(releaseDelete)
			t.Fatalf("DELETE path = %q, want /api/v1/agent/uploads/tus/stale-123", path)
		}
	case <-time.After(5 * time.Second):
		close(releaseDelete)
		t.Fatal("timed out waiting for TusDelete")
	}

	// While TusDelete is blocked on the server, uploadRecordMu must already be unlocked.
	if !eng.uploadRecordMu.TryLock() {
		close(releaseDelete)
		t.Fatal("e.uploadRecordMu is still held during TusDelete")
	}
	eng.uploadRecordMu.Unlock()

	close(releaseDelete)
	if err := <-done; err != nil {
		t.Fatalf("requeue EnqueueLocalCaptureWithBaseline: %v", err)
	}
	if got := deleteCalls.Load(); got != 1 {
		t.Errorf("DELETE calls = %d, want 1", got)
	}
}
