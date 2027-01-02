package branchdam

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"sync"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
)

// One SyncBatch handshakes, fetches the removals the server queued, stores
// the one that maps to a local item for the user, acks the unknown one as
// not_found, and the shell's later answer goes out too: the production wiring.
func TestSyncBatch_FetchesAndAcksRemovals(t *testing.T) {
	var mu sync.Mutex
	var acks []client.RemovalResult
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		switch r.URL.Path {
		case "/api/v1/agent/handshake":
			n := int64(2)
			_ = json.NewEncoder(w).Encode(client.HandshakeResponse{OK: true, PendingRemovalsCount: &n})
		case "/api/v1/agent/removals":
			_ = json.NewEncoder(w).Encode(client.RemovalList{Items: []client.Removal{
				{ID: 1, NodeUUID: "n1", FileName: "a.jpg", TrashedAt: 5},
				{ID: 2, NodeUUID: "nobody", FileName: "b.jpg", TrashedAt: 6},
			}})
		case "/api/v1/agent/removals/ack":
			var body client.RemovalAck
			_ = json.NewDecoder(r.Body).Decode(&body)
			acks = append(acks, body.Results...)
			_, _ = w.Write([]byte(`{"recorded":1,"ignored":[]}`))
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
	if err := e.queue.RecordLocalMedia("content://media/1", "n1", "h1", "ACTIVE"); err != nil {
		t.Fatal(err)
	}

	if _, err := e.SyncBatch(SyncOptions{TimeoutSecs: 10, IncludeEvents: true}); err != nil {
		t.Fatalf("SyncBatch: %v", err)
	}
	got, err := e.PendingRemovalsJSON()
	if err != nil {
		t.Fatal(err)
	}
	var pending []map[string]any
	if err := json.Unmarshal([]byte(got), &pending); err != nil {
		t.Fatal(err)
	}
	if len(pending) != 1 || pending[0]["localId"] != "content://media/1" || pending[0]["fileName"] != "a.jpg" {
		t.Fatalf("pending = %s, want only removal 1 mapped to its local item", got)
	}
	mu.Lock()
	if len(acks) != 1 || acks[0].ID != 2 || acks[0].Result != "not_found" {
		t.Fatalf("acks after sync = %+v, want removal 2 not_found", acks)
	}
	mu.Unlock()

	if err := e.RecordRemovalResults(`{"1":"removed"}`); err != nil {
		t.Fatalf("RecordRemovalResults: %v", err)
	}
	mu.Lock()
	if len(acks) != 2 || acks[1].ID != 1 || acks[1].Result != "removed" {
		t.Fatalf("acks = %+v, want removal 1 removed", acks)
	}
	mu.Unlock()
	if removed, _ := e.IsRemovedByServer("content://media/1"); !removed {
		t.Error("IsRemovedByServer = false after the item was removed")
	}
	if err := e.RecordRemovalResults(`{"x":"removed"}`); err == nil {
		t.Error("a non-numeric removal id was accepted")
	}
}

func TestRecordRemovalResults_ErrorCodes(t *testing.T) {
	e, err := NewEngine(EngineOptions{
		DBPath: filepath.Join(t.TempDir(), "engine.db"), BaseURL: "https://example.test",
		APIKey: "k", AgentID: "pixel",
	})
	if err != nil {
		t.Fatal(err)
	}
	defer e.Close()

	// Unknown status is a validation error -> CodeInvalidInput.
	err = e.RecordRemovalResults(`{"1":"bogus"}`)
	var be *Error
	if !errors.As(err, &be) || be.Code != CodeInvalidInput {
		t.Fatalf("unknown status err = %v, want *Error with Code=%s", err, CodeInvalidInput)
	}

	// Simulate a DB failure (e.g. SQLITE_BUSY / I/O error) -> CodeDBError.
	if err := e.queue.DB().Close(); err != nil {
		t.Fatalf("close underlying db: %v", err)
	}
	err = e.RecordRemovalResults(`{"1":"removed"}`)
	be = nil
	if !errors.As(err, &be) || be.Code != CodeDBError {
		t.Fatalf("db error err = %v, want *Error with Code=%s", err, CodeDBError)
	}
}
