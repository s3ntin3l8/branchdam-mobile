package queue

import (
	"database/sql"
	"fmt"
)

// Removal results (the values POST /api/v1/agent/removals/ack takes). ”
// (RemovalUndecided) is a removal the user has not answered yet.
const (
	RemovalUndecided    = ""
	RemovalRemoved      = "removed"
	RemovalDeclined     = "declined"
	RemovalNotFound     = "not_found"
	RemovalKeptModified = "kept_modified"
)

// ServerRemoval is one row of server_removal: one phone item of a removal.
type ServerRemoval struct {
	// ID is the row's own id, the one RecordRemovalResults takes.
	ID            int64
	RemovalID     int64 // the server's id
	NodeUUID      string
	LocalID       string
	FileName      string
	TrashedAtUnix int64
	Result        string
	Acked         bool
}

// RemovalAnswer is what the server is told about one removal.
type RemovalAnswer struct {
	RemovalID int64
	Result    string
}

// RemovalIn is a removal as the server listed it.
type RemovalIn struct {
	ID            int64
	NodeUUID      string
	FileName      string
	TrashedAtUnix int64
}

// SyncServerRemovals reconciles server_removal with a complete list from the
// server, in one transaction:
//   - a listed removal not stored yet is added, one row for every local item
//     its node was uploaded as (a reclaimed item has no local copy and a node
//     this device has no item for is the same); with no local item it is
//     stored as not_found, to be acked right away;
//   - a stored removal the user has not decided on that the list no longer
//     names (restored on the server) is dropped. Decided rows stay until
//     their ack went through.
//
// Mapped items are marked trashed on the server, which the gallery shows.
// Returns how many removals were added.
func (q *Queue) SyncServerRemovals(listed []RemovalIn) (int, error) {
	q.mu.Lock()
	defer q.mu.Unlock()

	tx, err := q.db.Begin()
	if err != nil {
		return 0, fmt.Errorf("begin removal sync failed: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	now := nowUnix()
	added := 0
	keep := make(map[int64]bool, len(listed))
	for _, r := range listed {
		keep[r.ID] = true
		var exists int
		if err := tx.QueryRow(`SELECT EXISTS(SELECT 1 FROM server_removal WHERE removal_id = ?)`, r.ID).Scan(&exists); err != nil {
			return 0, fmt.Errorf("query removal failed: %w", err)
		}
		if exists == 1 {
			continue
		}
		localIDs, err := localItemsOfNode(tx, r.NodeUUID)
		if err != nil {
			return 0, err
		}
		result := RemovalUndecided
		if len(localIDs) == 0 {
			localIDs, result = []string{""}, RemovalNotFound
		}
		for _, localID := range localIDs {
			if err := storeRemovalItem(tx, r, localID, result, now); err != nil {
				return 0, err
			}
		}
		added++
	}

	rows, err := tx.Query(`SELECT removal_id, local_id FROM server_removal WHERE result = ''`)
	if err != nil {
		return 0, fmt.Errorf("query undecided removals failed: %w", err)
	}
	type dropped struct {
		id      int64
		localID string
	}
	var drop []dropped
	for rows.Next() {
		var id int64
		var lid string
		if err := rows.Scan(&id, &lid); err != nil {
			_ = rows.Close()
			return 0, fmt.Errorf("read undecided removals failed: %w", err)
		}
		if !keep[id] {
			drop = append(drop, dropped{id, lid})
		}
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return 0, err
	}
	_ = rows.Close()
	for _, d := range drop {
		if _, err := tx.Exec(`DELETE FROM server_removal WHERE removal_id = ? AND result = ''`, d.id); err != nil {
			return 0, fmt.Errorf("drop cancelled removal failed: %w", err)
		}
		if d.localID == "" {
			continue
		}
		// Restored on the server: the item is live again, so clear the
		// trashed mark (unless another removal still names the item) and
		// let the next server-state refresh re-check it.
		if _, err := tx.Exec(`UPDATE local_media_state SET server_state = '', server_checked_unix = 0
			WHERE local_id = ? AND server_state = ?
			AND NOT EXISTS (SELECT 1 FROM server_removal WHERE local_id = ?)`,
			d.localID, ServerStateTrashed, d.localID); err != nil {
			return 0, fmt.Errorf("clear restored item's trashed mark failed: %w", err)
		}
	}
	if err := tx.Commit(); err != nil {
		return 0, fmt.Errorf("commit removal sync failed: %w", err)
	}
	return added, nil
}

// storeRemovalItem adds the row of one phone item of r, and marks the item
// trashed on the server: the gallery says so until the user decides.
func storeRemovalItem(tx *sql.Tx, r RemovalIn, localID, result string, now int64) error {
	if _, err := tx.Exec(`INSERT INTO server_removal
		(removal_id, node_uuid, local_id, file_name, trashed_at_unix, result, acked, created_at_unix, updated_at_unix)
		VALUES (?, ?, ?, ?, ?, ?, 0, ?, ?)`,
		r.ID, r.NodeUUID, localID, r.FileName, r.TrashedAtUnix, result, now, now); err != nil {
		return fmt.Errorf("store removal failed: %w", err)
	}
	if localID == "" {
		return nil
	}
	if _, err := tx.Exec(`UPDATE local_media_state SET server_state = ?, server_checked_unix = ? WHERE local_id = ?`,
		ServerStateTrashed, now, localID); err != nil {
		return fmt.Errorf("mark removal's item trashed failed: %w", err)
	}
	return nil
}

// localItemsOfNode returns every item on the phone uploaded as nodeUUID,
// downloaded copies last.
func localItemsOfNode(tx *sql.Tx, nodeUUID string) ([]string, error) {
	if nodeUUID == "" {
		return nil, nil
	}
	rows, err := tx.Query(`SELECT local_id FROM local_media_state
		WHERE node_uuid = ? AND is_offloaded = 0
		ORDER BY downloaded ASC, created_at_unix ASC, local_id ASC`, nodeUUID)
	if err != nil {
		return nil, fmt.Errorf("map removal to local items failed: %w", err)
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, fmt.Errorf("read removal's local item failed: %w", err)
		}
		out = append(out, id)
	}
	return out, rows.Err()
}

// HasUndecidedRemovals reports whether a removal waits for the user.
func (q *Queue) HasUndecidedRemovals() (bool, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()
	var n int
	err := q.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM server_removal WHERE result = '')`).Scan(&n)
	return n == 1, err
}

// ListPendingRemovals returns the items of removals the user has not decided
// on, oldest trash first.
func (q *Queue) ListPendingRemovals() ([]ServerRemoval, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()
	rows, err := q.db.Query(`SELECT item_id, removal_id, node_uuid, local_id, file_name, trashed_at_unix, result, acked
		FROM server_removal WHERE result = '' ORDER BY trashed_at_unix ASC, removal_id ASC, item_id ASC`)
	if err != nil {
		return nil, fmt.Errorf("query removals failed: %w", err)
	}
	defer rows.Close()
	var out []ServerRemoval
	for rows.Next() {
		var r ServerRemoval
		var acked int
		if err := rows.Scan(&r.ID, &r.RemovalID, &r.NodeUUID, &r.LocalID, &r.FileName, &r.TrashedAtUnix, &r.Result, &acked); err != nil {
			return nil, fmt.Errorf("read removals failed: %w", err)
		}
		r.Acked = acked == 1
		out = append(out, r)
	}
	return out, rows.Err()
}

// ListUnackedRemovals returns the answers the server was not told yet, oldest
// removal first, at most limit. A removal is answered once all its items are.
// It reads 'removed' only when no copy was kept: a declined item makes the
// whole removal declined, else a kept_modified one makes it kept_modified,
// else one removed item makes it removed (the others were already gone).
func (q *Queue) ListUnackedRemovals(limit int) ([]RemovalAnswer, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()
	rows, err := q.db.Query(`SELECT removal_id, CASE
			WHEN SUM(result = ?) > 0 THEN ?
			WHEN SUM(result = ?) > 0 THEN ?
			WHEN SUM(result = ?) > 0 THEN ?
			ELSE ? END
		FROM server_removal GROUP BY removal_id
		HAVING SUM(result = '') = 0 AND MIN(acked) = 0
		ORDER BY removal_id ASC LIMIT ?`,
		RemovalDeclined, RemovalDeclined,
		RemovalKeptModified, RemovalKeptModified,
		RemovalRemoved, RemovalRemoved,
		RemovalNotFound, max(limit, 1))
	if err != nil {
		return nil, fmt.Errorf("query unacked removals failed: %w", err)
	}
	defer rows.Close()
	var out []RemovalAnswer
	for rows.Next() {
		var a RemovalAnswer
		if err := rows.Scan(&a.RemovalID, &a.Result); err != nil {
			return nil, fmt.Errorf("read unacked removals failed: %w", err)
		}
		out = append(out, a)
	}
	return out, rows.Err()
}

// RecordRemovalResults stores the user's answer for each undecided item named
// in results (ServerRemoval.ID -> one of the Removal* results), in one
// transaction.
// An id that is unknown or already decided is left alone. Returns how many
// rows changed.
func (q *Queue) RecordRemovalResults(results map[int64]string) (int, error) {
	q.mu.Lock()
	defer q.mu.Unlock()
	tx, err := q.db.Begin()
	if err != nil {
		return 0, fmt.Errorf("begin removal decision failed: %w", err)
	}
	defer func() { _ = tx.Rollback() }()
	now := nowUnix()
	changed := 0
	for id, result := range results {
		res, err := tx.Exec(`UPDATE server_removal SET result = ?, updated_at_unix = ? WHERE item_id = ? AND result = ''`, result, now, id)
		if err != nil {
			return 0, fmt.Errorf("record removal decision failed: %w", err)
		}
		if n, _ := res.RowsAffected(); n > 0 {
			changed++
		}
	}
	if err := tx.Commit(); err != nil {
		return 0, fmt.Errorf("commit removal decision failed: %w", err)
	}
	return changed, nil
}

// MarkRemovalsAcked records that the server has the answers to the removals
// removalIDs. A 'removed' row stays (it blocks the delete echo, see
// IsRemovedByServer) unless forgetRemoval detached it from its item; any
// other acked row is done with and deleted.
func (q *Queue) MarkRemovalsAcked(removalIDs []int64) error {
	if len(removalIDs) == 0 {
		return nil
	}
	q.mu.Lock()
	defer q.mu.Unlock()
	tx, err := q.db.Begin()
	if err != nil {
		return fmt.Errorf("begin removal ack failed: %w", err)
	}
	defer func() { _ = tx.Rollback() }()
	now := nowUnix()
	for _, id := range removalIDs {
		if _, err := tx.Exec(`UPDATE server_removal SET acked = 1, updated_at_unix = ? WHERE removal_id = ? AND result != ''`, now, id); err != nil {
			return fmt.Errorf("mark removal acked failed: %w", err)
		}
	}
	if _, err := tx.Exec(`DELETE FROM server_removal WHERE acked = 1 AND (result != ? OR local_id = '')`, RemovalRemoved); err != nil {
		return fmt.Errorf("prune acked removals failed: %w", err)
	}
	if err := tx.Commit(); err != nil {
		return fmt.Errorf("commit removal ack failed: %w", err)
	}
	return nil
}

// forgetRemoval ends the delete-echo suppression of localID, whose file is on
// the phone again: an acked 'removed' row is deleted, an unacked one is
// detached from the item so its ack is still sent. Delete events still queued
// from before are skipped first: without the row they would be sent and trash
// the server copy.
func forgetRemoval(tx *sql.Tx, localID string, now int64) error {
	var removed bool
	if err := tx.QueryRow(`SELECT EXISTS(SELECT 1 FROM server_removal WHERE local_id = ? AND result = ?)`,
		localID, RemovalRemoved).Scan(&removed); err != nil {
		return fmt.Errorf("query removed-by-server failed: %w", err)
	}
	if !removed {
		return nil
	}
	// Older iOS builds queued events under "ph://<id>", and older shells under
	// the node UUID, which is read from the row before it goes.
	if _, err := tx.Exec(`UPDATE event_queue SET status = ?, error_msg = ?, updated_at_unix = ?
		WHERE event_type = 'EVENT_NODE_DELETED' AND status IN ('PENDING', 'IN_PROGRESS')
		AND CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.localId') END IN (
			SELECT ? UNION ALL SELECT 'ph://' || ?
			UNION ALL SELECT node_uuid FROM server_removal WHERE local_id = ? AND result = ? AND node_uuid != '')`,
		string(EventSkipped), "delete not sent: removed because the server asked", now,
		localID, localID, localID, RemovalRemoved); err != nil {
		return fmt.Errorf("skip removal's queued delete failed: %w", err)
	}
	if _, err := tx.Exec(`DELETE FROM server_removal WHERE local_id = ? AND result = ? AND acked = 1`, localID, RemovalRemoved); err != nil {
		return fmt.Errorf("forget removal failed: %w", err)
	}
	if _, err := tx.Exec(`UPDATE server_removal SET local_id = '', updated_at_unix = ? WHERE local_id = ? AND result = ?`,
		now, localID, RemovalRemoved); err != nil {
		return fmt.Errorf("detach removal failed: %w", err)
	}
	return nil
}

// IsRemovedByServer reports whether the user removed localID from the phone
// because the server asked: its delete must not be reported back.
func (q *Queue) IsRemovedByServer(localID string) (bool, error) {
	if localID == "" {
		return false, nil
	}
	q.mu.RLock()
	defer q.mu.RUnlock()
	var n int
	err := q.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM server_removal WHERE local_id = ? AND result = ?)`, localID, RemovalRemoved).Scan(&n)
	if err != nil {
		return false, fmt.Errorf("query removed-by-server failed: %w", err)
	}
	return n == 1, nil
}

// migrateServerRemoval rebuilds a server_removal table from before it held one
// row per phone item (removal_id was the primary key). A stored row keeps its
// removal_id as item_id. A removal the server does not have an answer to yet,
// and whose answer can still change (undecided or 'removed'), also gets a row
// for every other phone item of its node: SyncServerRemovals never maps a
// stored removal again.
func migrateServerRemoval(db *sql.DB) error {
	tx, err := db.Begin()
	if err != nil {
		return fmt.Errorf("begin server_removal migration: %w", err)
	}
	defer func() { _ = tx.Rollback() }()
	var migrated bool
	if err := tx.QueryRow(`SELECT EXISTS(SELECT 1 FROM pragma_table_info('server_removal') WHERE name = 'item_id')`).Scan(&migrated); err != nil {
		return fmt.Errorf("query server_removal columns: %w", err)
	}
	if migrated {
		return nil
	}
	const columns = `removal_id, node_uuid, local_id, file_name, trashed_at_unix, result, acked, created_at_unix, updated_at_unix`
	for _, stmt := range []string{
		`ALTER TABLE server_removal RENAME TO server_removal_old`,
		// The indexes moved with the table; free their names.
		`DROP INDEX IF EXISTS idx_server_removal_local_id`,
		`DROP INDEX IF EXISTS idx_server_removal_removal_id`,
		// Only server_removal is missing, so this creates it and its indexes.
		schemaSQL,
		`INSERT INTO server_removal (item_id, ` + columns + `) SELECT removal_id, ` + columns + ` FROM server_removal_old`,
		`DROP TABLE server_removal_old`,
	} {
		if _, err := tx.Exec(stmt); err != nil {
			return fmt.Errorf("migrate server_removal: %w", err)
		}
	}
	if err := addOtherRemovalItems(tx, nowUnix()); err != nil {
		return err
	}
	return tx.Commit()
}

// addOtherRemovalItems gives each migrated removal that can still change its
// answer an undecided row for every phone item of its node it does not name.
func addOtherRemovalItems(tx *sql.Tx, now int64) error {
	rows, err := tx.Query(`SELECT removal_id, node_uuid, local_id, file_name, trashed_at_unix FROM server_removal
		WHERE acked = 0 AND local_id != '' AND result IN (?, ?)`, RemovalUndecided, RemovalRemoved)
	if err != nil {
		return fmt.Errorf("query removals to remap: %w", err)
	}
	defer rows.Close()
	type stored struct {
		r       RemovalIn
		localID string
	}
	var old []stored
	for rows.Next() {
		var s stored
		if err := rows.Scan(&s.r.ID, &s.r.NodeUUID, &s.localID, &s.r.FileName, &s.r.TrashedAtUnix); err != nil {
			return fmt.Errorf("read removals to remap: %w", err)
		}
		old = append(old, s)
	}
	if err := rows.Err(); err != nil {
		return fmt.Errorf("read removals to remap: %w", err)
	}
	// The transaction has one connection; free it before writing.
	_ = rows.Close()
	for _, s := range old {
		localIDs, err := localItemsOfNode(tx, s.r.NodeUUID)
		if err != nil {
			return err
		}
		for _, localID := range localIDs {
			if localID == s.localID {
				continue
			}
			if err := storeRemovalItem(tx, s.r, localID, RemovalUndecided, now); err != nil {
				return err
			}
		}
	}
	return nil
}
