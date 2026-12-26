package queue

import (
	"database/sql"
	"errors"
	"fmt"
)

// MediaInfo returns the server node localID was uploaded as and the filename
// its content was queued under. Either is "" when unknown.
func (q *Queue) MediaInfo(localID string) (nodeUUID, filename string, err error) {
	q.mu.RLock()
	defer q.mu.RUnlock()
	err = q.db.QueryRow(`SELECT m.node_uuid, COALESCE((
			SELECT u.target_filename FROM upload_queue u
			WHERE u.blake3_hash = m.blake3_hash AND m.blake3_hash != ''
			ORDER BY u.id DESC LIMIT 1), '')
		FROM local_media_state m WHERE m.local_id = ?`, localID).Scan(&nodeUUID, &filename)
	if errors.Is(err, sql.ErrNoRows) {
		return "", "", nil
	}
	if err != nil {
		return "", "", fmt.Errorf("query media info failed: %w", err)
	}
	return nodeUUID, filename, nil
}
