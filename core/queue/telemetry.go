package queue

// TelemetryStats are the queue figures of the phone's telemetry report.
type TelemetryStats struct {
	// PendingCount is the uploads still to send (PENDING or IN_PROGRESS);
	// FailedCount those that ran out of retries.
	PendingCount int64
	FailedCount  int64
	// BackedUp* is the local media the server holds: recorded with a node
	// UUID (size from its reclaim baseline, else its completed upload), still on the phone and not a copy saved from the server.
	BackedUpBytes int64
	BackedUpCount int64
	// SafeToFree* is the subset of BackedUp* whose BLAKE3 and reclaim
	// baseline are recorded, i.e. what the safe-reclaim gates can act on
	// (the upload only completed on a matching server BLAKE3).
	SafeToFreeBytes int64
	SafeToFreeCount int64
}

// TelemetryStats reads the figures in one consistent view of queue.db.
func (q *Queue) TelemetryStats() (TelemetryStats, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()

	var s TelemetryStats
	err := q.db.QueryRow(`SELECT
		COALESCE(SUM(CASE WHEN status IN ('PENDING', 'IN_PROGRESS') THEN 1 ELSE 0 END), 0),
		COALESCE(SUM(CASE WHEN status = 'FAILED' THEN 1 ELSE 0 END), 0)
		FROM upload_queue`).Scan(&s.PendingCount, &s.FailedCount)
	if err != nil {
		return s, err
	}
	err = q.db.QueryRow(`SELECT
		COUNT(*),
		COALESCE(SUM(COALESCE(NULLIF(size_bytes, 0),
			(SELECT MAX(u.size_bytes) FROM upload_queue u WHERE u.blake3_hash = l.blake3_hash AND u.status = 'COMPLETED'), 0)), 0),
		COALESCE(SUM(CASE WHEN blake3_hash != '' AND size_bytes > 0 THEN 1 ELSE 0 END), 0),
		COALESCE(SUM(CASE WHEN blake3_hash != '' AND size_bytes > 0 THEN size_bytes ELSE 0 END), 0)
		FROM local_media_state l
		WHERE node_uuid != '' AND is_offloaded = 0 AND downloaded = 0`).
		Scan(&s.BackedUpCount, &s.BackedUpBytes, &s.SafeToFreeCount, &s.SafeToFreeBytes)
	return s, err
}
