package queue

import (
	"database/sql"
	"fmt"
)

// CountFailedUploads returns the number of uploads that used up their
// retries. CountPendingUploads does not include them.
func (q *Queue) CountFailedUploads() (int64, error) {
	return q.countFailed("upload_queue")
}

// CountFailedEvents returns the number of FAILED events: out of retries, or
// refused for good.
func (q *Queue) CountFailedEvents() (int64, error) {
	return q.countFailed("event_queue")
}

func (q *Queue) countFailed(table string) (int64, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()

	var count int64
	err := q.db.QueryRow(`SELECT COUNT(*) FROM ` + table + ` WHERE status = 'FAILED'`).Scan(&count)
	return count, err
}

// transportRecoveryVersion is the PRAGMA user_version of a database whose
// rows failed by an unreachable server have been recovered.
const transportRecoveryVersion = 1

// recoverTransportFailures runs once per database. Earlier releases counted a
// request with no HTTP response as a failed attempt, so an unreachable server
// moved uploads and events to FAILED; this puts those rows back to PENDING.
// They are recognised by the client's transport error messages, which a row
// refused by the server never carries.
func recoverTransportFailures(db *sql.DB) error {
	tx, err := db.Begin()
	if err != nil {
		return fmt.Errorf("begin transport failure recovery: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	var version int
	if err := tx.QueryRow(`PRAGMA user_version`).Scan(&version); err != nil {
		return fmt.Errorf("read user_version: %w", err)
	}
	if version >= transportRecoveryVersion {
		return nil
	}
	now := nowUnix()
	for _, table := range []string{"upload_queue", "event_queue"} {
		if _, err := tx.Exec(`UPDATE `+table+` SET status = 'PENDING', retry_count = 0, last_attempt_unix = 0, error_msg = '', updated_at_unix = ?
			WHERE status = 'FAILED' AND (
				error_msg LIKE 'branchdam client: NETWORK_ERROR: %transfer failed'
				OR error_msg LIKE 'branchdam client: NETWORK_ERROR: %http execute failed')`, now); err != nil {
			return fmt.Errorf("recover %s transport failures: %w", table, err)
		}
	}
	if _, err := tx.Exec(fmt.Sprintf(`PRAGMA user_version = %d`, transportRecoveryVersion)); err != nil {
		return fmt.Errorf("set user_version: %w", err)
	}
	return tx.Commit()
}
