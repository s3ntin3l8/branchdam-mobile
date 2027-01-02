package engine

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// newReviewTestEngine is newEventTestEngine against a server whose handshake
// accepts the "review" scope.
func newReviewTestEngine(t *testing.T) (*Engine, *queue.Queue, *eventServer) {
	t.Helper()
	q, err := queue.Open(filepath.Join(t.TempDir(), "events.db"))
	if err != nil {
		t.Fatalf("queue.Open: %v", err)
	}
	t.Cleanup(func() { _ = q.Close() })
	srv := &eventServer{}
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/v1/agent/handshake" {
			_, _ = w.Write([]byte(`{"ok":true,"deleteAction":"hide_and_review"}`))
			return
		}
		srv.handler(w, r)
	}))
	t.Cleanup(ts.Close)
	return New(q, client.New(client.Config{BaseURL: ts.URL, APIKey: "test-key", AgentID: "pixel-test"})), q, srv
}

func enqueueRestore(t *testing.T, eng *Engine, localID string) string {
	t.Helper()
	id, err := eng.EnqueueRestore(localID)
	if err != nil {
		t.Fatalf("EnqueueRestore(%q): %v", localID, err)
	}
	return id
}

func enqueueScopedDelete(t *testing.T, q *queue.Queue, localID, scope string) int64 {
	t.Helper()
	payload, err := EncodeDeleteIntent(DeleteIntent{LocalID: localID, Scope: scope})
	if err != nil {
		t.Fatalf("EncodeDeleteIntent: %v", err)
	}
	return enqueueRaw(t, q, EventNodeDeleted, payload)
}

func sentTypes(srv *eventServer) []string {
	var out []string
	for _, r := range srv.sent() {
		out = append(out, r.EventType)
	}
	return out
}

func wantSent(t *testing.T, srv *eventServer, types ...string) {
	t.Helper()
	got := sentTypes(srv)
	if len(got) != len(types) {
		t.Fatalf("sent %v, want %v", got, types)
	}
	for i := range got {
		if got[i] != types[i] {
			t.Fatalf("sent %v, want %v", got, types)
		}
	}
}

func TestEnqueueRestore_ByDeleteScope(t *testing.T) {
	for scope, want := range map[string]bool{
		DeleteScopeEverywhere: true,
		DeleteScopeReview:     true,
		DeleteScopeHere:       false,
		"":                    false,
	} {
		t.Run("scope="+scope, func(t *testing.T) {
			eng, q, srv := newReviewTestEngine(t)
			recordMedia(t, q, "L1", parentNodeUUID)
			enqueueScopedDelete(t, q, "L1", scope)
			syncEvents(t, eng, 10)

			if got := enqueueRestore(t, eng, "L1") != ""; got != want {
				t.Fatalf("queued = %v, want %v", got, want)
			}
			syncEvents(t, eng, 10)
			if !want {
				wantSent(t, srv, EventNodeDeleted)
				return
			}
			wantSent(t, srv, EventNodeDeleted, EventNodeRestored)
			var p map[string]string
			if err := json.Unmarshal([]byte(srv.sent()[1].Payload), &p); err != nil {
				t.Fatal(err)
			}
			if len(p) != 1 || p["nodeUuid"] != parentNodeUUID {
				t.Errorf("payload = %v, want only nodeUuid", p)
			}
			if enqueueRestore(t, eng, "L1") != "" {
				t.Error("a second restore queued another event")
			}
		})
	}
}

func TestEnqueueRestore_UnsentDeleteSendsNeither(t *testing.T) {
	eng, q, srv := newEventTestEngine(t)
	recordMedia(t, q, "L1", parentNodeUUID)
	id := enqueueScopedDelete(t, q, "L1", DeleteScopeEverywhere)

	if enqueueRestore(t, eng, "L1") != "" {
		t.Fatal("restore queued for an unsent delete")
	}
	if _, err := q.GetEvent(id); err == nil {
		t.Error("the delete is still queued")
	}
	syncEvents(t, eng, 10)
	wantSent(t, srv)
}

// An offloaded item's delete is never sent, so neither is its restore.
func TestEnqueueRestore_OffloadSendsNothing(t *testing.T) {
	eng, q, srv := newEventTestEngine(t)
	recordMedia(t, q, "L1", parentNodeUUID)
	if err := q.SetMediaOffloaded("L1", true); err != nil {
		t.Fatal(err)
	}
	enqueueScopedDelete(t, q, "L1", DeleteScopeEverywhere)
	syncEvents(t, eng, 10)
	if enqueueRestore(t, eng, "L1") != "" {
		t.Fatal("restore queued")
	}
	wantSent(t, srv)
}

// A second delete that keeps the node does not forget that the first hid it.
func TestEnqueueRestore_LaterHereDeleteKeepsTheHiddenScope(t *testing.T) {
	eng, q, _ := newEventTestEngine(t)
	recordMedia(t, q, "L1", parentNodeUUID)
	enqueueScopedDelete(t, q, "L1", DeleteScopeEverywhere)
	enqueueScopedDelete(t, q, "L1", DeleteScopeHere)
	syncEvents(t, eng, 10)
	if enqueueRestore(t, eng, "L1") == "" {
		t.Fatal("no restore queued")
	}
}

// Of two copies on one node, the last one's delete hid it; getting the other
// one back restores it.
func TestEnqueueRestore_SharedNode(t *testing.T) {
	eng, q, srv := newEventTestEngine(t)
	recordMedia(t, q, "L1", parentNodeUUID)
	recordMedia(t, q, "L2", parentNodeUUID)
	enqueueScopedDelete(t, q, "L1", DeleteScopeEverywhere)
	enqueueScopedDelete(t, q, "L2", DeleteScopeEverywhere)
	syncEvents(t, eng, 10)

	if enqueueRestore(t, eng, "L1") == "" {
		t.Fatal("no restore queued")
	}
	syncEvents(t, eng, 10)
	wantSent(t, srv, EventNodeDeleted, EventNodeRestored)
}

func TestEnqueueRestore_BinnedAgainSendsANewDeleteAfterTheRestore(t *testing.T) {
	eng, q, srv := newEventTestEngine(t)
	recordMedia(t, q, "L1", parentNodeUUID)
	enqueueScopedDelete(t, q, "L1", DeleteScopeEverywhere)
	syncEvents(t, eng, 10)
	restoreUUID := enqueueRestore(t, eng, "L1")
	again := enqueueScopedDelete(t, q, "L1", DeleteScopeEverywhere)
	// The restore has been tried before, so the newer delete is claimed
	// first; it must still wait.
	if _, err := q.DB().Exec(`UPDATE event_queue SET last_attempt_unix = 1 WHERE event_uuid = ?`, restoreUUID); err != nil {
		t.Fatal(err)
	}
	syncEvents(t, eng, 1)
	wantSent(t, srv, EventNodeDeleted)
	if got := eventRow(t, q, again).Status; got != queue.EventPending {
		t.Fatalf("delete status = %s, want PENDING", got)
	}

	syncEvents(t, eng, 10)
	if _, err := q.DB().Exec(`UPDATE event_queue SET last_attempt_unix = 0 WHERE id = ?`, again); err != nil {
		t.Fatal(err)
	}
	syncEvents(t, eng, 10)
	wantSent(t, srv, EventNodeDeleted, EventNodeRestored, EventNodeDeleted)
	if enqueueRestore(t, eng, "L1") == "" {
		t.Error("the new delete's restore was not queued")
	}
}

// Nothing was deleted on the server: an unanswered "ask", or an unknown item.
func TestEnqueueRestore_NeverDeleted(t *testing.T) {
	eng, q, _ := newEventTestEngine(t)
	recordMedia(t, q, "L1", parentNodeUUID)
	if enqueueRestore(t, eng, "L1") != "" || enqueueRestore(t, eng, "nope") != "" {
		t.Fatal("restore queued")
	}
}

// When SubmitEvent fails for a delete event, local_deleted and deleted_scope
// must remain unstamped so restoring the photo drops the unsent delete without
// queueing a spurious EVENT_NODE_RESTORED.
func TestEnqueueRestore_FailedDeleteSubmitDoesNotQueueRestore(t *testing.T) {
	for _, tc := range []struct {
		name   string
		status int
	}{
		{name: "500", status: http.StatusInternalServerError},
		{name: "400", status: http.StatusBadRequest},
		{name: "401", status: http.StatusUnauthorized},
	} {
		t.Run(tc.name, func(t *testing.T) {
			eng, q, srv := newEventTestEngine(t)
			srv.status = tc.status
			srv.body = `{"error":"boom"}`
			recordMedia(t, q, "L1", parentNodeUUID)
			delID := enqueueScopedDelete(t, q, "L1", DeleteScopeEverywhere)

			_, _ = eng.SyncEvents(t.Context(), 10)

			var localDeleted int
			var deletedScope string
			if err := q.DB().QueryRow(`SELECT local_deleted, deleted_scope FROM local_media_state WHERE local_id = 'L1'`).Scan(&localDeleted, &deletedScope); err != nil {
				t.Fatalf("query local_media_state: %v", err)
			}
			if localDeleted != 0 || deletedScope != "" {
				t.Fatalf("after failed SubmitEvent: local_deleted=%d deleted_scope=%q, want 0 and empty", localDeleted, deletedScope)
			}

			if got := enqueueRestore(t, eng, "L1"); got != "" {
				t.Fatalf("EnqueueRestore = %q, want empty (no spurious EVENT_NODE_RESTORED)", got)
			}
			if _, err := q.GetEvent(delID); err == nil {
				t.Errorf("unsent delete event %d was not dropped by EnqueueRestore", delID)
			}
		})
	}
}

// actionSkip deletes (e.g. a shared node with another live copy) still mark
// local_deleted = 1 with empty deleted_scope so deleting the last copy sends.
func TestPlanNodeDeleted_ActionSkipMarksLocalDeletedWithEmptyScope(t *testing.T) {
	eng, q, _ := newEventTestEngine(t)
	recordMedia(t, q, "L1", parentNodeUUID)
	recordMedia(t, q, "L2", parentNodeUUID)
	enqueueScopedDelete(t, q, "L1", DeleteScopeEverywhere)

	syncEvents(t, eng, 10)

	var localDeleted int
	var deletedScope string
	if err := q.DB().QueryRow(`SELECT local_deleted, deleted_scope FROM local_media_state WHERE local_id = 'L1'`).Scan(&localDeleted, &deletedScope); err != nil {
		t.Fatalf("query local_media_state: %v", err)
	}
	if localDeleted != 1 || deletedScope != "" {
		t.Fatalf("after skipped delete: local_deleted=%d deleted_scope=%q, want 1 and empty", localDeleted, deletedScope)
	}
}
