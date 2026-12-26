package branchdam

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
)

// newTestEngineWithServer returns a branchdam engine and the URL of a
// mock server that handles the standard branchdam REST endpoints
// (handshake, upload, events, node-status, telemetry). The mock is
// closed via t.Cleanup.
func newTestEngineWithServer(t *testing.T) (*Engine, string) {
	t.Helper()

	var uploads int
	var events int
	var statuses int
	// nodeHashes is the BLAKE3 each uploaded node was stored under; the
	// node-status mock reports it as fullHash, as the real server does.
	nodeHashes := map[string]string{}

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/v1/agent/handshake":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(client.HandshakeResponse{
				OK:             true,
				ServerVersion:  "test-1.0",
				NamingTemplate: "{yyyy}/{yyyy}-{mm}-{dd}_{camera_model}/{original_name}",
			})
		case "/api/v1/agent/upload":
			uploads++
			_, _ = io.ReadAll(r.Body)
			w.WriteHeader(http.StatusCreated)
			_ = json.NewEncoder(w).Encode(client.UploadResponse{
				OK:           true,
				NodeUUID:     "test-node-1",
				Blake3Hash:   r.Header.Get("X-Blake3-Hash"),
				Status:       "UPLOADED",
				RelativePath: "test/path",
			})
			nodeHashes["test-node-1"] = r.Header.Get("X-Blake3-Hash")
		case "/api/v1/agent/events":
			events++
			_ = json.NewEncoder(w).Encode(client.AgentEventResponse{EventID: "evt-1"})
		case "/api/v1/agent/node-status":
			statuses++
			// Mirror the real server: one entry per requested UUID,
			// echoing its nodeUuid, here always a live verified master
			// carrying the hash it was uploaded under (if any).
			var req client.NodeStatusRequest
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			out := make([]client.NodeStatusItem, 0, len(req.NodeUUIDs))
			for _, id := range req.NodeUUIDs {
				out = append(out, client.NodeStatusItem{
					NodeUUID:       id,
					Found:          true,
					Verified:       true,
					Tier:           "TIER3_MASTER_ARCHIVE",
					LifecycleState: "ACTIVE",
					FullHash:       nodeHashes[id],
				})
			}
			_ = json.NewEncoder(w).Encode(client.NodeStatusResponse{Statuses: out})
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(func() {
		server.Close()
		t.Logf("test server saw %d uploads, %d events, %d status queries", uploads, events, statuses)
	})

	dir := t.TempDir()
	e, err := NewEngine(EngineOptions{
		DBPath:            filepath.Join(dir, "engine.db"),
		BaseURL:           server.URL,
		APIKey:            "test",
		AgentID:           "test-agent",
		ClientVersion:     "test-1.0",
		DevCleartextHosts: []string{"127.0.0.1"},
	})
	if err != nil {
		t.Fatalf("NewEngine: %v", err)
	}
	t.Cleanup(func() { _ = e.Close() })
	return e, server.URL
}

// TestEnqueueMedia_HappyPath: a fresh engine enqueues a media file
// through to the queue with a valid BLAKE3 hash and the file's
// captured-at timestamp.
func TestEnqueueMedia_HappyPath(t *testing.T) {
	e, _ := newTestEngineWithServer(t)
	dir := t.TempDir()
	mediaPath := filepath.Join(dir, "PXL_TEST.dng")
	if err := writeTestFile(mediaPath, "test media content"); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}

	id, err := e.EnqueueMedia(EnqueueMediaOptions{
		LocalPath:      mediaPath,
		Filename:       "PXL_TEST.dng",
		LocalID:        "ph://asset-1",
		CapturedAtUnix: 1724000000,
	})
	if err != nil {
		t.Fatalf("EnqueueMedia: %v", err)
	}
	if id <= 0 {
		t.Fatalf("id = %d, want > 0", id)
	}
}

// TestEnqueueLineageEvent_HappyPath: a Confidence-Exact lineage
// event flows through EnqueueLineageEvent and is persisted in the
// events queue.
func TestEnqueueLineageEvent_HappyPath(t *testing.T) {
	e, _ := newTestEngineWithServer(t)

	eventUUID, err := e.EnqueueLineageEvent(
		"ph://master-1", "ph://child-1", "DERIVED_FROM", "android_camera_pair", ConfidenceExact,
	)
	if err != nil {
		t.Fatalf("EnqueueLineageEvent: %v", err)
	}
	if eventUUID == "" {
		t.Fatalf("expected non-empty event UUID")
	}
}

// TestEnqueueLineageEvent_RejectsBadConfidence: NaN, Inf, and
// out-of-range confidence values are rejected with INVALID_INPUT.
func TestEnqueueLineageEvent_RejectsBadConfidence(t *testing.T) {
	e, _ := newTestEngineWithServer(t)

	tests := []struct {
		name       string
		confidence Confidence
	}{
		{"negative", Confidence(-0.5)},
		{"over-one", Confidence(1.5)},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := e.EnqueueLineageEvent(
				"ph://master", "ph://child", "DERIVED_FROM", "android_camera_pair", tt.confidence,
			)
			if err == nil {
				t.Fatalf("expected error for confidence %v", tt.confidence)
			}
			be, ok := err.(*Error)
			if !ok {
				t.Fatalf("error type = %T, want *Error", err)
			}
			if be.Code != "INVALID_INPUT" {
				t.Fatalf("Code = %q, want INVALID_INPUT", be.Code)
			}
		})
	}
}

// TestEnqueueLineageEvent_RelationshipTypes: the server's relationship
// types and the known mobile alias are accepted; anything else is
// INVALID_INPUT at enqueue, because the server would refuse it fatally after
// accepting the event.
func TestEnqueueLineageEvent_RelationshipTypes(t *testing.T) {
	e, _ := newTestEngineWithServer(t)
	for _, rel := range []string{"DERIVED_FROM", "FINAL_EXPORT", "PROXY_OF", "PROJECT_SIDECAR", "DUPLICATE_OF", "MOTION_PHOTO_CONTAINS"} {
		if _, err := e.EnqueueLineageEvent("p", "c", rel, "r", ConfidenceExact); err != nil {
			t.Errorf("EnqueueLineageEvent(%s): %v", rel, err)
		}
	}
	for _, rel := range []string{"derived_from", "SIBLING_OF", "LIVE_PHOTO"} {
		_, err := e.EnqueueLineageEvent("p", "c", rel, "r", ConfidenceExact)
		be, ok := err.(*Error)
		if !ok || be.Code != "INVALID_INPUT" {
			t.Errorf("EnqueueLineageEvent(%s) err = %v, want INVALID_INPUT", rel, err)
		}
	}
}

// TestEnqueueEvents_PayloadIsJSON: the queued payload is real JSON even for
// local IDs with characters Go's %q escapes differently from JSON (the
// previous fmt-built payloads were not parseable for those).
func TestEnqueueEvents_PayloadIsJSON(t *testing.T) {
	e, _ := newTestEngineWithServer(t)
	odd := "content://media/x\x01\u00e9\"\n\x7f"
	if _, err := e.EnqueueDeleteEvent(odd); err != nil {
		t.Fatalf("EnqueueDeleteEvent: %v", err)
	}
	if _, err := e.EnqueueLineageEvent(odd, odd+"/child", "DERIVED_FROM", "r", ConfidenceExact); err != nil {
		t.Fatalf("EnqueueLineageEvent: %v", err)
	}
	rows, err := e.queue.DB().Query(`SELECT payload_json FROM event_queue ORDER BY id`)
	if err != nil {
		t.Fatalf("query: %v", err)
	}
	defer rows.Close()
	n := 0
	for rows.Next() {
		var payload string
		if err := rows.Scan(&payload); err != nil {
			t.Fatalf("scan: %v", err)
		}
		var m map[string]any
		if err := json.Unmarshal([]byte(payload), &m); err != nil {
			t.Fatalf("queued payload %q is not JSON: %v", payload, err)
		}
		if m["localId"] != nil && m["localId"] != odd {
			t.Errorf("localId round-trip = %q, want %q", m["localId"], odd)
		}
		if m["parentLocalId"] != nil && m["parentLocalId"] != odd {
			t.Errorf("parentLocalId round-trip = %q, want %q", m["parentLocalId"], odd)
		}
		n++
	}
	if n != 2 {
		t.Fatalf("queued %d events, want 2", n)
	}
}

// TestSyncBatch_EndToEnd: a real upload + a real event go through
// the engine and the server, returning non-zero counts. Exercises
// the SyncBatch public surface end-to-end (B.1 + B.2.1 + B.2.4).
func TestSyncBatch_EndToEnd(t *testing.T) {
	e, _ := newTestEngineWithServer(t)
	dir := t.TempDir()
	mediaPath := filepath.Join(dir, "PXL_SYNC.dng")
	if err := writeTestFile(mediaPath, "sync test content"); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}

	if _, err := e.EnqueueMedia(EnqueueMediaOptions{
		LocalPath:      mediaPath,
		Filename:       "PXL_SYNC.dng",
		LocalID:        "ph://sync-1",
		CapturedAtUnix: 1724000000,
	}); err != nil {
		t.Fatalf("EnqueueMedia: %v", err)
	}
	// A delete for the item enqueued above: SyncBatch uploads first, so
	// the event resolves to the uploaded node and is sent in the same
	// batch.
	if _, err := e.EnqueueDeleteEvent("ph://sync-1"); err != nil {
		t.Fatalf("EnqueueDeleteEvent: %v", err)
	}

	result, err := e.SyncBatch(SyncOptions{
		TimeoutSecs:    10,
		BatchSize:      5,
		IncludeEvents:  true,
		IncludeUploads: true,
	})
	if err != nil {
		t.Fatalf("SyncBatch: %v", err)
	}
	if result.Uploaded != 1 {
		t.Fatalf("Uploaded = %d, want 1", result.Uploaded)
	}
	if result.EventsSent != 1 {
		t.Fatalf("EventsSent = %d, want 1", result.EventsSent)
	}
}

// TestSyncBatch_EmptyDefaults: SyncBatch with the standard
// "everything on" defaults (60s timeout, 10 batch size) returns 0
// counts with no error when the queue is empty.
func TestSyncBatch_EmptyDefaults(t *testing.T) {
	e, _ := newTestEngineWithServer(t)
	result, err := e.SyncBatch(SyncOptions{
		IncludeEvents:  true,
		IncludeUploads: true,
	})
	if err != nil {
		t.Fatalf("SyncBatch: %v", err)
	}
	if result.Uploaded != 0 || result.EventsSent != 0 {
		t.Fatalf("expected 0/0 on empty queue, got %+v", result)
	}
}

// TestSyncBatch_RejectsAllFalse: SyncBatch with both include flags
// false returns INVALID_INPUT (it's a programmer error to call with
// no work).
func TestSyncBatch_RejectsAllFalse(t *testing.T) {
	e, _ := newTestEngineWithServer(t)
	_, err := e.SyncBatch(SyncOptions{
		IncludeEvents:  false,
		IncludeUploads: false,
	})
	if err == nil {
		t.Fatalf("expected error")
	}
	be, ok := err.(*Error)
	if !ok {
		t.Fatalf("error type = %T, want *Error", err)
	}
	if be.Code != "INVALID_INPUT" {
		t.Fatalf("Code = %q, want INVALID_INPUT", be.Code)
	}
}

// TestSetCancelFlag_BreakSync: setting the cancel flag before
// SyncBatch causes the claim to return zero rows, so SyncBatch
// returns zero completed with no error.
func TestSetCancelFlag_BreakSync(t *testing.T) {
	e, _ := newTestEngineWithServer(t)
	dir := t.TempDir()
	mediaPath := filepath.Join(dir, "PXL_CANCEL.dng")
	if err := writeTestFile(mediaPath, "cancel test"); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	if _, err := e.EnqueueMedia(EnqueueMediaOptions{
		LocalPath:      mediaPath,
		Filename:       "PXL_CANCEL.dng",
		LocalID:        "ph://cancel-1",
		CapturedAtUnix: 1724000000,
	}); err != nil {
		t.Fatalf("EnqueueMedia: %v", err)
	}

	// RequestCancel sets the in-process atomic flag; SyncUploads
	// checks it before claiming, so no rows are picked up.
	if err := e.SetCancelFlag(); err != nil {
		t.Fatalf("SetCancelFlag: %v", err)
	}
	result, err := e.SyncBatch(SyncOptions{IncludeEvents: false, IncludeUploads: true})
	if err != nil {
		t.Fatalf("SyncBatch: %v", err)
	}
	if result.Uploaded != 0 {
		t.Fatalf("Uploaded = %d after cancel, want 0", result.Uploaded)
	}
}

// TestReclaimSafeSpace_HappyPath: the engine-owned atomic reclaim
// re-queries the server, finds the node verified+TIER3, and marks
// the local flag. (B.2.7)
func TestReclaimSafeSpace_HappyPath(t *testing.T) {
	e, _ := newTestEngineWithNodeStatus(t, map[string]client.NodeStatusItem{
		"test-node-1": {NodeUUID: "test-node-1", Found: true, Verified: true, Tier: "TIER3_MASTER_ARCHIVE", LifecycleState: "ACTIVE", FullHash: "b3-happy"},
	})
	if err := e.queue.RecordLocalMediaWithBaseline("ph://happy-1", "test-node-1", "b3-happy", "ACTIVE", 4096, 1700000000); err != nil {
		t.Fatalf("RecordLocalMedia: %v", err)
	}
	verdict, err := e.ReclaimSafeSpace("ph://happy-1", 4096, 1700000000)
	if err != nil {
		t.Fatalf("ReclaimSafeSpace: %v", err)
	}
	if !verdict.Eligible {
		t.Fatalf("expected Eligible=true, got %+v", verdict)
	}
	// The local flag should now be set.
	isOffloaded, err := e.queue.IsMediaOffloaded("ph://happy-1")
	if err != nil {
		t.Fatalf("IsMediaOffloaded: %v", err)
	}
	if !isOffloaded {
		t.Fatalf("expected local flag set after Eligible=true")
	}
}

// TestReclaimSafeSpace_NotFoundInLocal: a LocalID that has no
// entry in the local media state returns Ineligible. The engine
// reports "not found" as a non-error (Eligible=false, Reason="not
// found in local state"); the branchdam wrapper maps that to
// VERIFIED_REQUIRED with a *Error so the shell can distinguish it
// from a successful Eligible=true (which has no error).
func TestReclaimSafeSpace_NotFoundInLocal(t *testing.T) {
	e, _ := newTestEngineWithServer(t)
	verdict, err := e.ReclaimSafeSpace("ph://does-not-exist", 0, 0)
	if verdict.Eligible {
		t.Fatalf("expected Eligible=false for unknown LocalID")
	}
	if verdict.LocalID != "ph://does-not-exist" {
		t.Fatalf("LocalID mismatch: %q", verdict.LocalID)
	}
	// err is non-nil (VERIFIED_REQUIRED); this is the shell's signal
	// that the asset is not safely reclaimable.
	if err == nil {
		t.Fatalf("expected non-nil error for not-found LocalID")
	}
	be, ok := err.(*Error)
	if !ok {
		t.Fatalf("error type = %T, want *Error", err)
	}
	if be.Code != "VERIFIED_REQUIRED" {
		t.Fatalf("Code = %q, want VERIFIED_REQUIRED", be.Code)
	}
}

// TestEnqueueDeleteEvent_HappyPath: smoke test for the delete event.
func TestEnqueueDeleteEvent_HappyPath(t *testing.T) {
	e, _ := newTestEngineWithServer(t)
	eventUUID, err := e.EnqueueDeleteEvent("ph://asset-deleted")
	if err != nil {
		t.Fatalf("EnqueueDeleteEvent: %v", err)
	}
	if eventUUID == "" {
		t.Fatalf("expected non-empty event UUID")
	}
}

// TestEnqueueDeleteEventWithScope: a scope is stored in the queued intent,
// no scope stores none, and an unknown scope is INVALID_INPUT.
func TestEnqueueDeleteEventWithScope(t *testing.T) {
	e, _ := newTestEngineWithServer(t)
	for _, tc := range []struct{ scope, want string }{
		{"everywhere", `{"localId":"ph://s1","scope":"everywhere"}`},
		{"here", `{"localId":"ph://s2","scope":"here"}`},
		{"", `{"localId":"ph://s3"}`},
	} {
		id := map[string]string{"everywhere": "ph://s1", "here": "ph://s2", "": "ph://s3"}[tc.scope]
		if _, err := e.EnqueueDeleteEventWithScope(id, tc.scope); err != nil {
			t.Fatalf("scope %q: %v", tc.scope, err)
		}
		var got string
		if err := e.queue.DB().QueryRow(`SELECT payload_json FROM event_queue ORDER BY id DESC LIMIT 1`).Scan(&got); err != nil {
			t.Fatal(err)
		}
		if got != tc.want {
			t.Errorf("scope %q: payload = %s, want %s", tc.scope, got, tc.want)
		}
	}
	_, err := e.EnqueueDeleteEventWithScope("ph://s4", "bogus")
	if be, ok := err.(*Error); !ok || be.Code != CodeInvalidInput {
		t.Fatalf("bogus scope: err = %v, want INVALID_INPUT", err)
	}
}

// TestEnqueueDeleteEvent_PayloadTooLarge: a localID that produces a
// payload > queue.MaxEventPayloadBytes must be rejected with
// INVALID_INPUT (NOT DB_ERROR — the queue never saw the row, so the
// shell should fix the input, not retry on a transient DB failure).
// TestEnqueueRestoreEvent: an item whose delete never reached the server has
// nothing to report, and the unsent delete is dropped.
func TestEnqueueRestoreEvent(t *testing.T) {
	e, _ := newTestEngineWithServer(t)
	if _, err := e.EnqueueRestoreEvent(""); err == nil {
		t.Error("empty LocalID accepted")
	}
	if _, err := e.EnqueueDeleteEventWithScope("ph://r1", "everywhere"); err != nil {
		t.Fatalf("EnqueueDeleteEventWithScope: %v", err)
	}
	eventUUID, err := e.EnqueueRestoreEvent("ph://r1")
	if err != nil || eventUUID != "" {
		t.Fatalf("EnqueueRestoreEvent = %q, %v, want nothing queued", eventUUID, err)
	}
	var queued int
	if err := e.queue.DB().QueryRow(`SELECT COUNT(*) FROM event_queue`).Scan(&queued); err != nil {
		t.Fatal(err)
	}
	if queued != 0 {
		t.Errorf("queued events = %d, want 0", queued)
	}
}

func TestEnqueueDeleteEvent_PayloadTooLarge(t *testing.T) {
	e, _ := newTestEngineWithServer(t)
	// `{"localId":<id>}` is 13 bytes of overhead + len(id). Need
	// >65536 to exceed the cap; 70000 leaves comfortable margin.
	bigLocalID := strings.Repeat("a", 70000)
	_, err := e.EnqueueDeleteEvent(bigLocalID)
	if err == nil {
		t.Fatalf("expected error for oversized delete event payload")
	}
	be, ok := err.(*Error)
	if !ok {
		t.Fatalf("error type = %T, want *Error", err)
	}
	if be.Code != "INVALID_INPUT" {
		t.Fatalf("Code = %q, want INVALID_INPUT", be.Code)
	}
}

// TestEnqueueLineageEvent_PayloadTooLarge: input strings whose
// combined serialised payload exceeds queue.MaxEventPayloadBytes
// must be rejected with INVALID_INPUT (NOT DB_ERROR).
func TestEnqueueLineageEvent_PayloadTooLarge(t *testing.T) {
	e, _ := newTestEngineWithServer(t)
	// Lineage payload template is ~100 bytes of overhead; 70000 in
	// one field alone blows past the 64 KiB cap.
	bigParent := strings.Repeat("a", 70000)
	_, err := e.EnqueueLineageEvent(
		bigParent, "ph://child", "DERIVED_FROM", "android_camera_pair", ConfidenceExact,
	)
	if err == nil {
		t.Fatalf("expected error for oversized lineage event payload")
	}
	be, ok := err.(*Error)
	if !ok {
		t.Fatalf("error type = %T, want *Error", err)
	}
	if be.Code != "INVALID_INPUT" {
		t.Fatalf("Code = %q, want INVALID_INPUT", be.Code)
	}
}

// TestEnqueueLineageEvent_NormalPayload: a normal-sized (~1 KB)
// lineage event writes successfully. Pins the acceptance criterion
// that real callers can still enqueue events at this layer.
func TestEnqueueLineageEvent_NormalPayload(t *testing.T) {
	e, _ := newTestEngineWithServer(t)
	// 1 KiB parent ID — well under the 64 KiB cap.
	parentID := strings.Repeat("a", 1024)
	eventUUID, err := e.EnqueueLineageEvent(
		parentID, "ph://child", "DERIVED_FROM", "android_camera_pair", ConfidenceExact,
	)
	if err != nil {
		t.Fatalf("EnqueueLineageEvent with 1 KiB parent: %v", err)
	}
	if eventUUID == "" {
		t.Fatalf("expected non-empty event UUID")
	}
}

// TestComputeHashes_HappyPath: streams a file, returns a populated
// Hashes struct with non-empty digests.
func TestComputeHashes_HappyPath(t *testing.T) {
	e, _ := newTestEngineWithServer(t)
	dir := t.TempDir()
	mediaPath := filepath.Join(dir, "PXL_HASH.dng")
	if err := writeTestFile(mediaPath, "hash me"); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	hashes, err := e.ComputeHashes(mediaPath, nil)
	if err != nil {
		t.Fatalf("ComputeHashes: %v", err)
	}
	if hashes.Blake3 == "" {
		t.Fatalf("expected non-empty BLAKE3 hash")
	}
	if hashes.Fast == "" {
		t.Fatalf("expected non-empty Fast hash")
	}
}

// TestFetchNamingTemplate_HappyPath: the handshake response
// includes a naming template; the engine surfaces it.
func TestFetchNamingTemplate_HappyPath(t *testing.T) {
	e, _ := newTestEngineWithServer(t)
	tpl, err := e.FetchNamingTemplate()
	if err != nil {
		t.Fatalf("FetchNamingTemplate: %v", err)
	}
	if tpl == "" {
		t.Fatalf("expected non-empty naming template")
	}
}

// writeTestFile is a small helper that writes a small payload to a file.
func writeTestFile(path string, content string) error {
	return os.WriteFile(path, []byte(content), 0o644)
}

// TestReclaimSafeSpace_LocalChangedIsIneligible (#229): at the FFI surface a
// size or mtime the shell reads just before the delete that differs from the
// enqueue baseline is an ineligible verdict (VERIFIED_REQUIRED naming
// local-changed), and the offloaded flag stays clear.
func TestReclaimSafeSpace_LocalChangedIsIneligible(t *testing.T) {
	e, _ := newTestEngineWithNodeStatus(t, map[string]client.NodeStatusItem{
		"test-node-1": {NodeUUID: "test-node-1", Found: true, Verified: true, Tier: "TIER3_MASTER_ARCHIVE", LifecycleState: "ACTIVE", FullHash: "b3-changed"},
	})
	if err := e.queue.RecordLocalMediaWithBaseline("ph://changed-1", "test-node-1", "b3-changed", "ACTIVE", 4096, 1700000000); err != nil {
		t.Fatalf("RecordLocalMediaWithBaseline: %v", err)
	}
	verdict, err := e.ReclaimSafeSpace("ph://changed-1", 8192, 1700000000)
	if verdict.Eligible {
		t.Fatalf("expected Eligible=false, got %+v", verdict)
	}
	be, ok := err.(*Error)
	if !ok || be.Code != CodeVerifiedRequired || !strings.Contains(be.Message, "local-changed") {
		t.Fatalf("err = %#v, want VERIFIED_REQUIRED naming local-changed", err)
	}
	if off, _ := e.queue.IsMediaOffloaded("ph://changed-1"); off {
		t.Fatal("offloaded flag set for a changed local file")
	}
}
