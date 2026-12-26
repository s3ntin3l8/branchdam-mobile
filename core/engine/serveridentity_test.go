package engine

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"sync/atomic"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// identityServer is a branchDAM with the given serverId ("" for a server
// without the field) that takes any upload as node.
type identityServer struct {
	id, node string
	uploads  atomic.Int32
	// down fails the handshake while every other route works.
	down atomic.Bool
}

func (s *identityServer) handler(w http.ResponseWriter, r *http.Request) {
	switch r.URL.Path {
	case "/api/v1/agent/handshake":
		if s.down.Load() {
			http.Error(w, "down", http.StatusServiceUnavailable)
			return
		}
		_ = json.NewEncoder(w).Encode(client.HandshakeResponse{OK: true, ServerID: s.id})
	case "/api/v1/agent/upload":
		_, _ = io.Copy(io.Discard, r.Body)
		s.uploads.Add(1)
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "nodeUuid": s.node, "blake3Hash": r.Header.Get("X-Blake3-Hash")})
	default:
		http.NotFound(w, r)
	}
}

type identityPhone struct {
	t    *testing.T
	q    *queue.Queue
	path string
}

func newIdentityPhone(t *testing.T) *identityPhone {
	t.Helper()
	dir := t.TempDir()
	q, err := queue.Open(filepath.Join(dir, "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = q.Close() })
	path := filepath.Join(dir, "IMG_1.JPG")
	if err := os.WriteFile(path, []byte("photo"), 0o600); err != nil {
		t.Fatal(err)
	}
	return &identityPhone{t: t, q: q, path: path}
}

// connect opens an engine for s with key and handshakes, as pairing does.
func (p *identityPhone) connect(s *identityServer, key string) *Engine {
	p.t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(s.handler))
	p.t.Cleanup(srv.Close)
	e := New(p.q, client.New(client.Config{BaseURL: srv.URL, APIKey: key, AgentID: "a"}))
	if _, err := e.c.Handshake(context.Background(), ""); err != nil {
		p.t.Fatal(err)
	}
	return e
}

func (p *identityPhone) enqueue(e *Engine, localID string) *queue.UploadItem {
	p.t.Helper()
	item, err := e.EnqueueLocalCapture(p.path, "IMG_1.JPG", 1, localID, "", "")
	if err != nil {
		p.t.Fatal(err)
	}
	return item
}

func (p *identityPhone) backUp(e *Engine, localID string) {
	p.t.Helper()
	p.enqueue(e, localID)
	if n, err := e.SyncUploads(context.Background(), 5); err != nil || n != 1 {
		p.t.Fatalf("sync = %d, %v", n, err)
	}
}

// wantRefresh checks which nodes the server-state refresh would ask about.
func (p *identityPhone) wantRefresh(want ...string) {
	p.t.Helper()
	got, err := p.q.ListNodesForServerRefresh(10)
	if err != nil || !slices.Equal(got, want) {
		p.t.Fatalf("nodes to refresh = %v, %v; want %v", got, err, want)
	}
}

// wantStatus checks both status reads; "" means not uploaded.
func wantStatus(t *testing.T, e *Engine, localID, want string) {
	t.Helper()
	all, err := e.GetAllMediaStatuses()
	if err != nil {
		t.Fatal(err)
	}
	one, err := e.GetMediaStatus(localID)
	if err != nil {
		t.Fatal(err)
	}
	wantOne := want
	if want == "" {
		wantOne = "NOT_ENQUEUED"
	}
	if all[localID] != want || one != wantOne {
		t.Fatalf("status of %s = %q / %q, want %q", localID, all[localID], one, want)
	}
}

func TestOtherServer_LibraryIsOfferedAgain(t *testing.T) {
	p := newIdentityPhone(t)
	a := &identityServer{id: "A", node: "node-a"}
	ea := p.connect(a, "key-a")
	p.backUp(ea, "media/1")
	wantStatus(t, ea, "media/1", "COMPLETED")

	b := &identityServer{id: "B", node: "node-b"}
	eb := p.connect(b, "key-b")
	wantStatus(t, eb, "media/1", "")
	// The Gallery also looks a status up by file path (Android DATA uploads).
	if all, err := eb.GetAllMediaStatuses(); err != nil || all[p.path] != "NOT_ENQUEUED" {
		t.Fatalf("status by path = %q, %v; want NOT_ENQUEUED", all[p.path], err)
	}
	if nodes, err := p.q.ListNodesForServerRefresh(10); err != nil || len(nodes) != 0 {
		t.Fatalf("nodes to refresh = %v, %v; want none of another server", nodes, err)
	}
	if assets, _ := p.q.GetServerAssets(); len(assets) != 0 {
		t.Fatalf("server assets of another server: %+v", assets)
	}
	if item := p.enqueue(eb, "media/1"); item.Status != queue.UploadPending || item.NodeUUID != "" {
		t.Fatalf("item = %s %q, want PENDING without a node", item.Status, item.NodeUUID)
	}
	wantStatus(t, eb, "media/1", "PENDING")
	if n, err := eb.SyncUploads(context.Background(), 5); err != nil || n != 1 || b.uploads.Load() != 1 {
		t.Fatalf("sync = %d, %v; uploads %d", n, err, b.uploads.Load())
	}
	wantStatus(t, eb, "media/1", "COMPLETED")
}

func TestSameServerID_NothingIsOfferedAgain(t *testing.T) {
	p := newIdentityPhone(t)
	ea := p.connect(&identityServer{id: "A", node: "node-a"}, "key-a")
	p.backUp(ea, "media/1")

	// New URL and a new key, same server.
	moved := &identityServer{id: "A", node: "node-a"}
	em := p.connect(moved, "key-2")
	// A node reported missing changes nothing.
	if err := p.q.SetServerStateByNode("node-a", queue.ServerStateMissing); err != nil {
		t.Fatal(err)
	}
	wantStatus(t, em, "media/1", "COMPLETED")
	p.wantRefresh("node-a")
	if item := p.enqueue(em, "media/1"); item.Status != queue.UploadCompleted {
		t.Fatalf("item = %s, want COMPLETED", item.Status)
	}
}

func TestNoServerID_Unchanged(t *testing.T) {
	p := newIdentityPhone(t)
	ea := p.connect(&identityServer{node: "node-a"}, "key-a")
	p.backUp(ea, "media/1")

	for _, next := range []*identityServer{{node: "node-b"}, {id: "A", node: "node-a"}} {
		// The same pairing: an older server, then that server upgraded.
		e := p.connect(next, "key-a")
		wantStatus(t, e, "media/1", "COMPLETED")
		// Covers a row without a stored server id, then an adopted one.
		p.wantRefresh("node-a")
		if item := p.enqueue(e, "media/1"); item.Status != queue.UploadCompleted {
			t.Fatalf("item = %s, want COMPLETED", item.Status)
		}
	}
	// The upgrade's id was adopted by the row, so another server differs.
	wantStatus(t, p.connect(&identityServer{id: "B", node: "node-b"}, "key-b"), "media/1", "")

	// An older server after that keeps today's behaviour.
	wantStatus(t, p.connect(&identityServer{node: "node-c"}, "key-c"), "media/1", "COMPLETED")
}

func TestRePairBeforeAnyServerID_RowsAreNotAdopted(t *testing.T) {
	p := newIdentityPhone(t)
	p.backUp(p.connect(&identityServer{node: "node-a"}, "key-a"), "media/1")

	eb := p.connect(&identityServer{id: "B", node: "node-b"}, "key-b")
	wantStatus(t, eb, "media/1", "")
}

func TestOtherServer_EventsDoNotNameItsNodes(t *testing.T) {
	p := newIdentityPhone(t)
	p.backUp(p.connect(&identityServer{id: "A", node: "node-a"}, "key-a"), "media/1")
	eb := p.connect(&identityServer{id: "B", node: "node-b"}, "key-b")

	got, err := eb.resolveLocalMedia("media/1")
	if err != nil || !got.known || got.nodeUUID != "" || got.uploadPending {
		t.Fatalf("resolved = %+v, %v; want no node", got, err)
	}
	p.enqueue(eb, "media/1")
	if got, _ := eb.resolveLocalMedia("media/1"); got.nodeUUID != "" || !got.uploadPending {
		t.Fatalf("resolved = %+v, want an upload to wait for", got)
	}
}

func TestRePair_NothingIsSentUntilAHandshakeSucceeds(t *testing.T) {
	p := newIdentityPhone(t)
	p.backUp(p.connect(&identityServer{id: "A", node: "node-a"}, "key-a"), "media/1")

	b := &identityServer{id: "B", node: "node-b"}
	b.down.Store(true)
	srv := httptest.NewServer(http.HandlerFunc(b.handler))
	t.Cleanup(srv.Close)
	eb := New(p.q, client.New(client.Config{BaseURL: srv.URL, APIKey: "key-b", AgentID: "a"}))
	if err := os.WriteFile(p.path, []byte("another photo"), 0o600); err != nil {
		t.Fatal(err)
	}
	p.enqueue(eb, "media/2")

	if _, err := eb.SyncUploads(context.Background(), 5); err == nil || b.uploads.Load() != 0 {
		t.Fatalf("sync err = %v, uploads %d; want an error and no upload", err, b.uploads.Load())
	}
	b.down.Store(false)
	if n, err := eb.SyncUploads(context.Background(), 5); err != nil || n != 1 {
		t.Fatalf("sync = %d, %v", n, err)
	}
	wantStatus(t, eb, "media/2", "COMPLETED")
	wantStatus(t, eb, "media/1", "")
}

func TestRotatedKeyIsNotARePair(t *testing.T) {
	p := newIdentityPhone(t)
	p.backUp(p.connect(&identityServer{node: "node-a"}, "key-a"), "media/1")
	if err := p.q.AcceptPairingKey("rotated"); err != nil {
		t.Fatal(err)
	}
	// A handshake still signed with the old key, then one with the new key,
	// then the upgraded server.
	for _, c := range []struct{ id, key string }{{"", "key-a"}, {"", "rotated"}, {"A", "rotated"}} {
		wantStatus(t, p.connect(&identityServer{id: c.id}, c.key), "media/1", "COMPLETED")
	}
	// The row was adopted by A, not marked as of an unknown server.
	wantStatus(t, p.connect(&identityServer{id: "A"}, "key-z"), "media/1", "COMPLETED")
}
