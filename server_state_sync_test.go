package branchdam

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
)

// One SyncBatch with uploads uploads the item and then refreshes its server
// state through node-status: this pins the production wiring of the refresh.
func TestSyncBatch_RefreshesServerStates(t *testing.T) {
	lifecycle := "TRASHED"
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/v1/agent/check-content":
			_ = json.NewEncoder(w).Encode(client.ContentCheckResult{Found: false})
		case "/api/v1/agent/upload":
			_, _ = io.Copy(io.Discard, r.Body)
			w.WriteHeader(http.StatusCreated)
			_ = json.NewEncoder(w).Encode(client.UploadResponse{
				OK: true, NodeUUID: "n1", Blake3Hash: r.Header.Get("X-Blake3-Hash"), Status: "UPLOADED",
			})
		case "/api/v1/agent/node-status":
			_ = json.NewEncoder(w).Encode(client.NodeStatusResponse{Statuses: []client.NodeStatusItem{
				{NodeUUID: "n1", Found: true, LifecycleState: lifecycle},
			}})
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()
	e, err := NewEngine(EngineOptions{
		DBPath: filepath.Join(t.TempDir(), "engine.db"), BaseURL: srv.URL,
		APIKey: "k", AgentID: "pixel", DevCleartextHosts: []string{"127.0.0.1"},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer e.Close()
	p := filepath.Join(t.TempDir(), "a.jpg")
	if err := os.WriteFile(p, []byte("bytes"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := e.EnqueueMedia(EnqueueMediaOptions{LocalPath: p, Filename: "a.jpg", LocalID: "local:a"}); err != nil {
		t.Fatal(err)
	}

	if _, err := e.SyncBatch(SyncOptions{TimeoutSecs: 10, IncludeUploads: true}); err != nil {
		t.Fatalf("SyncBatch: %v", err)
	}
	if got, _ := e.GetServerStates(); got["local:a"] != "trashed" {
		t.Fatalf("states = %v, want local:a trashed after one sync", got)
	}

	// Restored on the server: the next sync returns it to live.
	lifecycle = "ACTIVE"
	if _, err := e.SyncBatch(SyncOptions{TimeoutSecs: 10, IncludeUploads: true}); err != nil {
		t.Fatalf("SyncBatch: %v", err)
	}
	if got, _ := e.GetServerStates(); got["local:a"] != "live" {
		t.Fatalf("states = %v, want local:a live", got)
	}
}
