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
