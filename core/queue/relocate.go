package queue

import (
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// MissingFileErrorPrefix starts the error_msg of an upload attempt that
// failed because the file at local_path could not be found.
// RerootStagedUploads resets the FAILED rows that carry it.
const MissingFileErrorPrefix = "file stat failed: "

// RepointPendingUpload points the PENDING upload row id at another copy of
// the same bytes, for a row whose stored file is gone. The attempts used on
// the old path are forgotten, and the item of the new copy (sourcePathHash)
// becomes the row's owner (see UpdateUploadContent). A row in any other
// state, IN_PROGRESS in particular, is left alone.
func (q *Queue) RepointPendingUpload(id int64, localPath, sourcePathHash string, sizeBytes, mtimeUnixNano int64) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	_, err := q.db.Exec(`UPDATE upload_queue SET local_path = ?, source_path_hash = ?, size_bytes = ?, mtime_unix_nano = ?,
		retry_count = 0, last_attempt_unix = 0, error_msg = '', updated_at_unix = ?
		WHERE id = ? AND status = 'PENDING'`, localPath, sourcePathHash, sizeBytes, mtimeUnixNano, nowUnix(), id)
	if err != nil {
		return fmt.Errorf("repoint upload %d: %w", id, err)
	}
	return nil
}

// RerootStagedUploads rewrites the stored paths of staged copies after the
// directory holding them moved (the iOS app container path changes across
// app updates). roots maps a staging directory's name (e.g. "staged_media")
// to its current absolute path. A row that is not IN_PROGRESS, whose stored
// path no longer names a file and contains /<name>/, is pointed at the same
// relative path under the current root if a file exists there; a row that
// FAILED only because the file was missing is also reset to PENDING.
//
// size_bytes and mtime_unix_nano keep describing the bytes that were hashed:
// a moved file matches them, and one that does not is re-hashed before it is
// sent. It returns the number of rows repointed.
func (q *Queue) RerootStagedUploads(roots map[string]string) (int64, error) {
	q.mu.Lock()
	defer q.mu.Unlock()

	tx, err := q.db.Begin()
	if err != nil {
		return 0, fmt.Errorf("begin reroot staged uploads: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	moves, err := stagedMoves(tx, roots)
	if err != nil {
		return 0, err
	}
	now := nowUnix()
	for id, path := range moves {
		if _, err := tx.Exec(`UPDATE upload_queue SET local_path = ?, updated_at_unix = ? WHERE id = ?`, path, now, id); err != nil {
			return 0, fmt.Errorf("reroot upload %d: %w", id, err)
		}
		if _, err := tx.Exec(`UPDATE upload_queue SET status = 'PENDING', retry_count = 0, last_attempt_unix = 0, error_msg = ''
			WHERE id = ? AND status = 'FAILED' AND instr(error_msg, ?) = 1`, id, MissingFileErrorPrefix); err != nil {
			return 0, fmt.Errorf("reset rerooted upload %d: %w", id, err)
		}
	}
	if err := tx.Commit(); err != nil {
		return 0, fmt.Errorf("commit reroot staged uploads: %w", err)
	}
	return int64(len(moves)), nil
}

// stagedMoves returns the new path of every upload row RerootStagedUploads
// should repoint, by row id.
func stagedMoves(tx *sql.Tx, roots map[string]string) (map[int64]string, error) {
	rows, err := tx.Query(`SELECT id, local_path FROM upload_queue WHERE status != 'IN_PROGRESS'`)
	if err != nil {
		return nil, fmt.Errorf("list uploads to reroot: %w", err)
	}
	defer func() { _ = rows.Close() }()

	moves := map[int64]string{}
	for rows.Next() {
		var id int64
		var path string
		if err := rows.Scan(&id, &path); err != nil {
			return nil, fmt.Errorf("scan upload to reroot: %w", err)
		}
		if moved, ok := rerootedPath(path, roots); ok {
			moves[id] = moved
		}
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("list uploads to reroot: %w", err)
	}
	return moves, nil
}

// rerootedPath maps path onto the current staging root it belongs under. ok
// is false when path still names a file (a working copy is kept), names no
// staging directory, or has no file under the current root.
func rerootedPath(path string, roots map[string]string) (string, bool) {
	if isRegularFile(path) {
		return "", false
	}
	slashed := filepath.ToSlash(path)
	// The outermost staging directory wins: a card may itself hold a folder
	// named like one.
	at, root, rel := -1, "", ""
	for name, current := range roots {
		marker := "/" + name + "/"
		if i := strings.Index(slashed, marker); current != "" && i >= 0 && (at < 0 || i < at) {
			at, root, rel = i, current, slashed[i+len(marker):]
		}
	}
	if at < 0 {
		return "", false
	}
	fromSlash := filepath.FromSlash(rel)
	if filepath.IsAbs(rel) || filepath.IsAbs(fromSlash) {
		return "", false
	}
	moved := filepath.Join(root, fromSlash)
	relToRoot, err := filepath.Rel(root, moved)
	if err != nil || relToRoot == ".." || strings.HasPrefix(relToRoot, ".."+string(filepath.Separator)) {
		return "", false
	}
	return moved, isRegularFile(moved)
}

func isRegularFile(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.Mode().IsRegular()
}
