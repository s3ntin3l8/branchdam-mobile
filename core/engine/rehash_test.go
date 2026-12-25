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

// TestSyncUploads_EditedRepointedFileDoesNotMoveFirstOwner: X and Y are
// identical, X's row is retried or repointed with Y's file, and that file is
// edited before the sync. X's content never reaches the server, so X must not
// read as backed up (#698).
func TestSyncUploads_EditedRepointedFileDoesNotMoveFirstOwner(t *testing.T) {
	cases := map[string]func(t *testing.T, q *queue.Queue, id int64, xPath string){
		"retry of a failed row": func(t *testing.T, q *queue.Queue, id int64, _ string) {
			if err := q.MarkUploadFailed(id, "simulated failure", 1); err != nil {
				t.Fatal(err)
			}
		},
		"pending row whose file is gone": func(t *testing.T, _ *queue.Queue, _ int64, xPath string) {
			if err := os.Remove(xPath); err != nil {
				t.Fatal(err)
			}
		},
	}
	for name, breakX := range cases {
		t.Run(name, func(t *testing.T) {
			eng, q, dir := newUploadTestEngine(t, &uploadServer{})
			xPath, yPath := filepath.Join(dir, "x.jpg"), filepath.Join(dir, "y.jpg")
			enqueue := func(path, localID string) *queue.UploadItem {
				t.Helper()
				if err := os.WriteFile(path, []byte("content A"), 0o644); err != nil {
					t.Fatal(err)
				}
				item, err := eng.EnqueueLocalCaptureWithBaseline(path, filepath.Base(path), 1700000000, localID, "", "",
					LocalFileState{SizeBytes: 9, ModifiedUnix: 1700000000})
				if err != nil {
					t.Fatalf("enqueue %s: %v", localID, err)
				}
				return item
			}
			first := enqueue(xPath, "X")
			breakX(t, q, first.ID, xPath)
			if item := enqueue(yPath, "Y"); item.ID != first.ID || item.LocalPath != yPath {
				t.Fatalf("setup: got row %d at %q, want row %d repointed to %q", item.ID, item.LocalPath, first.ID, yPath)
			}
			if err := os.WriteFile(yPath, []byte("content B, edited"), 0o644); err != nil {
				t.Fatal(err)
			}

			if n, err := eng.SyncUploads(context.Background(), 10); err != nil || n != 1 {
				t.Fatalf("SyncUploads: n=%d err=%v", n, err)
			}
			if st, err := eng.GetMediaStatus("X"); err != nil || st != "NOT_ENQUEUED" {
				t.Errorf("GetMediaStatus(X) = %q, %v, want NOT_ENQUEUED", st, err)
			}
			if st, err := eng.GetMediaStatus("Y"); err != nil || st != "COMPLETED" {
				t.Errorf("GetMediaStatus(Y) = %q, %v, want COMPLETED", st, err)
			}
		})
	}
}
