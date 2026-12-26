package queue

import (
	"database/sql"
	"errors"
	"fmt"
)

// MarkMediaRestored records that an item is back on the phone, under any of
// the spellings in localIDs: it clears local_deleted, so the item holds its
// server node again (see HasOtherLiveMediaOnNode), and removes the item's
// eventType delete events that were not sent, including those that name the
// item's server node UUID instead of a local ID. SENT and SKIPPED rows are
// history and stay. FAILED ones are removed so nothing can send them later.
// A server removal the user accepted for the item is forgotten too (see
// forgetRemoval), so a later delete is reported again.
func (q *Queue) MarkMediaRestored(eventType string, localIDs []string) error {
	q.mu.Lock()
	defer q.mu.Unlock()

	tx, err := q.db.Begin()
	if err != nil {
		return fmt.Errorf("begin restore: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	if err := markRestored(tx, eventType, localIDs); err != nil {
		return err
	}
	// The server is not told here, so no later restore may report this delete.
	for _, localID := range localIDs {
		if _, err := tx.Exec(`UPDATE local_media_state SET deleted_scope = '' WHERE local_id = ?`, localID); err != nil {
			return fmt.Errorf("clear deleted scope: %w", err)
		}
	}
	return tx.Commit()
}

// EnqueueRestore is MarkMediaRestored that also tells the server, in one
// transaction: when a delete this device sent hid the item's server node
// (deleted_scope, on the item or another one sharing the node), it queues a
// restoreType event with payload(localID) and returns its UUID. Otherwise,
// which includes a delete that was still unsent and is dropped here, it
// queues nothing and returns "".
func (q *Queue) EnqueueRestore(deleteType, restoreType string, localIDs []string, payload func(localID string) (string, error)) (string, error) {
	q.mu.Lock()
	defer q.mu.Unlock()

	tx, err := q.db.Begin()
	if err != nil {
		return "", fmt.Errorf("begin restore: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	if err := markRestored(tx, deleteType, localIDs); err != nil {
		return "", err
	}
	eventUUID := ""
	for _, localID := range localIDs {
		var nodeUUID string
		err := tx.QueryRow(`SELECT node_uuid FROM local_media_state WHERE local_id = ? AND node_uuid != ''`, localID).Scan(&nodeUUID)
		if errors.Is(err, sql.ErrNoRows) {
			continue
		}
		if err != nil {
			return "", fmt.Errorf("query restored item: %w", err)
		}
		res, err := tx.Exec(`UPDATE local_media_state SET deleted_scope = '', updated_at_unix = ?
			WHERE node_uuid = ? AND deleted_scope != ''`, nowUnix(), nodeUUID)
		if err != nil {
			return "", fmt.Errorf("clear deleted scope: %w", err)
		}
		if n, err := res.RowsAffected(); err != nil {
			return "", fmt.Errorf("clear deleted scope: %w", err)
		} else if n == 0 {
			continue
		}
		body, err := payload(localID)
		if err != nil {
			return "", err
		}
		if len(body) > MaxEventPayloadBytes {
			return "", fmt.Errorf("%w: %d > %d", ErrPayloadTooLarge, len(body), MaxEventPayloadBytes)
		}
		if eventUUID, err = insertEvent(tx, restoreType, body); err != nil {
			return "", err
		}
		break
	}
	if err := tx.Commit(); err != nil {
		return "", fmt.Errorf("commit restore: %w", err)
	}
	return eventUUID, nil
}

// HasUnsentRestoreBefore reports whether a restoreType event queued before
// event eventID for an item on nodeUUID is still to be sent. A delete of that
// node sent ahead of it would be undone by it.
func (q *Queue) HasUnsentRestoreBefore(restoreType string, eventID int64, nodeUUID string) (bool, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()

	var exists int
	err := q.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM event_queue e JOIN local_media_state m
		ON m.local_id = CASE WHEN json_valid(e.payload_json) THEN json_extract(e.payload_json, '$.localId') END
		WHERE e.event_type = ? AND e.status IN ('PENDING', 'IN_PROGRESS') AND e.id < ? AND m.node_uuid = ?)`,
		restoreType, eventID, nodeUUID).Scan(&exists)
	if err != nil {
		return false, fmt.Errorf("query unsent restore: %w", err)
	}
	return exists == 1, nil
}

// markRestored is the work of MarkMediaRestored. The caller holds q.mu.
func markRestored(tx *sql.Tx, eventType string, localIDs []string) error {
	now := nowUnix()
	for _, localID := range localIDs {
		if _, err := tx.Exec(`UPDATE local_media_state SET local_deleted = 0, updated_at_unix = ?
			WHERE local_id = ? AND local_deleted = 1`, now, localID); err != nil {
			return fmt.Errorf("clear local_deleted: %w", err)
		}
		// json_valid: one malformed payload must not fail the whole statement.
		if _, err := tx.Exec(`DELETE FROM event_queue
			WHERE event_type = ? AND status IN ('PENDING', 'IN_PROGRESS', 'FAILED')
			  AND CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.localId') END
			      IN (?, (SELECT node_uuid FROM local_media_state WHERE local_id = ? AND node_uuid != ''))`,
			eventType, localID, localID); err != nil {
			return fmt.Errorf("drop unsent delete events: %w", err)
		}
		if err := forgetRemoval(tx, localID, now); err != nil {
			return err
		}
	}
	return nil
}
