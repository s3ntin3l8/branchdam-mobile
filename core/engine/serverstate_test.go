package engine

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// stateServer answers node-status from a mutable lifecycle map and records
// the size of every request.
type stateServer struct {
	mu        sync.Mutex
	lifecycle map[string]string // node -> lifecycleState; absent = not found
	sizes     []int
}

func (s *stateServer) handler(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/api/v1/agent/node-status" {
		http.NotFound(w, r)
		return
	}
	var req client.NodeStatusRequest
	_ = json.NewDecoder(r.Body).Decode(&req)
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sizes = append(s.sizes, len(req.NodeUUIDs))
	var out client.NodeStatusResponse
	for _, n := range req.NodeUUIDs {
		lc, ok := s.lifecycle[n]
		out.Statuses = append(out.Statuses, client.NodeStatusItem{NodeUUID: n, Found: ok, LifecycleState: lc})
	}
	_ = json.NewEncoder(w).Encode(out)
}

func newStateEngine(t *testing.T, s *stateServer) (*Engine, *queue.Queue) {
	t.Helper()
	q, err := queue.Open(filepath.Join(t.TempDir(), "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = q.Close() })
	srv := httptest.NewServer(http.HandlerFunc(s.handler))
	t.Cleanup(srv.Close)
	return New(q, client.New(client.Config{BaseURL: srv.URL, AgentID: "a"})), q
}

func TestRefreshServerStates_TrashedThenRestored(t *testing.T) {
	s := &stateServer{lifecycle: map[string]string{"n1": "TRASHED", "n2": "ACTIVE"}}
	eng, q := newStateEngine(t, s)
	_ = q.RecordLocalMedia("l1", "n1", "h1", "ACTIVE")
	_ = q.RecordLocalMedia("l2", "n2", "h2", "ACTIVE")
	_ = q.RecordLocalMedia("l3", "n3", "h3", "ACTIVE") // server has no n3

	if n, err := eng.RefreshServerStates(context.Background(), 0); err != nil || n != 3 {
		t.Fatalf("refresh = %d, %v", n, err)
	}
	got, _ := eng.GetServerStates()
	want := map[string]string{"l1": "trashed", "l2": "live", "l3": "missing"}
	for k, v := range want {
		if got[k] != v {
			t.Fatalf("state[%s] = %q, want %q (all: %v)", k, got[k], v, got)
		}
	}
	// The media status stays COMPLETED: the shells key staging cleanup on it.
	if st, _ := eng.GetMediaStatus("l1"); st != "COMPLETED" {
		t.Fatalf("media status = %q", st)
	}

	// Restored on the server: the next refresh returns it to live.
	s.mu.Lock()
	s.lifecycle["n1"] = "ACTIVE"
	s.mu.Unlock()
	if _, err := eng.RefreshServerStates(context.Background(), 0); err != nil {
		t.Fatal(err)
	}
	got, _ = eng.GetServerStates()
	if got["l1"] != "live" {
		t.Fatalf("restored item state = %q, want live", got["l1"])
	}
}

func TestRefreshServerStates_BatchedAndLimitedPerCycle(t *testing.T) {
	s := &stateServer{lifecycle: map[string]string{}}
	eng, q := newStateEngine(t, s)
	const total = 250
	for i := 0; i < total; i++ {
		n := fmt.Sprintf("node-%03d", i)
		s.lifecycle[n] = "ACTIVE"
		_ = q.RecordLocalMedia("local-"+n, n, "h-"+n, "ACTIVE")
	}

	// One cycle asks about at most the limit, in batches of serverRefreshBatch.
	n, err := eng.RefreshServerStates(context.Background(), 150)
	if err != nil || n != 150 {
		t.Fatalf("refresh = %d, %v; want 150", n, err)
	}
	if len(s.sizes) != 2 || s.sizes[0] != serverRefreshBatch || s.sizes[1] != 50 {
		t.Fatalf("request sizes = %v, want [%d 50]", s.sizes, serverRefreshBatch)
	}
	if states, _ := eng.GetServerStates(); len(states) != 150 {
		t.Fatalf("%d states stored after one cycle, want 150", len(states))
	}

	// The next cycle takes the nodes never checked before re-asking the rest.
	if n, err := eng.RefreshServerStates(context.Background(), 150); err != nil || n != 150 {
		t.Fatalf("second refresh = %d, %v", n, err)
	}
	if states, _ := eng.GetServerStates(); len(states) != total {
		t.Fatalf("%d states after two cycles, want %d", len(states), total)
	}
}

func TestRefreshServerStates_SkipsDownloadedCopiesAndKeepsStateOnError(t *testing.T) {
	s := &stateServer{lifecycle: map[string]string{"n1": "TRASHED"}}
	eng, q := newStateEngine(t, s)
	_ = q.RecordLocalMedia("l1", "n1", "h1", "ACTIVE")
	_ = q.RecordDownloadedMedia("saved", "n9", "h9", 1, 1)
	if _, err := eng.RefreshServerStates(context.Background(), 0); err != nil {
		t.Fatal(err)
	}
	if got, _ := eng.GetServerStates(); got["l1"] != "trashed" || got["saved"] != "" {
		t.Fatalf("states = %v", got)
	}
	if len(s.sizes) != 1 || s.sizes[0] != 1 {
		t.Fatalf("a downloaded copy was queried: %v", s.sizes)
	}

	// A failing server leaves the stored state alone.
	eng2 := New(q, client.New(client.Config{BaseURL: "http://127.0.0.1:1", AgentID: "a"}))
	if _, err := eng2.RefreshServerStates(context.Background(), 0); err == nil {
		t.Fatal("expected an error from an unreachable server")
	}
	if got, _ := eng2.GetServerStates(); got["l1"] != "trashed" {
		t.Fatalf("state lost on error: %v", got)
	}
}

func TestNoteUploadLifecycle_OnlyTrashedMarks(t *testing.T) {
	eng, q := newStateEngine(t, &stateServer{})
	_ = q.RecordLocalMedia("l1", "n1", "h1", "ACTIVE")
	eng.noteUploadLifecycle("n1", "ACTIVE")
	if got, _ := eng.GetServerStates(); len(got) != 0 {
		t.Fatalf("ACTIVE marked: %v", got)
	}
	eng.noteUploadLifecycle("n1", "TRASHED")
	if got, _ := eng.GetServerStates(); got["l1"] != "trashed" {
		t.Fatalf("TRASHED not marked: %v", got)
	}
}

// A phone upload of content the server has trashed is answered DEDUPLICATED
// with the trashed node's lifecycleState: the item reads as trashed on the
// server at once, without waiting for a refresh. check-content's
// found:false, trashed:true does the same without sending the bytes.
func TestUploadOfTrashedContent_MarksTrashed(t *testing.T) {
	for _, tc := range []string{"upload", "check-content"} {
		t.Run(tc, func(t *testing.T) {
			uploads := 0
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch r.URL.Path {
				case "/api/v1/agent/check-content":
					if tc == "check-content" {
						_ = json.NewEncoder(w).Encode(client.ContentCheckResult{Found: false, Trashed: true, NodeUUID: "trashed-node"})
						return
					}
					_ = json.NewEncoder(w).Encode(client.ContentCheckResult{})
				case "/api/v1/agent/upload":
					uploads++
					_, _ = io.ReadAll(r.Body)
					_ = json.NewEncoder(w).Encode(client.UploadResponse{
						NodeUUID: "trashed-node", Status: "DEDUPLICATED",
						LifecycleState: "TRASHED", Blake3Hash: r.Header.Get("X-Blake3-Hash"),
					})
				default:
					http.NotFound(w, r)
				}
			}))
			defer srv.Close()
			q, err := queue.Open(filepath.Join(t.TempDir(), "q.db"))
			if err != nil {
				t.Fatal(err)
			}
			defer q.Close()
			eng := New(q, client.New(client.Config{BaseURL: srv.URL, AgentID: "a"}))
			f := filepath.Join(t.TempDir(), "a.jpg")
			if err := os.WriteFile(f, []byte("trashed content"), 0o644); err != nil {
				t.Fatal(err)
			}
			if _, err := eng.EnqueueLocalCapture(f, "a.jpg", 1, "local-1", "", ""); err != nil {
				t.Fatal(err)
			}
			if n, err := eng.SyncUploads(context.Background(), 5); err != nil || n != 1 {
				t.Fatalf("sync = %d, %v", n, err)
			}
			if got, _ := eng.GetServerStates(); got["local-1"] != "trashed" {
				t.Fatalf("states = %v, want local-1 trashed", got)
			}
			if tc == "check-content" && uploads != 0 {
				t.Fatalf("bytes were uploaded despite trashed:true (%d)", uploads)
			}
		})
	}
}

func TestServerStateFor_LifecycleValues(t *testing.T) {
	for _, tc := range []struct {
		found     bool
		lifecycle string
		want      string
	}{
		{true, "ACTIVE", queue.ServerStateLive},
		{true, "HIDDEN", queue.ServerStateLive},
		{true, "TRASHED", queue.ServerStateTrashed},
		{true, "trashed", queue.ServerStateTrashed},
		{true, "MISSING", queue.ServerStateMissing},
		{true, "ARCHIVED", queue.ServerStateMissing},
		{false, "", queue.ServerStateMissing},
	} {
		if got := serverStateFor(tc.found, tc.lifecycle); got != tc.want {
			t.Errorf("serverStateFor(%v, %q) = %q, want %q", tc.found, tc.lifecycle, got, tc.want)
		}
	}
}

// A confirmed "upload again" of an item trashed on the server re-queues the
// completed row and sends the bytes, even though check-content reports the
// content as trashed (which otherwise completes it without an upload).
func TestRequestReupload_SendsBytes(t *testing.T) {
	uploads := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/v1/agent/check-content":
			_ = json.NewEncoder(w).Encode(client.ContentCheckResult{Found: false, Trashed: true, NodeUUID: "n1"})
		case "/api/v1/agent/upload":
			uploads++
			_, _ = io.ReadAll(r.Body)
			_ = json.NewEncoder(w).Encode(client.UploadResponse{
				NodeUUID: "n2", Status: "UPLOADED", Blake3Hash: r.Header.Get("X-Blake3-Hash"),
			})
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()
	q, err := queue.Open(filepath.Join(t.TempDir(), "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer q.Close()
	eng := New(q, client.New(client.Config{BaseURL: srv.URL, AgentID: "a"}))
	f := filepath.Join(t.TempDir(), "a.jpg")
	if err := os.WriteFile(f, []byte("trashed content"), 0o644); err != nil {
		t.Fatal(err)
	}
	item, err := eng.EnqueueLocalCapture(f, "a.jpg", 1, "local-1", "", "")
	if err != nil {
		t.Fatal(err)
	}
	// First sync: the server reports the content trashed, nothing is sent.
	if _, err := eng.SyncUploads(context.Background(), 5); err != nil {
		t.Fatal(err)
	}
	if uploads != 0 {
		t.Fatalf("uploads = %d before the confirmation", uploads)
	}
	if got, _ := eng.GetServerStates(); got["local-1"] != "trashed" {
		t.Fatalf("states = %v, want trashed", got)
	}

	// Without a request, enqueueing again returns the completed row.
	if again, _ := eng.EnqueueLocalCapture(f, "a.jpg", 1, "local-1", "", ""); again.Status != queue.UploadCompleted {
		t.Fatalf("plain re-enqueue status = %s, want COMPLETED", again.Status)
	}

	if err := eng.RequestReupload("local-1"); err != nil {
		t.Fatal(err)
	}
	if got, _ := eng.GetServerStates(); got["local-1"] != "" {
		t.Fatalf("server state not cleared by the request: %v", got)
	}
	requeued, err := eng.EnqueueLocalCapture(f, "a.jpg", 1, "local-1", "", "")
	if err != nil {
		t.Fatal(err)
	}
	if requeued.ID != item.ID || requeued.Status != queue.UploadPending {
		t.Fatalf("requeued = id %d %s, want id %d PENDING", requeued.ID, requeued.Status, item.ID)
	}
	if st, _ := eng.GetMediaStatus("local-1"); st != "PENDING" {
		t.Fatalf("media status = %q, want PENDING", st)
	}
	if n, err := eng.SyncUploads(context.Background(), 5); err != nil || n != 1 {
		t.Fatalf("sync = %d, %v", n, err)
	}
	if uploads != 1 {
		t.Fatalf("uploads = %d, want the confirmed re-upload to reach the server", uploads)
	}
	if q.IsForcedReupload(item.ID) {
		t.Fatal("force flag survived completion")
	}
}

// A trashed edit recorded only under a versioned "<id>/edit/<hash>" row (no
// legacy "<id>/edit" row) is still re-uploaded when the shell requests and
// enqueues the legacy "<id>/edit" id.
func TestRequestReupload_LegacyEditIDCoversVersionedRow(t *testing.T) {
	uploads := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/v1/agent/check-content":
			_ = json.NewEncoder(w).Encode(client.ContentCheckResult{Found: false, Trashed: true, NodeUUID: "n1"})
		case "/api/v1/agent/upload":
			uploads++
			_, _ = io.ReadAll(r.Body)
			_ = json.NewEncoder(w).Encode(client.UploadResponse{
				NodeUUID: "n2", Status: "UPLOADED", Blake3Hash: r.Header.Get("X-Blake3-Hash"),
			})
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()
	q, err := queue.Open(filepath.Join(t.TempDir(), "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer q.Close()
	eng := New(q, client.New(client.Config{BaseURL: srv.URL, AgentID: "a"}))
	f := filepath.Join(t.TempDir(), "a-edit.jpg")
	if err := os.WriteFile(f, []byte("edited content"), 0o644); err != nil {
		t.Fatal(err)
	}
	const versioned, legacy = "a/edit/abc123", "a/edit"
	item, err := eng.EnqueueLocalCapture(f, "a-edit.jpg", 1, versioned, "", "")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := eng.SyncUploads(context.Background(), 5); err != nil {
		t.Fatal(err)
	}
	if got, _ := eng.GetServerStates(); got[versioned] != "trashed" {
		t.Fatalf("states = %v, want %s trashed", got, versioned)
	}

	if err := eng.RequestReupload(legacy); err != nil {
		t.Fatal(err)
	}
	if got, _ := eng.GetServerStates(); got[versioned] != "" {
		t.Fatalf("versioned server state not cleared: %v", got)
	}
	requeued, err := eng.EnqueueLocalCapture(f, "a-edit.jpg", 1, legacy, "", "")
	if err != nil {
		t.Fatal(err)
	}
	if requeued.ID != item.ID || requeued.Status != queue.UploadPending {
		t.Fatalf("requeued = id %d %s, want id %d PENDING", requeued.ID, requeued.Status, item.ID)
	}
	if n, err := eng.SyncUploads(context.Background(), 5); err != nil || n != 1 {
		t.Fatalf("sync = %d, %v", n, err)
	}
	if uploads != 1 {
		t.Fatalf("uploads = %d, want the edit bytes sent", uploads)
	}
	if got, _ := eng.GetServerStates(); got[versioned] == "trashed" || got[legacy] == "trashed" {
		t.Fatalf("trashed state not cleared: %v", got)
	}
}
