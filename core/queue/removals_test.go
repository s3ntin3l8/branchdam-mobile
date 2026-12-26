package queue

import (
	"database/sql"
	"path/filepath"
	"testing"
)

func openRemovalQueue(t *testing.T, path string) *Queue {
	t.Helper()
	q, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = q.Close() })
	return q
}

// twoItemsOnOneNode stores removal 7 for a node two phone items share.
func twoItemsOnOneNode(t *testing.T) (*Queue, []ServerRemoval) {
	t.Helper()
	q := openRemovalQueue(t, filepath.Join(t.TempDir(), "q.db"))
	for _, id := range []string{"l1", "l2"} {
		if err := q.RecordLocalMedia(id, "n1", "h1", "ACTIVE"); err != nil {
			t.Fatal(err)
		}
	}
	added, err := q.SyncServerRemovals([]RemovalIn{{ID: 7, NodeUUID: "n1", FileName: "a.jpg"}})
	if err != nil || added != 1 {
		t.Fatalf("SyncServerRemovals = %d, %v, want 1 removal added", added, err)
	}
	pending, err := q.ListPendingRemovals()
	if err != nil {
		t.Fatal(err)
	}
	if len(pending) != 2 || pending[0].LocalID != "l1" || pending[1].LocalID != "l2" ||
		pending[0].ID == pending[1].ID || pending[0].RemovalID != 7 || pending[1].RemovalID != 7 {
		t.Fatalf("pending = %+v, want both items under removal 7, each with its own id", pending)
	}
	return q, pending
}

func unacked(t *testing.T, q *Queue) []RemovalAnswer {
	t.Helper()
	out, err := q.ListUnackedRemovals(10)
	if err != nil {
		t.Fatal(err)
	}
	return out
}

func TestServerRemoval_TwoItemsOneNodeAckedOnceAllAnswered(t *testing.T) {
	for _, tc := range []struct{ first, second, want string }{
		{RemovalRemoved, RemovalRemoved, RemovalRemoved},
		{RemovalRemoved, RemovalDeclined, RemovalDeclined},
		{RemovalRemoved, RemovalKeptModified, RemovalKeptModified},
		{RemovalKeptModified, RemovalDeclined, RemovalDeclined},
		{RemovalNotFound, RemovalRemoved, RemovalRemoved},
		{RemovalNotFound, RemovalNotFound, RemovalNotFound},
	} {
		q, pending := twoItemsOnOneNode(t)
		if _, err := q.RecordRemovalResults(map[int64]string{pending[0].ID: tc.first}); err != nil {
			t.Fatal(err)
		}
		if got := unacked(t, q); len(got) != 0 {
			t.Fatalf("unacked = %+v with one item unanswered, want none", got)
		}
		if _, err := q.RecordRemovalResults(map[int64]string{pending[1].ID: tc.second}); err != nil {
			t.Fatal(err)
		}
		got := unacked(t, q)
		if len(got) != 1 || got[0] != (RemovalAnswer{RemovalID: 7, Result: tc.want}) {
			t.Fatalf("%s + %s: unacked = %+v, want removal 7 %s", tc.first, tc.second, got, tc.want)
		}
		if err := q.MarkRemovalsAcked([]int64{7}); err != nil {
			t.Fatal(err)
		}
		if got := unacked(t, q); len(got) != 0 {
			t.Fatalf("unacked = %+v after the ack, want none", got)
		}
		// Only the removed copies stay suppressed from delete reporting.
		for id, result := range map[string]string{"l1": tc.first, "l2": tc.second} {
			removed, err := q.IsRemovedByServer(id)
			if err != nil || removed != (result == RemovalRemoved) {
				t.Errorf("%s + %s: IsRemovedByServer(%s) = %v, %v", tc.first, tc.second, id, removed, err)
			}
		}
	}
}

func TestServerRemoval_TwoItemsRestoredOnServer(t *testing.T) {
	q, _ := twoItemsOnOneNode(t)
	if _, err := q.SyncServerRemovals(nil); err != nil {
		t.Fatal(err)
	}
	if pending, err := q.ListPendingRemovals(); err != nil || len(pending) != 0 {
		t.Fatalf("pending = %+v, %v, want none", pending, err)
	}
	states, err := q.GetServerStates()
	if err != nil || states["l1"] == ServerStateTrashed || states["l2"] == ServerStateTrashed {
		t.Errorf("server states = %v, %v, want neither item trashed", states, err)
	}
}

func TestServerRemoval_TwoItemsUploadedAgainBeforeAck(t *testing.T) {
	q, pending := twoItemsOnOneNode(t)
	if _, err := q.RecordRemovalResults(map[int64]string{pending[0].ID: RemovalRemoved, pending[1].ID: RemovalRemoved}); err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"l1", "l2"} {
		if err := q.RecordLocalMedia(id, "n1", "h1", "ACTIVE"); err != nil {
			t.Fatal(err)
		}
	}
	if got := unacked(t, q); len(got) != 1 || got[0].Result != RemovalRemoved {
		t.Fatalf("unacked = %+v, want removal 7 still to be acked", got)
	}
}

// A database from before server_removal held one row per item keeps its rows
// and can then store two items for one removal.
func TestOpen_MigratesServerRemoval(t *testing.T) {
	path := filepath.Join(t.TempDir(), "q.db")
	old, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	for _, stmt := range []string{
		`CREATE TABLE server_removal (removal_id INTEGER PRIMARY KEY, node_uuid TEXT NOT NULL DEFAULT '',
			local_id TEXT NOT NULL DEFAULT '', file_name TEXT NOT NULL DEFAULT '', trashed_at_unix INTEGER NOT NULL DEFAULT 0,
			result TEXT NOT NULL DEFAULT '', acked INTEGER NOT NULL DEFAULT 0,
			created_at_unix INTEGER NOT NULL, updated_at_unix INTEGER NOT NULL)`,
		`CREATE INDEX idx_server_removal_local_id ON server_removal(local_id)`,
		`INSERT INTO server_removal (removal_id, local_id, result, created_at_unix, updated_at_unix) VALUES (3, 'gone', 'removed', 1, 1)`,
	} {
		if _, err := old.Exec(stmt); err != nil {
			t.Fatal(err)
		}
	}
	if err := old.Close(); err != nil {
		t.Fatal(err)
	}

	first := openRemovalQueue(t, path)
	if err := first.Close(); err != nil {
		t.Fatal(err)
	}
	q := openRemovalQueue(t, path) // the migration runs once
	if got := unacked(t, q); len(got) != 1 || got[0] != (RemovalAnswer{RemovalID: 3, Result: RemovalRemoved}) {
		t.Fatalf("unacked = %+v, want the stored removal 3", got)
	}
	var indexes int
	if err := q.DB().QueryRow(`SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND tbl_name = 'server_removal'`).Scan(&indexes); err != nil || indexes != 2 {
		t.Errorf("indexes = %d, %v, want 2", indexes, err)
	}
	for _, id := range []string{"l1", "l2"} {
		if err := q.RecordLocalMedia(id, "n1", "h1", "ACTIVE"); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := q.SyncServerRemovals([]RemovalIn{{ID: 7, NodeUUID: "n1"}}); err != nil {
		t.Fatal(err)
	}
	if pending, err := q.ListPendingRemovals(); err != nil || len(pending) != 2 {
		t.Fatalf("pending = %+v, %v, want two items", pending, err)
	}
}

// A removal stored before the upgrade named one copy; the migration offers the
// others too, unless the server already has the answer or it cannot change.
func TestOpen_MigrationMapsStoredRemovalToEveryCopy(t *testing.T) {
	for _, tc := range []struct {
		result       string
		acked, added int
	}{
		{RemovalUndecided, 0, 1},
		{RemovalRemoved, 0, 1},
		{RemovalRemoved, 1, 0},
		{RemovalDeclined, 0, 0},
	} {
		path := filepath.Join(t.TempDir(), "q.db")
		before := openRemovalQueue(t, path)
		for _, id := range []string{"l1", "l2"} {
			if err := before.RecordLocalMedia(id, "n1", "h1", "ACTIVE"); err != nil {
				t.Fatal(err)
			}
		}
		for _, stmt := range []string{
			`DROP TABLE server_removal`,
			`CREATE TABLE server_removal (removal_id INTEGER PRIMARY KEY, node_uuid TEXT NOT NULL DEFAULT '',
				local_id TEXT NOT NULL DEFAULT '', file_name TEXT NOT NULL DEFAULT '', trashed_at_unix INTEGER NOT NULL DEFAULT 0,
				result TEXT NOT NULL DEFAULT '', acked INTEGER NOT NULL DEFAULT 0,
				created_at_unix INTEGER NOT NULL, updated_at_unix INTEGER NOT NULL)`,
		} {
			if _, err := before.DB().Exec(stmt); err != nil {
				t.Fatal(err)
			}
		}
		if _, err := before.DB().Exec(`INSERT INTO server_removal
			(removal_id, node_uuid, local_id, result, acked, created_at_unix, updated_at_unix)
			VALUES (3, 'n1', 'l1', ?, ?, 1, 1)`, tc.result, tc.acked); err != nil {
			t.Fatal(err)
		}
		if err := before.Close(); err != nil {
			t.Fatal(err)
		}

		q := openRemovalQueue(t, path)
		var others int
		if err := q.DB().QueryRow(`SELECT COUNT(*) FROM server_removal
			WHERE removal_id = 3 AND local_id = 'l2' AND result = ''`).Scan(&others); err != nil || others != tc.added {
			t.Fatalf("%q acked=%d: rows for l2 = %d, %v, want %d", tc.result, tc.acked, others, err, tc.added)
		}
		if tc.added == 0 {
			continue
		}
		if got := unacked(t, q); len(got) != 0 {
			t.Fatalf("%q: unacked = %+v with l2 unanswered, want none", tc.result, got)
		}
		states, err := q.GetServerStates()
		if err != nil || states["l2"] != ServerStateTrashed {
			t.Errorf("%q: server states = %v, %v, want l2 trashed", tc.result, states, err)
		}
	}
}
