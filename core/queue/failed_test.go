package queue

import (
	"path/filepath"
	"testing"
)

// TestOpen_RecoversTransportFailuresOnce: rows an older release failed because
// the server was unreachable are PENDING again after the upgrade, rows the
// server refused stay FAILED, and a later failure is not reset on restart.
func TestOpen_RecoversTransportFailuresOnce(t *testing.T) {
	path := filepath.Join(t.TempDir(), "q.db")
	q, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	uploadMsgs := []string{
		"branchdam client: NETWORK_ERROR: upload transfer failed",
		"branchdam client: NETWORK_ERROR: tus PATCH transfer failed",
		"branchdam client: NETWORK_ERROR: http execute failed",
		"branchdam client: NETWORK_ERROR: upload rejected with status 500",
	}
	var uploads []int64
	for _, msg := range uploadMsgs {
		id, err := q.EnqueueUpload(&UploadItem{LocalPath: "p", TargetFilename: "f", Blake3Hash: msg})
		if err != nil {
			t.Fatal(err)
		}
		if err := q.MarkUploadFailed(id, msg, 1); err != nil {
			t.Fatal(err)
		}
		uploads = append(uploads, id)
	}
	var events []int64
	for _, msg := range []string{
		"branchdam client: NETWORK_ERROR: submit event failed: http execute failed",
		"server rejected event: http 400",
	} {
		if _, err := q.EnqueueEvent("E", "{}"); err != nil {
			t.Fatal(err)
		}
		var id int64
		if err := q.DB().QueryRow(`SELECT MAX(id) FROM event_queue`).Scan(&id); err != nil {
			t.Fatal(err)
		}
		if err := q.MarkEventFailed(id, msg, 1); err != nil {
			t.Fatal(err)
		}
		events = append(events, id)
	}

	reopen := func() {
		t.Helper()
		if err := q.Close(); err != nil {
			t.Fatal(err)
		}
		if q, err = Open(path); err != nil {
			t.Fatal(err)
		}
	}
	counts := func(wantUploads, wantEvents int64) {
		t.Helper()
		u, uerr := q.CountFailedUploads()
		e, eerr := q.CountFailedEvents()
		if uerr != nil || eerr != nil || u != wantUploads || e != wantEvents {
			t.Fatalf("failed uploads/events = %d/%d (%v, %v), want %d/%d", u, e, uerr, eerr, wantUploads, wantEvents)
		}
	}

	// A database from an older release has no user_version.
	if _, err := q.DB().Exec(`PRAGMA user_version = 0`); err != nil {
		t.Fatal(err)
	}
	reopen()
	t.Cleanup(func() { _ = q.Close() })
	counts(1, 1)
	for _, id := range uploads[:3] {
		row, err := q.GetUploadItem(id)
		if err != nil || row.Status != UploadPending || row.RetryCount != 0 || row.ErrorMsg != "" {
			t.Fatalf("upload %d = %+v, %v; want a fresh PENDING row", id, row, err)
		}
	}
	if ev, err := q.GetEvent(events[0]); err != nil || ev.Status != EventPending || ev.RetryCount != 0 {
		t.Fatalf("event = %+v, %v; want PENDING/0", ev, err)
	}

	if err := q.MarkUploadFailed(uploads[0], uploadMsgs[0], 1); err != nil {
		t.Fatal(err)
	}
	reopen()
	counts(2, 1)
}
