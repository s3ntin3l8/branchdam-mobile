package queue

import (
	"path/filepath"
	"testing"
)

// A different node UUID means the stored server state described another
// node: both writes that link a node clear it.
func TestServerState_ClearedWhenNodeChanges(t *testing.T) {
	q, err := Open(filepath.Join(t.TempDir(), "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer q.Close()
	state := func() string { m, _ := q.GetServerStates(); return m["l1"] }

	_ = q.RecordLocalMedia("l1", "n1", "h1", "ACTIVE")
	_ = q.SetServerStateByNode("n1", ServerStateTrashed)
	// Same node: kept.
	_ = q.UpdateLocalMediaNodeUUID("h1", "n1")
	if state() != ServerStateTrashed {
		t.Fatalf("state = %q after same-node update, want trashed", state())
	}
	_ = q.RecordLocalMediaWithBaseline("l1", "n1", "h1", "ACTIVE", 0, 0)
	if state() != ServerStateTrashed {
		t.Fatalf("state = %q after same-node record, want trashed", state())
	}
	// New node via UpdateLocalMediaNodeUUID: cleared.
	_ = q.UpdateLocalMediaNodeUUID("h1", "n2")
	if state() != "" {
		t.Fatalf("state = %q after node change, want cleared", state())
	}
	// New node via RecordLocalMediaWithBaseline: cleared.
	_ = q.SetServerStateByNode("n2", ServerStateTrashed)
	_ = q.RecordLocalMediaWithBaseline("l1", "n3", "h1", "ACTIVE", 0, 0)
	if state() != "" {
		t.Fatalf("state = %q after record with new node, want cleared", state())
	}
}

// An edit recorded only under a versioned "<id>/edit/<hash>" row has no
// legacy row; a reupload requested for "<id>/edit" must still be consumed
// when the re-staged edit is enqueued under the legacy id.
func TestReupload_LegacyEditRequestCoversVersionedRow(t *testing.T) {
	q, err := Open(filepath.Join(t.TempDir(), "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer q.Close()

	_ = q.RecordLocalMedia("a/edit/h1", "ne", "h1", "ACTIVE")
	_ = q.RecordLocalMedia("a/editor", "nx", "h2", "ACTIVE")
	_ = q.SetServerStateByNode("ne", ServerStateTrashed)

	if err := q.RequestReupload("a/edit"); err != nil {
		t.Fatal(err)
	}
	if m, _ := q.GetServerStates(); m["a/edit/h1"] != "" {
		t.Fatalf("versioned state = %q, want cleared", m["a/edit/h1"])
	}
	// A different asset's id sharing a text prefix is not touched.
	if ok, _ := q.ConsumeReupload("a/editor"); ok {
		t.Fatal("unrelated row was flagged")
	}
	if ok, _ := q.ConsumeReupload("a/edit"); !ok {
		t.Fatal("legacy edit enqueue did not consume the versioned request")
	}
	if ok, _ := q.ConsumeReupload("a/edit"); ok {
		t.Fatal("request consumed twice")
	}
}

// deleted_scope says a sent delete hid the item's node. It survives a re-record
// on the same node, but not a new node or a restore the server is not told of.
func TestDeletedScope_Cleared(t *testing.T) {
	q := newTestQueue(t)
	scope := func() (s string) {
		if err := q.DB().QueryRow(`SELECT deleted_scope FROM local_media_state WHERE local_id = 'l1'`).Scan(&s); err != nil {
			t.Fatal(err)
		}
		return s
	}
	hide := func() {
		if _, err := q.DB().Exec(`UPDATE local_media_state SET deleted_scope = 'everywhere' WHERE local_id = 'l1'`); err != nil {
			t.Fatal(err)
		}
	}

	if err := q.RecordLocalMedia("l1", "n1", "h1", "ACTIVE"); err != nil {
		t.Fatal(err)
	}
	hide()
	if err := q.RecordLocalMedia("l1", "n1", "h1", "ACTIVE"); err != nil {
		t.Fatal(err)
	}
	if scope() != "everywhere" {
		t.Fatalf("scope = %q after same-node record, want everywhere", scope())
	}
	if err := q.RecordLocalMedia("l1", "n2", "h1", "ACTIVE"); err != nil {
		t.Fatal(err)
	}
	if scope() != "" {
		t.Fatalf("scope = %q after record with new node, want cleared", scope())
	}
	hide()
	if err := q.MarkMediaRestored("EVENT_NODE_DELETED", []string{"l1"}); err != nil {
		t.Fatal(err)
	}
	if scope() != "" {
		t.Fatalf("scope = %q after MarkMediaRestored, want cleared", scope())
	}
}
