package queue

import (
	"database/sql"
	"database/sql/driver"
	"errors"
	"path/filepath"
	"testing"
)

func newTestQueue(t *testing.T) *Queue {
	t.Helper()
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "test_queue.db")
	q, err := Open(dbPath)
	if err != nil {
		t.Fatalf("failed to open test queue: %v", err)
	}
	t.Cleanup(func() {
		_ = q.Close()
	})
	return q
}

func TestPendingImportRunsAreScopedByServerAndAgent(t *testing.T) {
	q := newTestQueue(t)
	runs := []struct {
		serverURL string
		agentID   string
		runID     string
		report    string
	}{
		{"https://first.example", "agent-1", "run-1", `{"state":"running","filesTotal":1}`},
		{"https://second.example", "agent-1", "run-2", `{"state":"running","filesTotal":2}`},
		{"https://first.example", "agent-2", "run-3", `{"state":"running","filesTotal":3}`},
	}

	for _, run := range runs {
		runID, report, err := q.PendingImportRun(run.serverURL, run.agentID)
		if err != nil || runID != "" || report != nil {
			t.Fatalf("PendingImportRun(%q, %q) = (%q, %q, %v), want no report", run.serverURL, run.agentID, runID, report, err)
		}
		if err := q.SaveImportRun(run.serverURL, run.agentID, run.runID, []byte(run.report)); err != nil {
			t.Fatalf("SaveImportRun(%q, %q) failed: %v", run.serverURL, run.agentID, err)
		}
	}

	for _, run := range runs {
		runID, report, err := q.PendingImportRun(run.serverURL, run.agentID)
		if err != nil || runID != run.runID || string(report) != run.report {
			t.Errorf("PendingImportRun(%q, %q) = (%q, %q, %v), want (%q, %q, nil)", run.serverURL, run.agentID, runID, report, err, run.runID, run.report)
		}
	}
}

func TestUploadQueueLifecycle(t *testing.T) {
	q := newTestQueue(t)

	item := &UploadItem{
		LocalPath:      "/sdcard/DCIM/Camera/PXL_001.dng",
		TargetFilename: "PXL_001.dng",
		FastHash:       "0123456789abcdef",
		Blake3Hash:     "b3f1c4d9e2a7568013c9a4d2e8f7b1063c5a9d7e2f4b8016938ac1d4e7f2b09a// pragma: allowlist secret",
		SizeBytes:      24000000,
		CapturedAtUnix: 1724000000,
	}

	id, err := q.EnqueueUpload(item)
	if err != nil {
		t.Fatalf("EnqueueUpload failed: %v", err)
	}
	if id <= 0 {
		t.Fatalf("invalid id: %d", id)
	}

	count, err := q.CountPendingUploads()
	if err != nil || count != 1 {
		t.Fatalf("expected count 1, got %d (err: %v)", count, err)
	}

	// Claim
	claimed, err := q.ClaimPendingUploads(10, 5, 3)
	if err != nil || len(claimed) != 1 {
		t.Fatalf("expected 1 claimed item, got %d (err: %v)", len(claimed), err)
	}
	if claimed[0].ID != id {
		t.Fatalf("claimed item ID mismatch: got %d, expected %d", claimed[0].ID, id)
	}

	// In progress
	if err := q.MarkUploadInProgress(id); err != nil {
		t.Fatalf("MarkUploadInProgress failed: %v", err)
	}

	// Mark failed (retry 1)
	if err := q.MarkUploadFailed(id, "connection reset", 3); err != nil {
		t.Fatalf("MarkUploadFailed failed: %v", err)
	}

	// Immediate re-claim should be 0 because of retry backoff (5s)
	claimedBackoff, err := q.ClaimPendingUploads(10, 5, 3)
	if err != nil || len(claimedBackoff) != 0 {
		t.Fatalf("expected 0 claimed items due to backoff, got %d", len(claimedBackoff))
	}

	// Non-backoff claim should return item
	claimedNoBackoff, err := q.ClaimPendingUploads(10, 0, 3)
	if err != nil || len(claimedNoBackoff) != 1 {
		t.Fatalf("expected 1 claimed item without backoff, got %d", len(claimedNoBackoff))
	}
	if claimedNoBackoff[0].RetryCount != 1 {
		t.Fatalf("expected retry count 1, got %d", claimedNoBackoff[0].RetryCount)
	}

	// Mark completed
	if err := q.MarkUploadComplete(id, "018f2345-6789-7abc-def0-123456789abc"); err != nil {
		t.Fatalf("MarkUploadComplete failed: %v", err)
	}

	countAfter, err := q.CountPendingUploads()
	if err != nil || countAfter != 0 {
		t.Fatalf("expected 0 pending uploads after complete, got %d", countAfter)
	}
}

func TestEventQueueLifecycle(t *testing.T) {
	q := newTestQueue(t)

	eventUUID, err := q.EnqueueEvent("EVENT_NODE_CREATED", `{"nodeUuid":"018f...","fastHash":"abc"}`)
	if err != nil {
		t.Fatalf("EnqueueEvent failed: %v", err)
	}
	if eventUUID == "" {
		t.Fatal("expected non-empty eventUUID")
	}

	count, err := q.CountPendingEvents()
	if err != nil || count != 1 {
		t.Fatalf("expected 1 pending event, got %d", count)
	}

	claimed, err := q.ClaimPendingEvents(5, 5, 3)
	if err != nil || len(claimed) != 1 {
		t.Fatalf("expected 1 claimed event, got %d", len(claimed))
	}
	if claimed[0].EventUUID != eventUUID {
		t.Fatalf("eventUUID mismatch: got %q, expected %q", claimed[0].EventUUID, eventUUID)
	}

	// Mark sent
	if err := q.MarkEventSent(claimed[0].ID); err != nil {
		t.Fatalf("MarkEventSent failed: %v", err)
	}

	countAfter, err := q.CountPendingEvents()
	if err != nil || countAfter != 0 {
		t.Fatalf("expected 0 pending events after sent, got %d", countAfter)
	}
}

func TestLocalMediaStateAndOffload(t *testing.T) {
	q := newTestQueue(t)

	localID := "content://media/external/images/media/1004"
	nodeUUID := "018f2345-6789-7abc-def0-123456789abc"
	blake3 := "b3f1c4d9e2a7568013c9a4d2e8f7b1063c5a9d7e2f4b8016938ac1d4e7f2b09a// pragma: allowlist secret"

	if err := q.RecordLocalMedia(localID, nodeUUID, blake3, "ACTIVE"); err != nil {
		t.Fatalf("RecordLocalMedia failed: %v", err)
	}

	state, err := q.GetMediaByLocalID(localID)
	if err != nil {
		t.Fatalf("GetMediaByLocalID failed: %v", err)
	}
	if state.NodeUUID != nodeUUID || state.Blake3Hash != blake3 || state.IsOffloaded {
		t.Fatalf("unexpected state: %+v", state)
	}

	offloaded, err := q.IsMediaOffloaded(localID)
	if err != nil || offloaded {
		t.Fatalf("expected isOffloaded false, got %v", offloaded)
	}

	// Set offloaded
	if err := q.SetMediaOffloaded(localID, true); err != nil {
		t.Fatalf("SetMediaOffloaded failed: %v", err)
	}

	offloadedAfter, err := q.IsMediaOffloaded(localID)
	if err != nil || !offloadedAfter {
		t.Fatalf("expected isOffloaded true, got %v", offloadedAfter)
	}

	// Unknown local ID should return false, nil
	unknownOffloaded, err := q.IsMediaOffloaded("unknown_id")
	if err != nil || unknownOffloaded {
		t.Fatalf("expected false for unknown ID, got %v (err: %v)", unknownOffloaded, err)
	}
}

func TestGetServerAssetsDeduplicatesUploadQueueAndLocalMediaState(t *testing.T) {
	q := newTestQueue(t)
	defer q.Close()

	contentURI := "content://media/external/images/media/100"
	blake3 := "1111222233334444555566667777888899990000aaaabbbbccccddddeeeeffff" // pragma: allowlist secret
	nodeUUID := "node-uuid-100"

	if err := q.RecordLocalMedia(contentURI, nodeUUID, blake3, "ACTIVE"); err != nil {
		t.Fatalf("RecordLocalMedia: %v", err)
	}

	uploadItem := &UploadItem{
		LocalPath:      "/tmp/staged_media/100.jpg",
		TargetFilename: "IMG_0100.JPG",
		Blake3Hash:     blake3,
		SizeBytes:      5000,
		CapturedAtUnix: 1700000000,
		Status:         UploadCompleted,
		NodeUUID:       nodeUUID,
	}
	if _, err := q.EnqueueUpload(uploadItem); err != nil {
		t.Fatalf("EnqueueUpload: %v", err)
	}

	assets, err := q.GetServerAssets()
	if err != nil {
		t.Fatalf("GetServerAssets: %v", err)
	}

	if len(assets) != 1 {
		t.Fatalf("expected 1 deduplicated server asset, got %d", len(assets))
	}
	if assets[0].LocalID != contentURI {
		t.Fatalf("expected LocalID=%q (content URI), got %q", contentURI, assets[0].LocalID)
	}
	if assets[0].NodeUUID != nodeUUID {
		t.Fatalf("expected NodeUUID=%q, got %q", nodeUUID, assets[0].NodeUUID)
	}
	if assets[0].Filename != "IMG_0100.JPG" {
		t.Fatalf("expected Filename=%q, got %q", "IMG_0100.JPG", assets[0].Filename)
	}
}

func TestGetServerAssetsExcludesLocalOnlyMediaAndIncludesOffloadedMedia(t *testing.T) {
	q := newTestQueue(t)
	defer q.Close()

	if err := q.RecordLocalMedia("content://media/external/images/media/7", "", "blake3-unuploaded", "ACTIVE"); err != nil {
		t.Fatalf("RecordLocalMedia: %v", err)
	}

	if err := q.SetMediaOffloaded("content://media/external/images/media/9", true); err != nil {
		t.Fatalf("SetMediaOffloaded: %v", err)
	}

	assets, err := q.GetServerAssets()
	if err != nil {
		t.Fatalf("GetServerAssets: %v", err)
	}

	if len(assets) != 1 {
		t.Fatalf("expected 1 server asset (excluding un-uploaded local media), got %d", len(assets))
	}
	if assets[0].LocalID != "content://media/external/images/media/9" || !assets[0].IsOffloaded {
		t.Fatalf("unexpected asset: %+v", assets[0])
	}
}

// TestRecordLocalMediaClearsOffloadFlag pins that re-recording a local
// media item clears the offload flag.
//
// The flag means "this item's local copy was deliberately deleted, the
// server master is the only copy left". Recording the media happens on
// the enqueue path, where the local file has just been read and hashed,
// so the local copy is present and the flag is stale. Leaving it set made
// a re-enqueued item still read as OFFLOADED and made the delete event
// for it be skipped -- so a photo the user deleted stayed on the server.
func TestRecordLocalMediaClearsOffloadFlag(t *testing.T) {
	q := newTestQueue(t)

	localID := "content://media/external/images/media/2004"
	nodeUUID := "018f2345-6789-7abc-def0-123456789abc"
	blake3 := "c0ffee00000000000000000000000000000000000000000000000000000000c0" // pragma: allowlist secret

	if err := q.RecordLocalMedia(localID, nodeUUID, blake3, "ACTIVE"); err != nil {
		t.Fatalf("RecordLocalMedia failed: %v", err)
	}
	if err := q.SetMediaOffloaded(localID, true); err != nil {
		t.Fatalf("SetMediaOffloaded failed: %v", err)
	}
	offloaded, err := q.IsMediaOffloaded(localID)
	if err != nil || !offloaded {
		t.Fatalf("expected isOffloaded true before the re-record, got %v (err: %v)", offloaded, err)
	}

	// Re-record the media: the local copy is present again.
	if err := q.RecordLocalMediaWithBaseline(localID, nodeUUID, blake3, "ACTIVE", 4096, 1700000000); err != nil {
		t.Fatalf("RecordLocalMediaWithBaseline failed: %v", err)
	}

	offloaded, err = q.IsMediaOffloaded(localID)
	if err != nil {
		t.Fatalf("IsMediaOffloaded failed: %v", err)
	}
	if offloaded {
		t.Fatal("the offload flag survived a re-record of the local media")
	}

	state, err := q.GetMediaByLocalID(localID)
	if err != nil {
		t.Fatalf("GetMediaByLocalID failed: %v", err)
	}
	if state.IsOffloaded {
		t.Fatal("the re-recorded local media state still reports IsOffloaded")
	}
	if state.NodeUUID != nodeUUID || state.Blake3Hash != blake3 {
		t.Fatalf("the re-record lost the identity fields: %+v", state)
	}
}

func TestGetUploadItemByBlake3Hash(t *testing.T) {
	q := newTestQueue(t)

	hash := "b3f1c4d9e2a7568013c9a4d2e8f7b1063c5a9d7e2f4b8016938ac1d4e7f2b09a// pragma: allowlist secret"

	// Non-existent hash should return nil, nil
	item, err := q.GetUploadItemByBlake3Hash(hash)
	if err != nil {
		t.Fatalf("unexpected error querying non-existent hash: %v", err)
	}
	if item != nil {
		t.Fatalf("expected nil item, got %+v", item)
	}

	// Enqueue item
	newItem := &UploadItem{
		LocalPath:      "/sdcard/DCIM/Camera/PXL_100.dng",
		TargetFilename: "PXL_100.dng",
		FastHash:       "fast1234",
		Blake3Hash:     hash,
		CameraModel:    "pixel-fold",
		SizeBytes:      1024,
		CapturedAtUnix: 1724000100,
	}
	id, err := q.EnqueueUpload(newItem)
	if err != nil {
		t.Fatalf("EnqueueUpload failed: %v", err)
	}

	found, err := q.GetUploadItemByBlake3Hash(hash)
	if err != nil {
		t.Fatalf("GetUploadItemByBlake3Hash failed: %v", err)
	}
	if found == nil || found.ID != id || found.Blake3Hash != hash {
		t.Fatalf("found item mismatch: %+v (expected id %d)", found, id)
	}

	// Exhaust retries so item becomes FAILED; GetUploadItemByBlake3Hash should return nil
	if err := MarkUploadExhaustedForTest(q, id); err != nil {
		t.Fatalf("failed to exhaust retries: %v", err)
	}
	notFound, err := q.GetUploadItemByBlake3Hash(hash)
	if err != nil {
		t.Fatalf("unexpected error after item failed: %v", err)
	}
	if notFound != nil {
		t.Fatalf("expected nil for FAILED item, got %+v", notFound)
	}
}

// MarkUploadExhaustedForTest directly sets status to FAILED in the test DB to
// simulate retry exhaustion without coupling to MarkUploadFailed's retry logic.
func MarkUploadExhaustedForTest(q *Queue, id int64) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	_, err := q.db.Exec(`UPDATE upload_queue SET status = 'FAILED', retry_count = 5 WHERE id = ?`, id)
	return err
}

// TestClaimPendingUploads_NoDoubleClaim verifies that the atomic
// UPDATE...RETURNING claim prevents two concurrent goroutines from
// claiming the same row. With the pre-B.2.1 SELECT-then-UPDATE pattern,
// this test would flake; with UPDATE...RETURNING it is deterministic.
func TestClaimPendingUploads_NoDoubleClaim(t *testing.T) {
	q := newTestQueue(t)

	// Enqueue 5 items.
	for i := 0; i < 5; i++ {
		_, err := q.EnqueueUpload(&UploadItem{
			LocalPath:      "/sdcard/DCIM/Camera/file_" + string(rune('a'+i)) + ".dng",
			TargetFilename: "file_" + string(rune('a'+i)) + ".dng",
			Blake3Hash:     "b3" + string(rune('a'+i)),
		})
		if err != nil {
			t.Fatalf("EnqueueUpload: %v", err)
		}
	}

	// Spawn 10 goroutines all calling ClaimPendingUploads with limit=3.
	// Each call should return a disjoint set of ids; the union should be
	// at most 5 (the total number of pending rows).
	const workers = 10
	results := make(chan []*UploadItem, workers)
	for i := 0; i < workers; i++ {
		go func() {
			items, err := q.ClaimPendingUploads(3, 0, 5)
			if err != nil {
				t.Errorf("ClaimPendingUploads: %v", err)
				results <- nil
				return
			}
			results <- items
		}()
	}

	seen := map[int64]int{}
	for i := 0; i < workers; i++ {
		batch := <-results
		for _, item := range batch {
			seen[item.ID]++
		}
	}

	// Each claimed id must appear in exactly one batch.
	if len(seen) != 5 {
		t.Fatalf("expected 5 distinct claimed ids, got %d (counts: %v)", len(seen), seen)
	}
	for id, count := range seen {
		if count != 1 {
			t.Fatalf("id %d claimed %d times, want 1", id, count)
		}
	}

	// After all claims, no PENDING rows remain; the rows are now
	// IN_PROGRESS (claimed atomically and held until the engine marks
	// them complete or failed).
	count, err := q.CountPendingUploads()
	if err != nil {
		t.Fatalf("CountPendingUploads: %v", err)
	}
	if count != 5 {
		t.Fatalf("expected 5 IN_PROGRESS rows after claim, got %d", count)
	}
}

// TestEnqueueEvent_PayloadTooLarge verifies the 64KB cap from T2-8.
func TestEnqueueEvent_PayloadTooLarge(t *testing.T) {
	q := newTestQueue(t)

	// Just under the limit is accepted.
	ok := make([]byte, MaxEventPayloadBytes-1)
	for i := range ok {
		ok[i] = 'a'
	}
	if _, err := q.EnqueueEvent("TEST_OK", string(ok)); err != nil {
		t.Fatalf("just-under-limit payload rejected: %v", err)
	}

	// At the limit is rejected.
	over := make([]byte, MaxEventPayloadBytes+1)
	for i := range over {
		over[i] = 'b'
	}
	_, err := q.EnqueueEvent("TEST_OVER", string(over))
	if err == nil {
		t.Fatalf("over-limit payload accepted")
	}
	if !errors.Is(err, ErrPayloadTooLarge) {
		t.Fatalf("over-limit err = %v, want ErrPayloadTooLarge", err)
	}

	// Confirm the over-limit event was NOT inserted.
	count, err := q.CountPendingEvents()
	if err != nil {
		t.Fatalf("CountPendingEvents: %v", err)
	}
	if count != 1 {
		t.Fatalf("expected 1 pending event (the OK one), got %d", count)
	}
}

func TestMediaStateAndGetMediaStatus(t *testing.T) {
	q := newTestQueue(t)

	localID := "content://media/external/images/media/2000"
	blake3 := "b3f1c4d9e2a7568013c9a4d2e8f7b1063c5a9d7e2f4b8016938ac1d4e7f2b09a" // pragma: allowlist secret

	// 1. Initial GetMediaStatus returns NOT_ENQUEUED
	st, err := q.GetMediaStatus(localID)
	if err != nil || st != "NOT_ENQUEUED" {
		t.Fatalf("expected NOT_ENQUEUED, got %s (err: %v)", st, err)
	}

	// 2. Record local media without nodeUUID
	if err := q.RecordLocalMedia(localID, "", blake3, "ACTIVE"); err != nil {
		t.Fatalf("RecordLocalMedia failed: %v", err)
	}

	// 3. Update local media node UUID
	if err := q.UpdateLocalMediaNodeUUID(blake3, "node-uuid-123"); err != nil {
		t.Fatalf("UpdateLocalMediaNodeUUID failed: %v", err)
	}

	stCompleted, err := q.GetMediaStatus(localID)
	if err != nil || stCompleted != "COMPLETED" {
		t.Fatalf("expected COMPLETED after UpdateLocalMediaNodeUUID, got %s", stCompleted)
	}

	// 4. Test GetAllMediaStatuses
	allStatuses, err := q.GetAllMediaStatuses()
	if err != nil {
		t.Fatalf("GetAllMediaStatuses failed: %v", err)
	}
	if allStatuses[localID] != "COMPLETED" {
		t.Fatalf("expected allStatuses[%s] = COMPLETED, got %s", localID, allStatuses[localID])
	}
}

// TestGetAllMediaStatusesHasNoFilenameKey: camera names repeat, so a
// filename key would report a never-uploaded photo as backed up.
func TestGetAllMediaStatusesHasNoFilenameKey(t *testing.T) {
	q, err := Open(filepath.Join(t.TempDir(), "queue.db"))
	if err != nil {
		t.Fatalf("Open failed: %v", err)
	}
	defer q.Close()

	id, err := q.EnqueueUpload(&UploadItem{LocalPath: "/staged/L1", TargetFilename: "IMG_0001.JPG", Blake3Hash: "h1"})
	if err != nil {
		t.Fatalf("EnqueueUpload failed: %v", err)
	}
	if _, err := q.db.Exec(`UPDATE upload_queue SET status = 'COMPLETED' WHERE id = ?`, id); err != nil {
		t.Fatalf("complete upload failed: %v", err)
	}

	statuses, err := q.GetAllMediaStatuses()
	if err != nil {
		t.Fatalf("GetAllMediaStatuses failed: %v", err)
	}
	if st, ok := statuses["IMG_0001.JPG"]; ok {
		t.Fatalf("filename must not be a key, got %q", st)
	}
	if statuses["/staged/L1"] != "COMPLETED" {
		t.Fatalf("expected the local_path key to stay, got %v", statuses)
	}
}

// TestGetAllMediaStatusesFailsWhenTheUploadQueueCannotBeRead: a map that
// silently lost the upload_queue rows would lack the local_path keys a
// shell looks a staged copy up by, so every staged copy would look
// unreferenced -- and a shell that reaps unreferenced copies would then
// delete the only copy of a pending upload. The read must fail instead,
// so the shell knows it has no answer.
func TestGetAllMediaStatusesFailsWhenTheUploadQueueCannotBeRead(t *testing.T) {
	q := newTestQueue(t)

	q.mu.Lock()
	_, err := q.db.Exec(`DROP TABLE upload_queue`)
	q.mu.Unlock()
	if err != nil {
		t.Fatalf("drop upload_queue: %v", err)
	}

	if _, err := q.GetAllMediaStatuses(); err == nil {
		t.Fatal("expected an error when the upload queue cannot be read")
	}
}

// TestGetAllMediaStatusesFailsWhenAnUploadQueueRowCannotBeRead: a row the
// driver cannot decode is a lost row -- its local_path key never reaches
// the map, so the staged copy it names looks unreferenced. The read must
// fail instead of handing out the partial map.
func TestGetAllMediaStatusesFailsWhenAnUploadQueueRowCannotBeRead(t *testing.T) {
	q := newTestQueue(t)

	// A row whose local_path is NULL: the engine never writes one, and the
	// driver cannot decode it into the string the map is built from.
	q.mu.Lock()
	_, err := q.db.Exec(`DROP TABLE upload_queue`)
	if err == nil {
		_, err = q.db.Exec(`CREATE TABLE upload_queue (
			id INTEGER PRIMARY KEY,
			source_path_hash TEXT,
			local_path TEXT,
			target_filename TEXT,
			blake3_hash TEXT,
			status TEXT,
			server_id TEXT NOT NULL DEFAULT '')`)
	}
	if err == nil {
		_, err = q.db.Exec(`INSERT INTO upload_queue (local_path, target_filename, status)
			VALUES (NULL, 'broken.jpg', 'PENDING')`)
	}
	q.mu.Unlock()
	if err != nil {
		t.Fatalf("prepare unreadable row: %v", err)
	}

	statuses, err := q.GetAllMediaStatuses()
	if err == nil {
		t.Fatal("expected an error when an upload queue row cannot be read")
	}
	if len(statuses) != 0 {
		t.Fatalf("expected no statuses alongside the error, got %v", statuses)
	}
}

// errIterStopped is what a result set that stops half-way reports: the
// shape an unreadable page takes mid-scan.
var errIterStopped = errors.New("result set stopped mid-iteration")

// iterStopDriver is a database/sql driver whose rows serve one row and
// then fail, so the read of the upload queue ends early.
type iterStopDriver struct{}

func (iterStopDriver) Open(string) (driver.Conn, error) { return iterStopConn{}, nil }

type iterStopConn struct{}

func (iterStopConn) Prepare(string) (driver.Stmt, error) { return iterStopStmt{}, nil }
func (iterStopConn) Close() error                        { return nil }
func (iterStopConn) Begin() (driver.Tx, error)           { return nil, errors.New("no transactions") }

type iterStopStmt struct{}

func (iterStopStmt) Close() error  { return nil }
func (iterStopStmt) NumInput() int { return -1 }
func (iterStopStmt) Exec([]driver.Value) (driver.Result, error) {
	return nil, errors.New("no exec")
}
func (iterStopStmt) Query([]driver.Value) (driver.Rows, error) { return &iterStopRows{}, nil }

type iterStopRows struct{ served bool }

func (r *iterStopRows) Columns() []string {
	return []string{"source_path_hash", "local_path", "blake3_hash", "status", "other_server"}
}
func (r *iterStopRows) Close() error { return nil }
func (r *iterStopRows) Next(dest []driver.Value) error {
	if r.served {
		return errIterStopped
	}
	r.served = true
	dest[0] = "src-hash"
	dest[1] = "/staging/one.jpg"
	dest[2] = "b3-one"
	dest[3] = "PENDING"
	dest[4] = false
	return nil
}

func init() {
	sql.Register("queue-iter-stop", iterStopDriver{})
}

// TestGetAllMediaStatusesFailsWhenTheUploadQueueStopsMidIteration: the
// rows the iteration never reached are lost the same way as a dropped
// table -- their local_path keys never reach the map, so every staged
// copy would look unreferenced. The read must fail instead.
func TestGetAllMediaStatusesFailsWhenTheUploadQueueStopsMidIteration(t *testing.T) {
	q := newTestQueue(t)

	db, err := sql.Open("queue-iter-stop", "")
	if err != nil {
		t.Fatalf("sql.Open: %v", err)
	}
	t.Cleanup(func() { _ = db.Close() })

	real := q.db
	t.Cleanup(func() { _ = real.Close() })
	q.mu.Lock()
	q.db = db
	q.mu.Unlock()

	statuses, err := q.GetAllMediaStatuses()
	if err == nil {
		t.Fatal("expected an error when the upload queue stops mid-iteration")
	}
	if !errors.Is(err, errIterStopped) {
		t.Fatalf("error = %v, want it to wrap %v", err, errIterStopped)
	}
	if len(statuses) != 0 {
		t.Fatalf("expected no statuses alongside the error, got %v", statuses)
	}
}

// TestEventDeferAndTerminal: a deferred event returns to PENDING without a
// retry being counted and rotates behind never-attempted events; a terminal
// mark ends it regardless of the retry budget and only accepts terminal
// statuses.
func TestEventDeferAndTerminal(t *testing.T) {
	q := newTestQueue(t)
	first, _ := q.EnqueueEvent("EVENT_EDGE_ATTACHED", `{}`)
	claimed, err := q.ClaimPendingEvents(1, 0, 5)
	if err != nil || len(claimed) != 1 || claimed[0].EventUUID != first {
		t.Fatalf("claim: %v %+v", err, claimed)
	}
	if err := q.MarkEventDeferred(claimed[0].ID, "waiting"); err != nil {
		t.Fatalf("MarkEventDeferred: %v", err)
	}
	ev, err := q.GetEvent(claimed[0].ID)
	if err != nil {
		t.Fatalf("GetEvent: %v", err)
	}
	if ev.Status != EventPending || ev.RetryCount != 0 || ev.ErrorMsg != "waiting" || ev.LastAttemptUnix == 0 {
		t.Fatalf("deferred event = %+v, want PENDING, 0 retries, reason recorded, attempt stamped", ev)
	}

	second, _ := q.EnqueueEvent("EVENT_NODE_DELETED", `{}`)
	claimed, err = q.ClaimPendingEvents(1, 0, 5)
	if err != nil || len(claimed) != 1 || claimed[0].EventUUID != second {
		t.Fatalf("after a deferral the never-attempted event must be claimed first, got %v %+v", err, claimed)
	}

	if err := q.MarkEventTerminal(claimed[0].ID, EventPending, "x"); err == nil {
		t.Fatal("MarkEventTerminal accepted a non-terminal status")
	}
	if err := q.MarkEventTerminal(claimed[0].ID, EventSkipped, "nothing to do"); err != nil {
		t.Fatalf("MarkEventTerminal: %v", err)
	}
	if ev, _ := q.GetEvent(claimed[0].ID); ev.Status != EventSkipped || ev.ErrorMsg != "nothing to do" {
		t.Fatalf("terminal event = %+v, want SKIPPED with reason", ev)
	}
}

// TestNodeLookupAndOffload: GetMediaByNodeUUID and IsNodeOffloaded see every
// local item mapped to a node.
func TestNodeLookupAndOffload(t *testing.T) {
	q := newTestQueue(t)
	_ = q.RecordLocalMedia("a", "node-1", "", "ACTIVE")
	_ = q.RecordLocalMedia("b", "node-1", "", "ACTIVE")
	if m, err := q.GetMediaByNodeUUID("node-1"); err != nil || m.NodeUUID != "node-1" {
		t.Fatalf("GetMediaByNodeUUID = %+v, %v", m, err)
	}
	if _, err := q.GetMediaByNodeUUID("node-2"); err == nil {
		t.Fatal("GetMediaByNodeUUID(unknown) returned no error")
	}
	if off, _ := q.IsNodeOffloaded("node-1"); off {
		t.Fatal("IsNodeOffloaded before any reclaim = true")
	}
	_ = q.SetMediaOffloaded("b", true)
	if off, err := q.IsNodeOffloaded("node-1"); err != nil || !off {
		t.Fatalf("IsNodeOffloaded after reclaiming b = %v, %v; want true", off, err)
	}
}

func TestLocalStateByBlake3(t *testing.T) {
	q := newTestQueue(t)
	h := "aa11aa11aa11aa11aa11aa11aa11aa11aa11aa11aa11aa11aa11aa11aa11aa11" // pragma: allowlist secret
	for _, id := range []string{"content://2", "content://1"} {
		if err := q.RecordLocalMedia(id, "", h, "ACTIVE"); err != nil {
			t.Fatal(err)
		}
	}
	if err := q.RecordLocalMedia("content://nohash", "", "", "ACTIVE"); err != nil {
		t.Fatal(err)
	}
	if err := q.SetMediaOffloaded("content://1", true); err != nil {
		t.Fatal(err)
	}
	got, err := q.LocalStateByBlake3()
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 {
		t.Fatalf("got %+v, want only the hashed rows, one entry per hash", got)
	}
	if s := got[h]; s.LocalID != "content://2" || s.IsOffloaded {
		t.Fatalf("a row that still has a local copy wins over an offloaded one: %+v", s)
	}
}

// The size limit is inclusive: a row of exactly maxBytes is claimed, one byte
// more is left alone and reported, even while it waits out a retry backoff.
func TestClaimPendingUploadsUpTo_SizeBoundary(t *testing.T) {
	q, err := Open(filepath.Join(t.TempDir(), "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = q.Close() })

	const maxBytes, maxRetries = int64(100), 5
	enqueue := func(hash string, size int64) int64 {
		t.Helper()
		id, err := q.EnqueueUpload(&UploadItem{LocalPath: hash, TargetFilename: hash, Blake3Hash: hash, SizeBytes: size})
		if err != nil {
			t.Fatal(err)
		}
		return id
	}
	over := enqueue("over", maxBytes+1)
	exact := enqueue("exact", maxBytes)

	items, err := q.ClaimPendingUploadsUpTo(10, 3600, maxRetries, maxBytes)
	if err != nil {
		t.Fatal(err)
	}
	if len(items) != 1 || items[0].ID != exact {
		t.Fatalf("claimed %+v, want only item %d", items, exact)
	}

	held := func(limit int64) bool {
		t.Helper()
		found, err := q.HasPendingUploadLargerThan(limit, maxRetries)
		if err != nil {
			t.Fatal(err)
		}
		return found
	}
	if !held(maxBytes) {
		t.Error("item of maxBytes+1 not reported as larger than maxBytes")
	}
	if held(maxBytes + 1) {
		t.Error("item of exactly the limit reported as larger than it")
	}

	// A failed attempt puts it in backoff; it is still reported.
	if err := q.MarkUploadInProgress(over); err != nil {
		t.Fatal(err)
	}
	if err := q.MarkUploadFailed(over, "boom", maxRetries); err != nil {
		t.Fatal(err)
	}
	if items, err = q.ClaimPendingUploadsUpTo(10, 3600, maxRetries, maxBytes+1); err != nil || len(items) != 0 {
		t.Fatalf("claim during backoff = %+v, %v; want none", items, err)
	}
	if !held(maxBytes) {
		t.Error("item waiting out its backoff not reported")
	}
}
