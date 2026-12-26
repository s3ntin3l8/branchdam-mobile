package queue

import (
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
)

// RecordLocalMedia upserts local capture state indexed by local MediaStore
// ID / URI, with no reclaim baseline (see RecordLocalMediaWithBaseline).
func (q *Queue) RecordLocalMedia(localID, nodeUUID, blake3Hash, lifecycleState string) error {
	return q.RecordLocalMediaWithBaseline(localID, nodeUUID, blake3Hash, lifecycleState, 0, 0)
}

// RecordLocalMediaWithBaseline upserts local capture state indexed by local
// MediaStore ID / URI together with its reclaim baseline: sizeBytes and
// modifiedUnix are the original item's size and modification time (unix
// seconds) as the shell read them from the platform media store when
// blake3Hash was computed. The baseline is always overwritten with the hash,
// so a re-recorded hash never keeps a baseline that described other bytes;
// 0 means unknown.
//
// Recording the media also clears the offload flag. The flag means "this
// item's local copy was deliberately deleted, the server master is the
// only copy left" -- but this function is only ever called on the enqueue
// path, where the local file has just been read and hashed, so the local
// copy is present. Leaving the flag set from a previous life made a
// re-enqueued item still read as OFFLOADED, and made the delete event for
// it be skipped ("the server master is kept"), so a photo the user
// deleted stayed on the server.
//
// It also clears the downloaded flag: a localID that was once a saved
// server copy and is now enqueued from a real local file is an uploaded
// item again, so IsDownloadedCopy must read false (otherwise the system
// trash path would keep skipping its delete event).
//
// For the same reason it forgets an accepted server removal of localID (see
// forgetRemoval), so a later delete of the item is reported again.
func (q *Queue) RecordLocalMediaWithBaseline(localID, nodeUUID, blake3Hash, lifecycleState string, sizeBytes, modifiedUnix int64) error {
	q.mu.Lock()
	defer q.mu.Unlock()

	now := nowUnix()
	query := `
	INSERT INTO local_media_state (
		local_id, node_uuid, blake3_hash, lifecycle_state, is_offloaded,
		created_at_unix, updated_at_unix, size_bytes, modified_unix, server_id
	) VALUES (?1, ?2, ?3, ?4, 0, ?5, ?6, ?7, ?8, CASE WHEN ?2 != '' THEN ` + currentServerIDSQL + ` ELSE '' END)
	ON CONFLICT(local_id) DO UPDATE SET
		server_state = CASE WHEN node_uuid = excluded.node_uuid THEN server_state ELSE '' END,
		server_checked_unix = CASE WHEN node_uuid = excluded.node_uuid THEN server_checked_unix ELSE 0 END,
		server_id = CASE WHEN node_uuid = excluded.node_uuid AND server_id != '' THEN server_id ELSE excluded.server_id END,
		deleted_scope = CASE WHEN node_uuid = excluded.node_uuid THEN deleted_scope ELSE '' END,
		node_uuid = excluded.node_uuid,
		blake3_hash = excluded.blake3_hash,
		lifecycle_state = excluded.lifecycle_state,
		is_offloaded = excluded.is_offloaded,
		downloaded = 0,
		local_deleted = 0,
		updated_at_unix = excluded.updated_at_unix,
		size_bytes = excluded.size_bytes,
		modified_unix = excluded.modified_unix
	`
	tx, err := q.db.Begin()
	if err != nil {
		return fmt.Errorf("begin record local media failed: %w", err)
	}
	defer func() { _ = tx.Rollback() }()
	if _, err := tx.Exec(query, localID, nodeUUID, blake3Hash, lifecycleState, now, now, sizeBytes, modifiedUnix); err != nil {
		return err
	}
	if err := forgetRemoval(tx, localID, now); err != nil {
		return err
	}
	return tx.Commit()
}

// SetMediaOffloaded flags a local media asset as offloaded (safe local delete).
// Clearing the flag (a reclaim that failed and was reverted) also clears
// local_deleted: the item is still on the phone.
func (q *Queue) SetMediaOffloaded(localID string, isOffloaded bool) error {
	q.mu.Lock()
	defer q.mu.Unlock()

	now := nowUnix()
	offloadedInt := 0
	if isOffloaded {
		offloadedInt = 1
	}

	query := `
	INSERT INTO local_media_state (
		local_id, node_uuid, blake3_hash, lifecycle_state, is_offloaded,
		created_at_unix, updated_at_unix
	) VALUES (?, '', '', 'ARCHIVED', ?, ?, ?)
	ON CONFLICT(local_id) DO UPDATE SET
		is_offloaded = excluded.is_offloaded,
		local_deleted = CASE WHEN excluded.is_offloaded = 0 THEN 0 ELSE local_deleted END,
		updated_at_unix = excluded.updated_at_unix
	`
	_, err := q.db.Exec(query, localID, offloadedInt, now, now)
	return err
}

// IsMediaOffloaded returns true if a local asset deletion was an intentional offload.
func (q *Queue) IsMediaOffloaded(localID string) (bool, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()

	var offloadedInt int
	err := q.db.QueryRow(`SELECT is_offloaded FROM local_media_state WHERE local_id = ?`, localID).Scan(&offloadedInt)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return false, nil
		}
		return false, fmt.Errorf("query local media state failed: %w", err)
	}
	return offloadedInt == 1, nil
}

// GetMediaByLocalID retrieves local media state by local ID.
func (q *Queue) GetMediaByLocalID(localID string) (*LocalMediaState, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()

	var item LocalMediaState
	var isOffloadedInt int
	query := `SELECT local_id, node_uuid, blake3_hash, lifecycle_state, is_offloaded, created_at_unix, updated_at_unix, size_bytes, modified_unix FROM local_media_state WHERE local_id = ?`
	err := q.db.QueryRow(query, localID).Scan(
		&item.LocalID, &item.NodeUUID, &item.Blake3Hash, &item.LifecycleState, &isOffloadedInt,
		&item.CreatedAtUnix, &item.UpdatedAtUnix, &item.SizeBytes, &item.ModifiedUnix,
	)
	if err != nil {
		return nil, err
	}
	item.IsOffloaded = (isOffloadedInt == 1)
	return &item, nil
}

// GetMediaByNodeUUID returns one local media row recorded for nodeUUID
// (the earliest), or sql.ErrNoRows when this device has none.
func (q *Queue) GetMediaByNodeUUID(nodeUUID string) (*LocalMediaState, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()

	var item LocalMediaState
	var isOffloadedInt int
	query := `SELECT local_id, node_uuid, blake3_hash, lifecycle_state, is_offloaded, created_at_unix, updated_at_unix, size_bytes, modified_unix
	FROM local_media_state WHERE node_uuid = ? ORDER BY created_at_unix ASC, local_id ASC LIMIT 1`
	err := q.db.QueryRow(query, nodeUUID).Scan(
		&item.LocalID, &item.NodeUUID, &item.Blake3Hash, &item.LifecycleState, &isOffloadedInt,
		&item.CreatedAtUnix, &item.UpdatedAtUnix, &item.SizeBytes, &item.ModifiedUnix,
	)
	if err != nil {
		return nil, err
	}
	item.IsOffloaded = (isOffloadedInt == 1)
	return &item, nil
}

// IsNodeOffloaded reports whether any local media row mapped to nodeUUID
// was reclaimed (offloaded). Several local items can share one server node
// (duplicate content), and if any of them was reclaimed the server master
// is the only remaining copy of that content.
func (q *Queue) IsNodeOffloaded(nodeUUID string) (bool, error) {
	if nodeUUID == "" {
		return false, nil
	}
	q.mu.RLock()
	defer q.mu.RUnlock()

	var exists int
	err := q.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM local_media_state WHERE node_uuid = ? AND is_offloaded = 1)`, nodeUUID).Scan(&exists)
	if err != nil {
		return false, fmt.Errorf("query offloaded state for node failed: %w", err)
	}
	return exists == 1, nil
}

// SetMediaLocalDeleted records that localID's delete event eventID has been
// acted on. It records nothing and returns false when the event is gone,
// because the item was restored after the event was claimed. Enqueueing the
// item again (RecordLocalMediaWithBaseline), reverting its offload flag
// (SetMediaOffloaded false) or restoring it (MarkMediaRestored) clears it.
//
// hidScope is the scope of a delete about to be sent that hides the server
// node, "" for any other outcome. "" keeps an earlier scope: a later delete
// that only keeps the node does not undo the one that hid it.
func (q *Queue) SetMediaLocalDeleted(localID string, eventID int64, hidScope string) (bool, error) {
	q.mu.Lock()
	defer q.mu.Unlock()

	var exists int
	if err := q.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM event_queue WHERE id = ?)`, eventID).Scan(&exists); err != nil {
		return false, err
	}
	if exists == 0 {
		return false, nil
	}
	_, err := q.db.Exec(`UPDATE local_media_state SET local_deleted = 1,
		deleted_scope = COALESCE(NULLIF(?, ''), deleted_scope), updated_at_unix = ? WHERE local_id = ?`,
		hidScope, nowUnix(), localID)
	return err == nil, err
}

// HasOtherLiveMediaOnNode reports whether an item other than localID still
// relies on nodeUUID as its backup: not reclaimed, not a saved server copy and
// not deleted. A row with the same content that has no node yet counts too,
// even when its own upload has failed for good: the node is then the only
// server copy of that content, so it is kept although deleting that row later
// sends nothing either.
func (q *Queue) HasOtherLiveMediaOnNode(localID, nodeUUID string) (bool, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()

	var exists int
	err := q.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM local_media_state
		WHERE local_id != ?1
		  AND (node_uuid = ?2 OR (node_uuid = '' AND blake3_hash != ''
		       AND blake3_hash = (SELECT blake3_hash FROM local_media_state WHERE local_id = ?1)))
		  AND is_offloaded = 0 AND downloaded = 0 AND local_deleted = 0)`, localID, nodeUUID).Scan(&exists)
	if err != nil {
		return false, fmt.Errorf("query other media for node failed: %w", err)
	}
	return exists == 1, nil
}

// UpdateLocalMediaNodeUUID updates local media state with the server node UUID.
func (q *Queue) UpdateLocalMediaNodeUUID(blake3Hash, nodeUUID string) error {
	q.mu.Lock()
	defer q.mu.Unlock()

	now := nowUnix()
	// A different node means the stored server state described another
	// node: clear it so the item is checked afresh.
	query := `UPDATE local_media_state SET
		server_state = CASE WHEN node_uuid = ? THEN server_state ELSE '' END,
		server_checked_unix = CASE WHEN node_uuid = ? THEN server_checked_unix ELSE 0 END,
		node_uuid = ?, server_id = ` + currentServerIDSQL + `, updated_at_unix = ? WHERE blake3_hash = ?`
	_, err := q.db.Exec(query, nodeUUID, nodeUUID, nodeUUID, now, blake3Hash)
	return err
}

// RequestReupload records that the user confirmed uploading localID again
// although the server trashed it, and clears its server state. The next
// enqueue of localID consumes the request (ConsumeReupload).
func (q *Queue) RequestReupload(localID string) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	// A legacy "<id>/edit" request also covers the versioned "<id>/edit/<hash>"
	// rows: an edit recorded only under a versioned row has no legacy row, and
	// the re-staged edit is enqueued under the legacy id.
	where, args := reuploadWhere(localID)
	_, err := q.db.Exec(`UPDATE local_media_state SET reupload_requested = 1, server_state = '', server_checked_unix = 0, updated_at_unix = ? WHERE `+where,
		append([]any{nowUnix()}, args...)...)
	return err
}

// reuploadWhere returns the WHERE clause (and args) selecting localID's row,
// plus its "<localID>/<hash>" rows when localID is a legacy "<id>/edit" id.
// Ordinary ids keep the exact primary-key lookup; the versioned rows are a
// primary-key range ("/" is followed by "0"), so neither path scans the table.
func reuploadWhere(localID string) (string, []any) {
	if strings.HasSuffix(localID, "/edit") {
		return `(local_id = ? OR (local_id > ? AND local_id < ?))`, []any{localID, localID + "/", localID + "0"}
	}
	return `local_id = ?`, []any{localID}
}

// ConsumeReupload reports whether a reupload was requested for localID and
// clears the request.
func (q *Queue) ConsumeReupload(localID string) (bool, error) {
	q.mu.Lock()
	defer q.mu.Unlock()
	where, args := reuploadWhere(localID)
	res, err := q.db.Exec(`UPDATE local_media_state SET reupload_requested = 0 WHERE `+where+` AND reupload_requested = 1`, args...)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n > 0, err
}

// GetMediaStatus returns the status of a media asset identified by localID or localPath.
// Returns one of: "OFFLOADED", "COMPLETED", "IN_PROGRESS", "PENDING", "FAILED", or "NOT_ENQUEUED".
func (q *Queue) GetMediaStatus(localID string) (string, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()

	if localID == "" {
		return "NOT_ENQUEUED", nil
	}

	// 1. Check local_media_state
	var nodeUUID string
	var isOffloadedInt int
	var otherServer bool
	err := q.db.QueryRow(`SELECT node_uuid, is_offloaded, `+otherServerSQL+` FROM local_media_state WHERE local_id = ?`, localID).Scan(&nodeUUID, &isOffloadedInt, &otherServer)
	if err == nil {
		if isOffloadedInt == 1 {
			return "OFFLOADED", nil
		}
		if nodeUUID != "" && !otherServer {
			return "COMPLETED", nil
		}
	} else if !errors.Is(err, sql.ErrNoRows) {
		return "NOT_ENQUEUED", fmt.Errorf("query local media state failed: %w", err)
	}

	// 2. Check upload_queue using source_path_hash, local_path, or blake3_hash from local_media_state
	h := sha256.Sum256([]byte(localID))
	srcPathHash := hex.EncodeToString(h[:])

	var statusStr string
	query := `
	SELECT status FROM upload_queue
	WHERE (source_path_hash = ?
	   OR local_path = ?
	   OR blake3_hash = (SELECT blake3_hash FROM local_media_state WHERE local_id = ?))
	  AND NOT (status = 'COMPLETED' AND ` + otherServerSQL + `)
	ORDER BY id DESC LIMIT 1
	`
	err = q.db.QueryRow(query, srcPathHash, localID, localID).Scan(&statusStr)
	if err == nil {
		switch UploadStatus(statusStr) {
		case UploadCompleted:
			return "COMPLETED", nil
		case UploadInProgress:
			return "IN_PROGRESS", nil
		case UploadPending:
			return "PENDING", nil
		case UploadFailed:
			return "FAILED", nil
		}
	} else if !errors.Is(err, sql.ErrNoRows) {
		return "NOT_ENQUEUED", fmt.Errorf("query upload queue failed: %w", err)
	}

	return "NOT_ENQUEUED", nil
}

// GetAllMediaStatuses returns a map of localID/localPath/srcPathHash/blake3Hash -> status
// ("COMPLETED", "PENDING", "IN_PROGRESS", "FAILED", "OFFLOADED") for all items in local_media_state and upload_queue.
//
// A failed upload_queue read is an error, not a partial map: the
// upload_queue rows carry the local_path keys a shell looks a staged copy
// up by, so a map without them makes every staged copy look unreferenced,
// and a shell that reaps unreferenced copies then deletes the only copy of
// a pending upload. That holds for a read that stops half-way too: a
// result set that ends early (an unreadable page, a row the driver
// cannot decode) loses the same keys as a query that never ran, so the
// iteration is checked as well. A failed local_media_state read only
// costs the per-item keys, so it stays best effort.
//
// An item that completed on another server than the current one reads as not
// uploaded. Its local_path key is kept, as NOT_ENQUEUED: a staged copy under
// it was delivered, and a shell may reap it as unreferenced.
//
// The target filename is never a key: camera names repeat, so it would
// report a photo as backed up because another one of the same name is.
func (q *Queue) GetAllMediaStatuses() (map[string]string, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()

	result := make(map[string]string)

	// 1. Query upload_queue for all upload items
	rows, err := q.db.Query(`SELECT source_path_hash, local_path, blake3_hash, status, ` + otherServerSQL + ` FROM upload_queue ORDER BY id ASC`)
	if err != nil {
		return nil, fmt.Errorf("query upload queue failed: %w", err)
	}
	for rows.Next() {
		var srcHash, localPath, blake3Hash, statusStr string
		var otherServer bool
		if err := rows.Scan(&srcHash, &localPath, &blake3Hash, &statusStr, &otherServer); err != nil {
			rows.Close()
			return nil, fmt.Errorf("read upload queue failed: %w", err)
		}
		st := "NOT_ENQUEUED"
		switch UploadStatus(statusStr) {
		case UploadCompleted:
			st = "COMPLETED"
		case UploadInProgress:
			st = "IN_PROGRESS"
		case UploadPending:
			st = "PENDING"
		case UploadFailed:
			st = "FAILED"
		}
		// A completion on another server does not count, under any key:
		// the Android Gallery reads the local_path key too, where it is the
		// MediaStore path. It does not hide another row's unfinished upload.
		elsewhere := otherServer && st == "COMPLETED"
		if elsewhere {
			st = "NOT_ENQUEUED"
		}
		for _, key := range []string{localPath, srcHash, blake3Hash} {
			if key == "" {
				continue
			}
			if prev, ok := result[key]; elsewhere && ok && prev != "COMPLETED" {
				continue
			}
			result[key] = st
		}
	}
	// A result set that stops before its last row (an unreadable page, a
	// cancelled statement) loses the local_path keys of the rows it never
	// reached: the same hole as a dropped table, so it fails the read.
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, fmt.Errorf("read upload queue failed: %w", err)
	}
	rows.Close()

	// 2. Query local_media_state
	rowsState, err := q.db.Query(`SELECT local_id, node_uuid, blake3_hash, is_offloaded, ` + otherServerSQL + ` FROM local_media_state`)
	if err == nil {
		for rowsState.Next() {
			var localID, nodeUUID, blake3Hash string
			var isOffloadedInt int
			var otherServer bool
			if err := rowsState.Scan(&localID, &nodeUUID, &blake3Hash, &isOffloadedInt, &otherServer); err == nil && localID != "" {
				h := sha256.Sum256([]byte(localID))
				srcHash := hex.EncodeToString(h[:])

				if isOffloadedInt == 1 {
					result[localID] = "OFFLOADED"
					result[srcHash] = "OFFLOADED"
				} else if nodeUUID != "" && !otherServer {
					result[localID] = "COMPLETED"
					result[srcHash] = "COMPLETED"
				} else {
					if st, exists := result[srcHash]; exists && st != "NOT_ENQUEUED" {
						result[localID] = st
					} else if st, exists := result[blake3Hash]; exists && st != "NOT_ENQUEUED" {
						result[localID] = st
					} else if st, exists := result[localID]; exists && st != "NOT_ENQUEUED" {
						result[localID] = st
					}
				}
			}
		}
		rowsState.Close()
	}

	return result, nil
}

// GetServerAssets returns all server-backed media assets recorded in queue.db
// (status COMPLETED or non-empty node_uuid / is_offloaded). Merges local_media_state
// and upload_queue entries on blake3_hash / node_uuid so each server asset yields
// a single deduplicated row with its content URI / local ID intact.
func (q *Queue) GetServerAssets() ([]ServerAssetRow, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()

	itemsMap := make(map[string]*ServerAssetRow)
	var orderedKeys []string

	// 1. Query local_media_state for assets with a node_uuid or offloaded flag
	rowsState, err := q.db.Query(`
	SELECT local_id, node_uuid, blake3_hash, lifecycle_state, is_offloaded, size_bytes, created_at_unix, modified_unix
	FROM local_media_state
	WHERE is_offloaded = 1 OR (node_uuid != '' AND NOT ` + otherServerSQL + `)
	ORDER BY modified_unix ASC, created_at_unix ASC
	`)
	if err != nil {
		return nil, fmt.Errorf("query local media state for server assets failed: %w", err)
	}
	for rowsState.Next() {
		var localID, nodeUUID, blake3Hash, lifecycleState string
		var isOffloadedInt int
		var sizeBytes, createdAtUnix, modifiedUnix int64
		if err := rowsState.Scan(&localID, &nodeUUID, &blake3Hash, &lifecycleState, &isOffloadedInt, &sizeBytes, &createdAtUnix, &modifiedUnix); err != nil {
			rowsState.Close()
			return nil, fmt.Errorf("read local media state server assets failed: %w", err)
		}
		key := blake3Hash
		if key == "" {
			key = nodeUUID
		}
		if key == "" {
			key = localID
		}
		if key != "" {
			capturedAt := modifiedUnix
			if capturedAt <= 0 {
				capturedAt = createdAtUnix
			}
			if _, exists := itemsMap[key]; !exists {
				orderedKeys = append(orderedKeys, key)
			}
			itemsMap[key] = &ServerAssetRow{
				LocalID:        localID,
				NodeUUID:       nodeUUID,
				Blake3Hash:     blake3Hash,
				Filename:       localID,
				SizeBytes:      sizeBytes,
				CapturedAtUnix: capturedAt,
				IsOffloaded:    isOffloadedInt == 1,
				LifecycleState: lifecycleState,
			}
		}
	}
	if err := rowsState.Err(); err != nil {
		rowsState.Close()
		return nil, fmt.Errorf("read local media state server assets failed: %w", err)
	}
	rowsState.Close()

	// 2. Query upload_queue for completed or node-associated upload items and merge
	rowsUpload, err := q.db.Query(`
	SELECT local_path, node_uuid, blake3_hash, target_filename, size_bytes, captured_at_unix, status
	FROM upload_queue
	WHERE (status = 'COMPLETED' OR node_uuid != '') AND NOT ` + otherServerSQL + `
	ORDER BY captured_at_unix ASC, id ASC
	`)
	if err != nil {
		return nil, fmt.Errorf("query upload queue for server assets failed: %w", err)
	}
	for rowsUpload.Next() {
		var localPath, nodeUUID, blake3Hash, filename, statusStr string
		var sizeBytes, capturedAtUnix int64
		if err := rowsUpload.Scan(&localPath, &nodeUUID, &blake3Hash, &filename, &sizeBytes, &capturedAtUnix, &statusStr); err != nil {
			rowsUpload.Close()
			return nil, fmt.Errorf("read upload queue server assets failed: %w", err)
		}
		key := blake3Hash
		if key == "" {
			key = nodeUUID
		}
		if key == "" {
			key = localPath
		}
		if key != "" {
			item, exists := itemsMap[key]
			if !exists {
				orderedKeys = append(orderedKeys, key)
				item = &ServerAssetRow{
					LocalID:        localPath,
					NodeUUID:       nodeUUID,
					Blake3Hash:     blake3Hash,
					Filename:       filename,
					SizeBytes:      sizeBytes,
					CapturedAtUnix: capturedAtUnix,
					IsOffloaded:    false,
					LifecycleState: "ACTIVE",
				}
				itemsMap[key] = item
			} else {
				if nodeUUID != "" {
					item.NodeUUID = nodeUUID
				}
				if blake3Hash != "" && item.Blake3Hash == "" {
					item.Blake3Hash = blake3Hash
				}
				if filename != "" {
					item.Filename = filename
				}
				if sizeBytes > 0 && item.SizeBytes == 0 {
					item.SizeBytes = sizeBytes
				}
				if capturedAtUnix > 0 && item.CapturedAtUnix == 0 {
					item.CapturedAtUnix = capturedAtUnix
				}
				if strings.HasPrefix(localPath, "content://") && (item.LocalID == "" || !strings.HasPrefix(item.LocalID, "content://")) {
					item.LocalID = localPath
				}
			}
		}
	}
	if err := rowsUpload.Err(); err != nil {
		rowsUpload.Close()
		return nil, fmt.Errorf("read upload queue server assets failed: %w", err)
	}
	rowsUpload.Close()

	out := make([]ServerAssetRow, 0, len(orderedKeys))
	for _, key := range orderedKeys {
		if item, ok := itemsMap[key]; ok {
			out = append(out, *item)
		}
	}
	return out, nil
}

// LocalHashState is what this device knows about a local media row that
// carries a BLAKE3 hash.
type LocalHashState struct {
	LocalID     string
	IsOffloaded bool
}

// LocalStateByBlake3 maps each non-empty BLAKE3 hash in local_media_state to
// the row that holds it. Where several rows share a hash, a row that is not
// offloaded wins (a copy is still on the device), then the lowest local_id,
// so the answer does not depend on row order.
func (q *Queue) LocalStateByBlake3() (map[string]LocalHashState, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()

	rows, err := q.db.Query(`
	SELECT local_id, blake3_hash, is_offloaded
	FROM local_media_state
	WHERE blake3_hash != ''
	ORDER BY is_offloaded ASC, local_id ASC
	`)
	if err != nil {
		return nil, fmt.Errorf("query local media by hash failed: %w", err)
	}
	defer rows.Close()
	out := make(map[string]LocalHashState)
	for rows.Next() {
		var localID, hash string
		var offloaded int
		if err := rows.Scan(&localID, &hash, &offloaded); err != nil {
			return nil, fmt.Errorf("read local media by hash failed: %w", err)
		}
		if _, ok := out[hash]; !ok {
			out[hash] = LocalHashState{LocalID: localID, IsOffloaded: offloaded == 1}
		}
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("read local media by hash failed: %w", err)
	}
	return out, nil
}

// ErrDownloadedRecordConflict: RecordDownloadedMedia found a row for the
// local ID that is not a downloaded copy of the same node and content, so it
// refuses to turn an uploaded item (or another asset) into a downloaded one.
var ErrDownloadedRecordConflict = errors.New("local id already recorded for other content")

// RecordDownloadedMedia records a copy the user saved from the server back
// onto the phone: a local_media_state row for localID with the server node
// and its BLAKE3, lifecycle ACTIVE, is_offloaded = 0 and downloaded = 1, plus
// the reclaim baseline of the saved file. GetAllMediaStatuses then reports
// the item COMPLETED (node set, not offloaded), so the shells' intake never
// uploads it again. It creates no upload_queue row and queues no event, and
// never sets is_offloaded. Recording the same localID again (node and hash
// unchanged) updates only the baseline; a row for the localID that is not a
// downloaded copy of the same node and hash is ErrDownloadedRecordConflict.
func (q *Queue) RecordDownloadedMedia(localID, nodeUUID, blake3Hash string, sizeBytes, modifiedUnix int64) error {
	q.mu.Lock()
	defer q.mu.Unlock()

	now := nowUnix()
	var curNode, curHash string
	var downloaded int
	err := q.db.QueryRow(`SELECT node_uuid, blake3_hash, downloaded FROM local_media_state WHERE local_id = ?`, localID).
		Scan(&curNode, &curHash, &downloaded)
	switch {
	case errors.Is(err, sql.ErrNoRows):
		_, err = q.db.Exec(`
		INSERT INTO local_media_state (
			local_id, node_uuid, blake3_hash, lifecycle_state, is_offloaded, downloaded,
			created_at_unix, updated_at_unix, size_bytes, modified_unix, server_id
		) VALUES (?, ?, ?, 'ACTIVE', 0, 1, ?, ?, ?, ?, `+currentServerIDSQL+`)`,
			localID, nodeUUID, blake3Hash, now, now, sizeBytes, modifiedUnix)
		return err
	case err != nil:
		return err
	}
	if downloaded != 1 || curNode != nodeUUID || !strings.EqualFold(curHash, blake3Hash) {
		return ErrDownloadedRecordConflict
	}
	_, err = q.db.Exec(`
	UPDATE local_media_state
	SET size_bytes = ?, modified_unix = ?, updated_at_unix = ?
	WHERE local_id = ? AND downloaded = 1`, sizeBytes, modifiedUnix, now, localID)
	return err
}

// IsDownloadedCopy reports whether localID's row was recorded by
// RecordDownloadedMedia. An unknown localID is false.
func (q *Queue) IsDownloadedCopy(localID string) (bool, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()

	var downloaded int
	err := q.db.QueryRow(`SELECT downloaded FROM local_media_state WHERE local_id = ?`, localID).Scan(&downloaded)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return downloaded == 1, nil
}

// ForgetDownloadedMedia deletes localID's local_media_state row, only when it
// is a downloaded copy; any other row (an uploaded item) is left untouched.
func (q *Queue) ForgetDownloadedMedia(localID string) error {
	q.mu.Lock()
	defer q.mu.Unlock()

	_, err := q.db.Exec(`DELETE FROM local_media_state WHERE local_id = ? AND downloaded = 1`, localID)
	return err
}

// Server states recorded in local_media_state.server_state.
const (
	ServerStateLive    = "live"
	ServerStateTrashed = "trashed"
	ServerStateMissing = "missing"
)

// ListNodesForServerRefresh returns up to limit distinct node UUIDs of
// uploaded items (a node_uuid is set, the local copy is not a saved server
// download), the least recently checked first. Never-checked rows come first.
// Nodes recorded on another server than the current one are left out.
func (q *Queue) ListNodesForServerRefresh(limit int) ([]string, error) {
	if limit <= 0 {
		return nil, nil
	}
	q.mu.RLock()
	defer q.mu.RUnlock()

	rows, err := q.db.Query(`
	SELECT node_uuid FROM local_media_state
	WHERE node_uuid != '' AND downloaded = 0 AND NOT `+otherServerSQL+`
	GROUP BY node_uuid
	ORDER BY MIN(server_checked_unix) ASC, node_uuid ASC
	LIMIT ?`, limit)
	if err != nil {
		return nil, fmt.Errorf("query nodes for server refresh failed: %w", err)
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var n string
		if err := rows.Scan(&n); err != nil {
			return nil, fmt.Errorf("read nodes for server refresh failed: %w", err)
		}
		out = append(out, n)
	}
	return out, rows.Err()
}

// SetServerStateByNode records state (one of the ServerState* values) for
// every local row of nodeUUID and stamps the check time.
func (q *Queue) SetServerStateByNode(nodeUUID, state string) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	_, err := q.db.Exec(`UPDATE local_media_state SET server_state = ?, server_checked_unix = ? WHERE node_uuid = ?`,
		state, nowUnix(), nodeUUID)
	return err
}

// GetServerStates returns localID -> server_state for every row that has
// been checked (server_state != ”).
func (q *Queue) GetServerStates() (map[string]string, error) {
	q.mu.RLock()
	defer q.mu.RUnlock()
	rows, err := q.db.Query(`SELECT local_id, server_state FROM local_media_state WHERE server_state != '' AND NOT ` + otherServerSQL)
	if err != nil {
		return nil, fmt.Errorf("query server states failed: %w", err)
	}
	defer rows.Close()
	out := make(map[string]string)
	for rows.Next() {
		var id, st string
		if err := rows.Scan(&id, &st); err != nil {
			return nil, fmt.Errorf("read server states failed: %w", err)
		}
		out[id] = st
	}
	return out, rows.Err()
}
