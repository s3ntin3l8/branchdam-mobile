package engine

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// TestSyncUploads_EditedDuplicateDoesNotMakeTwinReclaimable: two identical
// photos share one upload row, and one is edited in place (same staged path)
// before the sync. The other photo's content never reaches the server, so it
// must not read as backed up or be reclaimable (#584).
func TestSyncUploads_EditedDuplicateDoesNotMakeTwinReclaimable(t *testing.T) {
	dir := t.TempDir()
	q, err := queue.Open(filepath.Join(dir, "queue.db"))
	if err != nil {
		t.Fatalf("open queue: %v", err)
	}
	defer q.Close()

	const nodeUUID = "node-584"
	var serverHash string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/v1/agent/upload":
			_, _ = io.Copy(io.Discard, r.Body)
			serverHash = r.Header.Get("X-Blake3-Hash")
			_ = json.NewEncoder(w).Encode(client.UploadResponse{OK: true, NodeUUID: nodeUUID, Blake3Hash: serverHash})
		case "/api/v1/agent/node-status":
			_ = json.NewEncoder(w).Encode(client.NodeStatusResponse{Statuses: []client.NodeStatusItem{{
				NodeUUID: nodeUUID, Found: true, Verified: true, Tier: ReclaimTier,
				LifecycleState: "ACTIVE", FullHash: serverHash,
			}}})
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	eng := New(q, client.New(client.Config{BaseURL: server.URL, APIKey: "test", AgentID: "pixel"}))

	xPath, yPath := filepath.Join(dir, "x.jpg"), filepath.Join(dir, "y.jpg")
	baseline := LocalFileState{SizeBytes: int64(len("content A")), ModifiedUnix: 1700000000}
	enqueue := func(path, localID, content string, state LocalFileState) *queue.UploadItem {
		t.Helper()
		if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
		item, err := eng.EnqueueLocalCaptureWithBaseline(path, filepath.Base(path), 1700000000, localID, "", "", state)
		if err != nil {
			t.Fatalf("enqueue %s: %v", localID, err)
		}
		return item
	}
	original := enqueue(xPath, "X", "content A", baseline)
	enqueue(yPath, "Y", "content A", baseline)
	enqueue(xPath, "X", "content B, edited", LocalFileState{SizeBytes: 17, ModifiedUnix: 1700000100})

	if _, err := eng.SyncUploads(context.Background(), 10); err != nil {
		t.Fatalf("SyncUploads: %v", err)
	}
	if serverHash == original.Blake3Hash {
		t.Fatal("setup: the server was expected to receive only the edited content")
	}

	statuses, err := eng.GetAllMediaStatuses()
	if err != nil {
		t.Fatal(err)
	}
	// No upload row, so no key: both shells read a missing key as NOT_ENQUEUED.
	if st, ok := statuses["Y"]; ok {
		t.Errorf("GetAllMediaStatuses[Y] = %q, want no entry", st)
	}
	if st, err := eng.GetMediaStatus("Y"); err != nil || st != "NOT_ENQUEUED" {
		t.Errorf("GetMediaStatus(Y) = %q, %v, want NOT_ENQUEUED", st, err)
	}
	verdict, _ := eng.SafeSpaceReclaim(context.Background(), "Y", baseline)
	if verdict.Eligible {
		t.Fatalf("Y is eligible for reclaim although its content was never uploaded")
	}

	// Enqueueing Y again sends its own content.
	enqueue(yPath, "Y", "content A", baseline)
	if _, err := eng.SyncUploads(context.Background(), 10); err != nil {
		t.Fatalf("SyncUploads: %v", err)
	}
	if serverHash != original.Blake3Hash {
		t.Errorf("server received %q, want Y's content %q", serverHash, original.Blake3Hash)
	}
}
