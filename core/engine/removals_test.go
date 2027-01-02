package engine

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"sync"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// removalServer is a fake server: a mutable list of pending removals served
// two to a page, a handshake carrying pendingRemovalsCount, and every ack
// recorded.
type removalServer struct {
	mu      sync.Mutex
	pending []client.Removal
	acks    []client.RemovalResult
	lists   int
}

func (s *removalServer) handler(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	defer s.mu.Unlock()
	switch r.URL.Path {
	case "/api/v1/agent/handshake":
		n := int64(len(s.pending))
		_ = json.NewEncoder(w).Encode(client.HandshakeResponse{OK: true, PendingRemovalsCount: &n})
	case "/api/v1/agent/removals":
		s.lists++
		start := 0
		if c := r.URL.Query().Get("cursor"); c != "" {
			start, _ = strconv.Atoi(c)
		}
		end := min(start+2, len(s.pending))
		page := client.RemovalList{Items: append([]client.Removal{}, s.pending[start:end]...)}
		if end < len(s.pending) {
			page.NextCursor = strconv.Itoa(end)
		}
		_ = json.NewEncoder(w).Encode(page)
	case "/api/v1/agent/removals/ack":
		var body client.RemovalAck
		_ = json.NewDecoder(r.Body).Decode(&body)
		s.acks = append(s.acks, body.Results...)
		_, _ = w.Write([]byte(`{"recorded":1,"ignored":[]}`))
	default:
		http.NotFound(w, r)
	}
}

func (s *removalServer) setPending(p []client.Removal) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.pending = p
}

func (s *removalServer) ackMap() map[int64]string {
	s.mu.Lock()
	defer s.mu.Unlock()
	m := map[int64]string{}
	for _, a := range s.acks {
		m[a.ID] = a.Result
	}
	return m
}

func newRemovalEngine(t *testing.T, s *removalServer) (*Engine, *queue.Queue, *client.Client) {
	t.Helper()
	q, err := queue.Open(filepath.Join(t.TempDir(), "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = q.Close() })
	srv := httptest.NewServer(http.HandlerFunc(s.handler))
	t.Cleanup(srv.Close)
	c := client.New(client.Config{BaseURL: srv.URL, AgentID: "a"})
	return New(q, c), q, c
}

func syncRemovals(t *testing.T, eng *Engine, c *client.Client) {
	t.Helper()
	if _, err := c.Handshake(context.Background(), ""); err != nil {
		t.Fatalf("handshake: %v", err)
	}
	if err := eng.SyncRemovals(context.Background()); err != nil {
		t.Fatalf("SyncRemovals: %v", err)
	}
}

func TestSyncRemovals_MapsToLocalItemsAndAcksUnknownNotFound(t *testing.T) {
	s := &removalServer{}
	eng, q, c := newRemovalEngine(t, s)
	_ = q.RecordLocalMedia("content://media/1", "n1", "h1", "ACTIVE")
	_ = q.RecordLocalMedia("content://media/2", "n2", "h2", "ACTIVE")
	_ = q.RecordLocalMedia("content://media/3", "n3", "h3", "ACTIVE")
	_ = q.SetMediaOffloaded("content://media/3", true)
	s.setPending([]client.Removal{
		{ID: 1, NodeUUID: "n1", FileName: "a.jpg", TrashedAt: 100},
		{ID: 2, NodeUUID: "unknown", FileName: "b.jpg", TrashedAt: 101},
		{ID: 3, NodeUUID: "n2", FileName: "c.jpg", TrashedAt: 102},
		{ID: 4, NodeUUID: "n3", FileName: "d.jpg", TrashedAt: 103}, // reclaimed: no local copy
	})

	syncRemovals(t, eng, c)

	if s.lists != 2 {
		t.Errorf("list requests = %d, want 2 pages", s.lists)
	}
	pending, err := eng.GetPendingRemovals()
	if err != nil {
		t.Fatal(err)
	}
	if len(pending) != 2 || pending[0].ID != 1 || pending[0].LocalID != "content://media/1" ||
		pending[0].FileName != "a.jpg" || pending[1].ID != 3 || pending[1].LocalID != "content://media/2" {
		t.Fatalf("pending = %+v, want removals 1 and 3 mapped to their local items", pending)
	}
	acks := s.ackMap()
	if len(acks) != 2 || acks[2] != "not_found" || acks[4] != "not_found" {
		t.Errorf("acks = %v, want removals 2 and 4 acked not_found, nothing else", acks)
	}
	if got, _ := q.GetServerStates(); got["content://media/1"] != "trashed" {
		t.Errorf("server states = %v, want the removal's item shown as trashed", got)
	}
	// Syncing again does not ack or add anything.
	syncRemovals(t, eng, c)
	if again, _ := eng.GetPendingRemovals(); len(again) != 2 || len(s.ackMap()) != 2 {
		t.Errorf("second sync changed state: pending %v acks %v", again, s.ackMap())
	}
}

func TestSyncRemovals_CancelledRemovalIsDropped(t *testing.T) {
	s := &removalServer{}
	eng, q, c := newRemovalEngine(t, s)
	_ = q.RecordLocalMedia("l1", "n1", "h1", "ACTIVE")
	_ = q.RecordLocalMedia("l2", "n2", "h2", "ACTIVE")
	s.setPending([]client.Removal{{ID: 1, NodeUUID: "n1"}, {ID: 2, NodeUUID: "n2"}})
	syncRemovals(t, eng, c)

	// The server restored removal 1 before any ack; 2 is still pending.
	s.setPending([]client.Removal{{ID: 2, NodeUUID: "n2"}})
	syncRemovals(t, eng, c)
	pending, _ := eng.GetPendingRemovals()
	if len(pending) != 1 || pending[0].ID != 2 {
		t.Fatalf("pending = %+v, want only removal 2", pending)
	}
	if got, _ := q.GetServerStates(); got["l1"] == "trashed" || got["l2"] != "trashed" {
		t.Errorf("server states = %v, want the restored item l1 no longer trashed and l2 still trashed", got)
	}

	// All restored: the count is 0, and the stored removal is still dropped.
	s.setPending(nil)
	syncRemovals(t, eng, c)
	if pending, _ = eng.GetPendingRemovals(); len(pending) != 0 {
		t.Fatalf("pending = %+v, want none", pending)
	}
	if acks := s.ackMap(); len(acks) != 0 {
		t.Errorf("acks = %v, want none: a cancelled removal is not acked", acks)
	}
}

func TestSyncRemovals_NoRequestWithoutPendingCount(t *testing.T) {
	s := &removalServer{}
	eng, _, c := newRemovalEngine(t, s)
	// No handshake yet: the count is unknown.
	if err := eng.SyncRemovals(context.Background()); err != nil {
		t.Fatal(err)
	}
	// Known zero, nothing stored.
	syncRemovals(t, eng, c)
	if s.lists != 0 {
		t.Errorf("list requests = %d, want 0", s.lists)
	}
}

func TestRecordRemovalResults_AcksRemovedAndDeclined(t *testing.T) {
	s := &removalServer{}
	eng, q, c := newRemovalEngine(t, s)
	_ = q.RecordLocalMedia("l1", "n1", "h1", "ACTIVE")
	_ = q.RecordLocalMedia("l2", "n2", "h2", "ACTIVE")
	s.setPending([]client.Removal{{ID: 1, NodeUUID: "n1"}, {ID: 2, NodeUUID: "n2"}})
	syncRemovals(t, eng, c)

	err := eng.RecordRemovalResults(context.Background(), map[int64]string{1: "removed", 2: "declined"})
	if err != nil {
		t.Fatal(err)
	}
	acks := s.ackMap()
	if len(acks) != 2 || acks[1] != "removed" || acks[2] != "declined" {
		t.Fatalf("acks = %v, want 1 removed and 2 declined", acks)
	}
	if pending, _ := eng.GetPendingRemovals(); len(pending) != 0 {
		t.Errorf("pending = %+v, want none after the decisions", pending)
	}
	if err := eng.RecordRemovalResults(context.Background(), map[int64]string{1: "bogus"}); !errors.Is(err, ErrInvalidRemovalResult) {
		t.Errorf("unknown result err = %v, want ErrInvalidRemovalResult", err)
	}
}

func TestSyncRemovals_AckRetriedAfterFailure(t *testing.T) {
	s := &removalServer{}
	eng, q, c := newRemovalEngine(t, s)
	_ = q.RecordLocalMedia("l1", "n1", "h1", "ACTIVE")
	s.setPending([]client.Removal{{ID: 1, NodeUUID: "n1"}})
	syncRemovals(t, eng, c)

	// The answer is stored while the server is unreachable for the ack.
	if _, err := q.RecordRemovalResults(map[int64]string{1: "removed"}); err != nil {
		t.Fatal(err)
	}
	if got := s.ackMap(); len(got) != 0 {
		t.Fatalf("acks = %v before the ack was sent", got)
	}
	if err := eng.SyncRemovals(context.Background()); err != nil {
		t.Fatal(err)
	}
	if got := s.ackMap(); got[1] != "removed" {
		t.Fatalf("acks = %v, want removal 1 acked removed by the next sync", got)
	}
}

// A delete made because the server asked is never reported back.
func TestSyncEvents_NoDeleteEventForServerRemoval(t *testing.T) {
	eng, q, srv := newEventTestEngine(t)
	const uri = "content://media/external/images/media/77"
	recordMedia(t, q, uri, parentNodeUUID)
	if _, err := q.SyncServerRemovals([]queue.RemovalIn{{ID: 9, NodeUUID: parentNodeUUID, FileName: "x.jpg"}}); err != nil {
		t.Fatal(err)
	}
	if _, err := q.RecordRemovalResults(map[int64]string{1: "removed"}); err != nil {
		t.Fatal(err)
	}
	if err := q.MarkRemovalsAcked([]int64{9}); err != nil {
		t.Fatal(err)
	}
	id := enqueueDelete(t, q, uri)

	syncEvents(t, eng, 10)

	if reqs := srv.sent(); len(reqs) != 0 {
		t.Fatalf("server saw %d event(s) %+v, want none", len(reqs), reqs)
	}
	if got := eventRow(t, q, id).Status; got == queue.EventSent {
		t.Errorf("status = %s, want the delete skipped, not sent", got)
	}

	// Restored from the phone's bin and uploaded again (same local ID): the
	// removal is forgotten and a later delete is reported.
	recordMedia(t, q, uri, childNodeUUID)
	if removed, err := q.IsRemovedByServer(uri); err != nil || removed {
		t.Fatalf("IsRemovedByServer = %v, %v after the new upload, want false", removed, err)
	}
	enqueueDelete(t, q, uri)
	syncEvents(t, eng, 10)
	if reqs := srv.sent(); len(reqs) != 1 {
		t.Fatalf("server saw %d event(s), want the later delete", len(reqs))
	}
}

// An item restored on the phone keeps its upload record and is not enqueued
// again, so the restore itself forgets the removal.
func TestSyncEvents_DeleteReportedAfterRestoreOfServerRemoval(t *testing.T) {
	for _, acked := range []bool{true, false} {
		eng, q, srv := newEventTestEngine(t)
		const uri = "content://media/external/images/media/78"
		recordMedia(t, q, uri, parentNodeUUID)
		if _, err := q.SyncServerRemovals([]queue.RemovalIn{{ID: 9, NodeUUID: parentNodeUUID}}); err != nil {
			t.Fatal(err)
		}
		if _, err := q.RecordRemovalResults(map[int64]string{1: "removed"}); err != nil {
			t.Fatal(err)
		}
		if acked {
			if err := q.MarkRemovalsAcked([]int64{9}); err != nil {
				t.Fatal(err)
			}
		}
		enqueueDelete(t, q, uri)
		syncEvents(t, eng, 10)

		restore(t, eng, uri)

		if removed, err := q.IsRemovedByServer(uri); err != nil || removed {
			t.Fatalf("acked=%v: IsRemovedByServer = %v, %v after the restore, want false", acked, removed, err)
		}
		unacked, err := q.ListUnackedRemovals(10)
		if err != nil {
			t.Fatal(err)
		}
		if acked && len(unacked) != 0 {
			t.Errorf("unacked = %+v, want none", unacked)
		}
		if !acked && (len(unacked) != 1 || unacked[0] != (queue.RemovalAnswer{RemovalID: 9, Result: "removed"})) {
			t.Errorf("acked=%v: unacked = %+v, want removal 9 still to be acked removed", acked, unacked)
		}
		id := enqueueDelete(t, q, uri)
		syncEvents(t, eng, 10)
		if got := eventRow(t, q, id).Status; got != queue.EventSent || len(srv.sent()) != 1 {
			t.Errorf("acked=%v: status = %s, sent = %d, want the delete sent", acked, got, len(srv.sent()))
		}
	}
}

// The delete echo stays suppressed when the item is uploaded again before the
// queued delete was dispatched, also when the server revived the same node,
// and a removal not acked yet is still acked.
func TestSyncEvents_ServerRemovalEchoStaysSuppressedAfterReupload(t *testing.T) {
	for _, acked := range []bool{true, false} {
		eng, q, srv := newEventTestEngine(t)
		const uri = "content://media/external/images/media/79"
		recordMedia(t, q, uri, parentNodeUUID)
		_, _ = q.SyncServerRemovals([]queue.RemovalIn{{ID: 9, NodeUUID: parentNodeUUID}})
		_, _ = q.RecordRemovalResults(map[int64]string{1: "removed"})
		if acked {
			if err := q.MarkRemovalsAcked([]int64{9}); err != nil {
				t.Fatal(err)
			}
		}
		echo := enqueueDelete(t, q, uri)
		legacy := enqueueDelete(t, q, "ph://"+uri)
		byNode := enqueueDelete(t, q, parentNodeUUID)

		recordMedia(t, q, uri, parentNodeUUID)

		for _, id := range []int64{echo, legacy, byNode} {
			if got := eventRow(t, q, id).Status; got != queue.EventSkipped {
				t.Errorf("acked=%v: status = %s, want SKIPPED", acked, got)
			}
		}
		syncEvents(t, eng, 10)
		if reqs := srv.sent(); len(reqs) != 0 {
			t.Fatalf("acked=%v: server saw %d event(s), want none", acked, len(reqs))
		}
		if !acked {
			left, err := q.ListUnackedRemovals(10)
			if err != nil || len(left) != 1 || left[0].Result != queue.RemovalRemoved {
				t.Fatalf("unacked = %+v, %v, want removal 9 still to be acked", left, err)
			}
			if err := q.MarkRemovalsAcked([]int64{9}); err != nil {
				t.Fatal(err)
			}
		}
		var rows int
		if err := q.DB().QueryRow(`SELECT COUNT(*) FROM server_removal`).Scan(&rows); err != nil || rows != 0 {
			t.Errorf("acked=%v: %d removal row(s) left, %v, want none", acked, rows, err)
		}
	}
}

// A kept ("declined") item still reports a later user delete.
func TestSyncEvents_DeclinedRemovalStillReportsLaterDelete(t *testing.T) {
	eng, q, srv := newEventTestEngine(t)
	const uri = "content://media/external/images/media/78"
	recordMedia(t, q, uri, parentNodeUUID)
	_, _ = q.SyncServerRemovals([]queue.RemovalIn{{ID: 9, NodeUUID: parentNodeUUID}})
	_, _ = q.RecordRemovalResults(map[int64]string{1: "declined"})
	_ = q.MarkRemovalsAcked([]int64{9})
	enqueueDelete(t, q, uri)

	syncEvents(t, eng, 10)
	if reqs := srv.sent(); len(reqs) != 1 {
		t.Fatalf("server saw %d event(s), want 1", len(reqs))
	}
}
