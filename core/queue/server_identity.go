package queue

import (
	"crypto/hmac"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"fmt"
)

// Which server a completed upload is on. Server ids are compared, never URLs.
// device_state keeps the latest handshake's serverId (no row: unknown, e.g. a
// server without the field) and a fingerprint of the pairing's API key; the
// upload and local media rows keep the serverId they completed under. A row
// with another id than the current one is treated as not uploaded.
const (
	serverIDKey   = "server_id"
	pairingKeyKey = "pairing_key"
	// nextKeyKey is a key about to replace (or be replaced by) the pairing's
	// key through rotation; it is the same pairing.
	nextKeyKey = "pairing_key_next"

	// previousPairingServerID marks rows that completed before any serverId
	// was known, under a pairing that has since been replaced. It equals no
	// server's id.
	previousPairingServerID = "previous-pairing"

	// currentServerIDSQL is the current serverId, "" when unknown.
	currentServerIDSQL = `COALESCE((SELECT value_text FROM device_state WHERE key = '` + serverIDKey + `'), '')`

	// otherServerSQL is true for a row (of the table the enclosing query
	// reads) that completed on another server than the current one. It is
	// false while either id is unknown.
	otherServerSQL = `(server_id != '' AND server_id != COALESCE((SELECT value_text FROM device_state WHERE key = '` + serverIDKey + `'), server_id))`
)

// pairingFingerprint identifies apiKey without storing it: an HMAC keyed by
// the key itself over a fixed label. The key is a random token, not a
// password, so no slow password hash is needed.
func pairingFingerprint(apiKey string) string {
	mac := hmac.New(sha256.New, []byte(apiKey))
	mac.Write([]byte("branchdam-pairing"))
	return hex.EncodeToString(mac.Sum(nil))
}

const upsertDeviceTextSQL = `INSERT INTO device_state (key, value_text) VALUES (?, ?)
	ON CONFLICT(key) DO UPDATE SET value_text = excluded.value_text`

// SeedPairingKey records apiKey as the pairing's key when none is recorded,
// so that a later re-pair is noticed even if no handshake succeeded before it.
func (q *Queue) SeedPairingKey(apiKey string) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	_, err := q.db.Exec(`INSERT INTO device_state (key, value_text) VALUES (?, ?) ON CONFLICT(key) DO NOTHING`,
		pairingKeyKey, pairingFingerprint(apiKey))
	return err
}

// AcceptPairingKey records that apiKey belongs to the current pairing: a
// rotated (or reverted) key, which is not a re-pair. Call it before the key
// is stored, so that a process that dies in between still knows it.
func (q *Queue) AcceptPairingKey(apiKey string) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	_, err := q.db.Exec(upsertDeviceTextSQL, nextKeyKey, pairingFingerprint(apiKey))
	return err
}

// PairingChanged reports whether apiKey belongs to another pairing than the
// one the latest successful handshake was made under, so that the server ids
// recorded so far may not describe the server apiKey reaches.
func (q *Queue) PairingChanged(apiKey string) (bool, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()
	return pairingChanged(q.db, pairingFingerprint(apiKey))
}

func pairingChanged(db interface {
	QueryRow(string, ...any) *sql.Row
}, fingerprint string) (bool, error) {
	var recorded, accepted bool
	err := db.QueryRow(`SELECT EXISTS(SELECT 1 FROM device_state WHERE key = ?1),
		EXISTS(SELECT 1 FROM device_state WHERE key IN (?1, ?2) AND value_text = ?3)`,
		pairingKeyKey, nextKeyKey, fingerprint).Scan(&recorded, &accepted)
	if err != nil {
		return false, fmt.Errorf("read pairing: %w", err)
	}
	return recorded && !accepted, nil
}

// NoteServer records a successful handshake that was signed with apiKey and
// answered serverID ("" from a server without the field).
//
// Completed rows that carry no server id yet are given serverID, unless the
// device was re-paired (apiKey differs from the recorded one): their server
// is then unknown, and they are marked so that no server id matches them.
func (q *Queue) NoteServer(serverID, apiKey string) error {
	q.mu.Lock()
	defer q.mu.Unlock()

	tx, err := q.db.Begin()
	if err != nil {
		return fmt.Errorf("begin note server: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	fingerprint := pairingFingerprint(apiKey)
	changed, err := pairingChanged(tx, fingerprint)
	if err != nil {
		return err
	}
	if changed {
		if err := stampUnknownServer(tx, previousPairingServerID); err != nil {
			return err
		}
		if _, err := tx.Exec(`DELETE FROM device_state WHERE key = ?`, nextKeyKey); err != nil {
			return fmt.Errorf("forget rotated key: %w", err)
		}
	}
	if _, err := tx.Exec(upsertDeviceTextSQL, pairingKeyKey, fingerprint); err != nil {
		return fmt.Errorf("record pairing: %w", err)
	}
	if serverID == "" {
		if _, err := tx.Exec(`DELETE FROM device_state WHERE key = ?`, serverIDKey); err != nil {
			return fmt.Errorf("forget server id: %w", err)
		}
	} else {
		if _, err := tx.Exec(upsertDeviceTextSQL, serverIDKey, serverID); err != nil {
			return fmt.Errorf("record server id: %w", err)
		}
		if err := stampUnknownServer(tx, serverID); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// stampUnknownServer gives serverID to the completed rows that have none.
// Pending rows are left alone.
func stampUnknownServer(tx *sql.Tx, serverID string) error {
	if _, err := tx.Exec(`UPDATE upload_queue SET server_id = ? WHERE server_id = '' AND status = 'COMPLETED'`, serverID); err != nil {
		return fmt.Errorf("stamp uploads: %w", err)
	}
	if _, err := tx.Exec(`UPDATE local_media_state SET server_id = ? WHERE server_id = '' AND node_uuid != ''`, serverID); err != nil {
		return fmt.Errorf("stamp local media: %w", err)
	}
	return nil
}

// IsUploadOnOtherServer reports whether upload row id completed on another
// server than the current one.
func (q *Queue) IsUploadOnOtherServer(id int64) (bool, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()
	var other bool
	err := q.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM upload_queue WHERE id = ? AND status = 'COMPLETED' AND `+otherServerSQL+`)`, id).Scan(&other)
	if err != nil {
		return false, fmt.Errorf("query upload server: %w", err)
	}
	return other, nil
}

// IsMediaOnOtherServer reports whether localID's row recorded its node on
// another server than the current one.
func (q *Queue) IsMediaOnOtherServer(localID string) (bool, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()
	var other bool
	err := q.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM local_media_state WHERE local_id = ? AND `+otherServerSQL+`)`, localID).Scan(&other)
	if err != nil {
		return false, fmt.Errorf("query media server: %w", err)
	}
	return other, nil
}
