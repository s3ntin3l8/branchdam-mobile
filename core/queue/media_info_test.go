package queue

import (
	"path/filepath"
	"testing"
)

func TestMediaInfo(t *testing.T) {
	q, err := Open(filepath.Join(t.TempDir(), "queue.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = q.Close() }()

	if node, name, err := q.MediaInfo("unknown"); err != nil || node != "" || name != "" {
		t.Fatalf("unknown item: %q %q %v", node, name, err)
	}

	now := nowUnix()
	if _, err := q.db.Exec(`INSERT INTO upload_queue (local_path, target_filename, blake3_hash, created_at_unix, updated_at_unix)
		VALUES ('/tmp/a', 'IMG_1.HEIC', 'h1', ?, ?)`, now, now); err != nil {
		t.Fatal(err)
	}
	if _, err := q.db.Exec(`INSERT INTO local_media_state (local_id, node_uuid, blake3_hash, created_at_unix, updated_at_unix)
		VALUES ('a', 'node-1', 'h1', ?, ?), ('nohash', 'node-2', '', ?, ?)`, now, now, now, now); err != nil {
		t.Fatal(err)
	}
	if node, name, err := q.MediaInfo("a"); err != nil || node != "node-1" || name != "IMG_1.HEIC" {
		t.Fatalf("uploaded item: %q %q %v", node, name, err)
	}
	if node, name, err := q.MediaInfo("nohash"); err != nil || node != "node-2" || name != "" {
		t.Fatalf("item without hash: %q %q %v", node, name, err)
	}
}
