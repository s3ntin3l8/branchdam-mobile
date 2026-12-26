package queue

import (
	"context"
	"database/sql"
	"errors"
	"path/filepath"
	"strings"
	"testing"
)

// assertTelemetryUsesHashIndex fails unless both size lookups of the
// telemetry query search upload_queue by the non-unique blake3_hash index.
func assertTelemetryUsesHashIndex(t *testing.T, q *Queue) {
	t.Helper()
	rows, err := q.db.Query(`EXPLAIN QUERY PLAN ` + telemetryMediaSQL)
	if err != nil {
		t.Fatalf("explain: %v", err)
	}
	defer rows.Close()
	var plan []string
	indexed := 0
	for rows.Next() {
		var id, parent, unused int
		var detail string
		if err := rows.Scan(&id, &parent, &unused, &detail); err != nil {
			t.Fatalf("scan plan: %v", err)
		}
		plan = append(plan, detail)
		if strings.HasPrefix(detail, "SEARCH u USING INDEX idx_upload_queue_blake3_hash ") {
			indexed++
		}
	}
	if err := rows.Err(); err != nil {
		t.Fatalf("plan rows: %v", err)
	}
	if indexed != 2 {
		t.Fatalf("subqueries using the hash index = %d, want 2; plan: %q", indexed, plan)
	}
	_ = rows.Close()

	var unique int
	if err := q.db.QueryRow(`SELECT "unique" FROM pragma_index_list('upload_queue')
		WHERE name = 'idx_upload_queue_blake3_hash'`).Scan(&unique); err != nil {
		t.Fatalf("index_list: %v", err)
	}
	if unique != 0 {
		t.Fatal("hash index is UNIQUE; duplicate hashes must stay allowed")
	}
}

func TestTelemetryStats_UsesHashIndex(t *testing.T) {
	assertTelemetryUsesHashIndex(t, newTestQueue(t))
}

// A database created before the index gains it on open, although it already
// holds rows with the same hash.
func TestOpen_AddsHashIndexToExistingDatabase(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "old.db")
	old, err := sql.Open("sqlite", "file:"+dbPath)
	if err != nil {
		t.Fatalf("sql.Open: %v", err)
	}
	if _, err := old.Exec(`
	CREATE TABLE upload_queue (
	    id INTEGER PRIMARY KEY AUTOINCREMENT,
	    local_path TEXT NOT NULL, target_filename TEXT NOT NULL,
	    target_dir TEXT NOT NULL DEFAULT '', fast_hash TEXT NOT NULL DEFAULT '',
	    blake3_hash TEXT NOT NULL DEFAULT '', camera_model TEXT NOT NULL DEFAULT '',
	    size_bytes INTEGER NOT NULL DEFAULT 0, captured_at_unix INTEGER NOT NULL DEFAULT 0,
	    status TEXT NOT NULL DEFAULT 'PENDING', retry_count INTEGER NOT NULL DEFAULT 0,
	    last_attempt_unix INTEGER NOT NULL DEFAULT 0, error_msg TEXT NOT NULL DEFAULT '',
	    node_uuid TEXT NOT NULL DEFAULT '', created_at_unix INTEGER NOT NULL,
	    updated_at_unix INTEGER NOT NULL);
	INSERT INTO upload_queue (local_path, target_filename, blake3_hash, size_bytes, status, created_at_unix, updated_at_unix)
	VALUES ('/a', 'a.jpg', 'b3-dup', 42, 'COMPLETED', 1, 1), ('/b', 'b.jpg', 'b3-dup', 42, 'COMPLETED', 1, 1);`); err != nil {
		t.Fatalf("create old schema: %v", err)
	}
	_ = old.Close()

	q, err := Open(dbPath)
	if err != nil {
		t.Fatalf("Open old db: %v", err)
	}
	t.Cleanup(func() { _ = q.Close() })
	assertTelemetryUsesHashIndex(t, q)
}

func TestTelemetryStats_HonoursContext(t *testing.T) {
	q := newTestQueue(t)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := q.TelemetryStats(ctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("TelemetryStats error = %v, want context.Canceled", err)
	}
}
