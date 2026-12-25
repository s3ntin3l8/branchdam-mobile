package queue

import "fmt"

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
	return tx.Commit()
}
