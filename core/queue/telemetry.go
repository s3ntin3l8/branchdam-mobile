package queue

import (
	"context"
	"database/sql"
	"errors"
	"time"
)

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
	// baseline (size or, on iOS, mtime only) are recorded, i.e. what the safe-reclaim gates can act on
	// (the upload only completed on a matching server BLAKE3).
	SafeToFreeBytes int64
	SafeToFreeCount int64
}

// telemetryMediaSQL sums the backed-up and safe-to-free figures.
const telemetryMediaSQL = `SELECT
		COUNT(*),
		COALESCE(SUM(COALESCE(NULLIF(size_bytes, 0),
			(SELECT MAX(u.size_bytes) FROM upload_queue u WHERE u.blake3_hash = l.blake3_hash AND u.status = 'COMPLETED'), 0)), 0),
		COALESCE(SUM(CASE WHEN blake3_hash != '' AND (size_bytes > 0 OR modified_unix > 0) THEN 1 ELSE 0 END), 0),
		COALESCE(SUM(CASE WHEN blake3_hash != '' AND (size_bytes > 0 OR modified_unix > 0) THEN
			COALESCE(NULLIF(size_bytes, 0),
				(SELECT MAX(u.size_bytes) FROM upload_queue u WHERE u.blake3_hash = l.blake3_hash AND u.status = 'COMPLETED'), 0)
			ELSE 0 END), 0)
		FROM local_media_state l
		WHERE node_uuid != '' AND is_offloaded = 0 AND downloaded = 0 AND NOT ` + otherServerSQL

// TelemetryStats reads the figures in one consistent view of queue.db. ctx
// bounds the queries, including the wait for the single connection.
func (q *Queue) TelemetryStats(ctx context.Context) (TelemetryStats, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()

	var s TelemetryStats
	err := q.db.QueryRowContext(ctx, `SELECT
		COALESCE(SUM(CASE WHEN status IN ('PENDING', 'IN_PROGRESS') THEN 1 ELSE 0 END), 0),
		COALESCE(SUM(CASE WHEN status = 'FAILED' THEN 1 ELSE 0 END), 0)
		FROM upload_queue`).Scan(&s.PendingCount, &s.FailedCount)
	if err != nil {
		return s, err
	}
	err = q.db.QueryRowContext(ctx, telemetryMediaSQL).
		Scan(&s.BackedUpCount, &s.BackedUpBytes, &s.SafeToFreeCount, &s.SafeToFreeBytes)
	return s, err
}

const lastTelemetryKey = "last_telemetry_attempt"

// LastTelemetryAttempt is when a telemetry report was last tried (zero time
// if never), kept in queue.db so the throttle spans process restarts.
func (q *Queue) LastTelemetryAttempt() (time.Time, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()
	var v int64
	err := q.db.QueryRow(`SELECT value_unix FROM device_state WHERE key = ?`, lastTelemetryKey).Scan(&v)
	if errors.Is(err, sql.ErrNoRows) {
		return time.Time{}, nil
	}
	if err != nil {
		return time.Time{}, err
	}
	return time.Unix(v, 0), nil
}

// SetLastTelemetryAttempt records that a telemetry report was tried at t.
func (q *Queue) SetLastTelemetryAttempt(t time.Time) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	_, err := q.db.Exec(`INSERT INTO device_state(key, value_unix) VALUES(?, ?)
		ON CONFLICT(key) DO UPDATE SET value_unix = excluded.value_unix`, lastTelemetryKey, t.Unix())
	return err
}
