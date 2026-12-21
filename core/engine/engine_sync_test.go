package engine

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

func TestSyncUploads_DedupResponse(t *testing.T) {
	tempDir := t.TempDir()
	dbPath := filepath.Join(tempDir, "engine_sync_dedup.db")
	q, err := queue.Open(dbPath)
	if err != nil {
		t.Fatalf("failed to open queue: %v", err)
	}
	defer q.Close()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Dedup", "true")
		_ = json.NewEncoder(w).Encode(client.UploadResponse{
			OK:         true,
			NodeUUID:   "existing-server-node-uuid",
			Status:     "EXISTS",
			Blake3Hash: r.Header.Get("X-Blake3-Hash"),
		})
	}))
	defer server.Close()

	c := client.New(client.Config{BaseURL: server.URL, APIKey: "test", AgentID: "pixel"})
	eng := New(q, c)

	testFilePath := filepath.Join(tempDir, "PXL_SERVER_DUP.dng")
	if err := os.WriteFile(testFilePath, []byte("server dup bytes"), 0644); err != nil {
		t.Fatalf("failed to write test file: %v", err)
	}

	item, err := eng.EnqueueLocalCapture(testFilePath, "PXL_SERVER_DUP.dng", 1724000000, "local_uri_srv", "", "")
	if err != nil {
		t.Fatalf("EnqueueLocalCapture failed: %v", err)
	}

	completedCount, err := eng.SyncUploads(context.Background(), 10)
	if err != nil {
		t.Fatalf("SyncUploads failed: %v", err)
	}
	if completedCount != 1 {
		t.Fatalf("expected 1 completed upload from server dedup, got %d", completedCount)
	}

	// Verify item in queue is marked completed with existing server node UUID
	claimed, err := q.ClaimPendingUploads(10, 0, 5)
	if err != nil {
		t.Fatalf("ClaimPendingUploads failed: %v", err)
	}
	if len(claimed) != 0 {
		t.Fatalf("expected 0 pending uploads after dedup complete, got %d", len(claimed))
	}

	state, err := q.GetUploadItemByBlake3Hash(item.Blake3Hash)
	if err != nil || state == nil {
		t.Fatalf("failed to get upload item: %v", err)
	}
	if state.Status != queue.UploadCompleted || state.NodeUUID != "existing-server-node-uuid" {
		t.Fatalf("unexpected state after server dedup: %+v", state)
	}
}

// TestSyncUploads_DeduplicatedHashMismatch_NotEligibleForReclaim (issue #401):
// A DEDUPLICATED upload response carrying a different BLAKE3 hash (or an empty one)
// is accepted by SyncUploads and completes the upload item with the server's node UUID.
// However, because the server's stored hash differs from the local BLAKE3 recorded at ingest,
// a subsequent SafeSpaceReclaim check must consider the local file ineligible for deletion.
func TestSyncUploads_DeduplicatedHashMismatch_NotEligibleForReclaim(t *testing.T) {
	cases := map[string]struct {
		uploadStatus string
		serverHash   string
		wantReason   string
	}{
		"different hash": {uploadStatus: "DEDUPLICATED", serverHash: "0000000000000000000000000000000000000000000000000000000000000000", wantReason: ReasonHashMismatch},
		"empty hash":     {uploadStatus: "DEDUPLICATED", serverHash: "", wantReason: ReasonNoServerHash},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			tempDir := t.TempDir()
			dbPath := filepath.Join(tempDir, "engine_dedup_mismatch.db")
			q, err := queue.Open(dbPath)
			if err != nil {
				t.Fatalf("failed to open queue: %v", err)
			}
			defer q.Close()

			const nodeUUID = "dedup-node-uuid-401"
			const localID = "local_uri_dedup_401"

			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch r.URL.Path {
				case "/api/v1/agent/upload":
					w.WriteHeader(http.StatusOK)
					_ = json.NewEncoder(w).Encode(client.UploadResponse{
						OK:         true,
						NodeUUID:   nodeUUID,
						Status:     tc.uploadStatus,
						Blake3Hash: tc.serverHash,
					})
				case "/api/v1/agent/node-status":
					_ = json.NewEncoder(w).Encode(client.NodeStatusResponse{
						Statuses: []client.NodeStatusItem{{
							NodeUUID:       nodeUUID,
							Found:          true,
							Verified:       true,
							Tier:           ReclaimTier,
							LifecycleState: "ACTIVE",
							FullHash:       tc.serverHash,
						}},
					})
				default:
					http.NotFound(w, r)
				}
			}))
			defer server.Close()

			c := client.New(client.Config{BaseURL: server.URL, APIKey: "test", AgentID: "pixel"})
			eng := New(q, c)

			testFilePath := filepath.Join(tempDir, "PXL_DEDUP_MISMATCH.dng")
			if err := os.WriteFile(testFilePath, []byte("dedup mismatch bytes"), 0644); err != nil {
				t.Fatalf("failed to write test file: %v", err)
			}
			info, err := os.Stat(testFilePath)
			if err != nil {
				t.Fatalf("stat test file: %v", err)
			}

			item, err := eng.EnqueueLocalCaptureWithBaseline(
				testFilePath, "PXL_DEDUP_MISMATCH.dng", 1724000000, localID, "", "",
				LocalFileState{SizeBytes: info.Size(), ModifiedUnix: info.ModTime().Unix()},
			)
			if err != nil {
				t.Fatalf("EnqueueLocalCaptureWithBaseline failed: %v", err)
			}

			// 1. SyncUploads accepts the DEDUPLICATED answer despite the hash mismatch
			completedCount, err := eng.SyncUploads(context.Background(), 10)
			if err != nil {
				t.Fatalf("SyncUploads failed: %v", err)
			}
			if completedCount != 1 {
				t.Fatalf("expected 1 completed upload, got %d", completedCount)
			}

			// Verify upload completed with nodeUUID
			state, err := q.GetUploadItemByBlake3Hash(item.Blake3Hash)
			if err != nil || state == nil {
				t.Fatalf("failed to get upload item: %v", err)
			}
			if state.Status != queue.UploadCompleted || state.NodeUUID != nodeUUID {
				t.Fatalf("unexpected upload state: %+v", state)
			}

			// 2. SafeSpaceReclaim checks node-status and rejects local deletion due to hash mismatch or missing server hash
			verdict, err := eng.SafeSpaceReclaim(context.Background(), localID, LocalFileState{SizeBytes: info.Size(), ModifiedUnix: info.ModTime().Unix()})
			if verdict.Eligible {
				t.Fatalf("expected SafeSpaceReclaim to be ineligible, got eligible = true")
			}
			if err == nil {
				t.Fatalf("expected error from SafeSpaceReclaim, got nil")
			}
			if !strings.HasPrefix(verdict.Reason, tc.wantReason) {
				t.Fatalf("verdict.Reason = %q, want prefix %q", verdict.Reason, tc.wantReason)
			}

			offloaded, err := q.IsMediaOffloaded(localID)
			if err != nil {
				t.Fatalf("IsMediaOffloaded failed: %v", err)
			}
			if offloaded {
				t.Fatalf("offloaded flag is true, expected false (file must not be marked safe to delete)")
			}
		})
	}
}

// TestSyncUploads_CancelFlagHonored: B.2.2 — calling SetCancelFlag
// mid-batch causes SyncUploads to stop at the next per-item checkpoint.
// The shell's SetCancelFlag is the cancellation mechanism; SyncUploads
// returns 0 completed and no error (the cancel is a soft signal — the
// shell can re-invoke SyncUploads to resume).
func TestSyncUploads_CancelFlagHonored(t *testing.T) {
	tempDir := t.TempDir()
	dbPath := filepath.Join(tempDir, "engine_cancel_test.db")
	q, err := queue.Open(dbPath)
	if err != nil {
		t.Fatalf("open queue: %v", err)
	}
	defer q.Close()

	// Enqueue 3 items. No server needed because we cancel before the
	// first HTTP request.
	for i := 0; i < 3; i++ {
		_, err := q.EnqueueUpload(&queue.UploadItem{
			LocalPath:      "/sdcard/DCIM/file.dng",
			TargetFilename: "file.dng",
			Blake3Hash:     "b3cancel",
		})
		if err != nil {
			t.Fatalf("EnqueueUpload: %v", err)
		}
	}

	// Pre-set the in-process cancel flag; the engine's SyncUploads
	// swaps it back to false at the start of the batch, then observes
	// the captured value and returns 0 with no items claimed.
	eng := New(q, nil)
	eng.RequestCancel()
	count, err := eng.SyncUploads(context.Background(), 10)
	if err != nil {
		t.Fatalf("SyncUploads: %v", err)
	}
	if count != 0 {
		t.Fatalf("expected 0 completed before cancel, got %d", count)
	}
	// Items should still be PENDING (claim filtered by cancel flag).
	if pending, _ := q.CountPendingUploads(); pending != 3 {
		t.Fatalf("expected 3 pending, got %d (cancel should not have claimed anything)", pending)
	}
}

// TestSyncUploads_CancelDoesNotStallNextBatch: B.2.2 — after a
// SetCancelFlag, the next SyncBatch must reset the flag and process
// items normally. Without the reset, the cancel would be permanent
// and every subsequent SyncBatch would claim zero rows.
func TestSyncUploads_CancelDoesNotStallNextBatch(t *testing.T) {
	tempDir := t.TempDir()
	dbPath := filepath.Join(tempDir, "engine_resume_test.db")
	q, err := queue.Open(dbPath)
	if err != nil {
		t.Fatalf("open queue: %v", err)
	}
	defer q.Close()

	var uploads int
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/v1/agent/upload" {
			uploads++
			w.WriteHeader(http.StatusCreated)
			_ = json.NewEncoder(w).Encode(client.UploadResponse{
				OK:         true,
				NodeUUID:   "resume-node-1",
				Status:     "UPLOADED",
				Blake3Hash: r.Header.Get("X-Blake3-Hash"),
			})
		} else {
			http.NotFound(w, r)
		}
	}))
	defer server.Close()

	c := client.New(client.Config{BaseURL: server.URL, APIKey: "k", AgentID: "a"})
	eng := New(q, c)

	testFilePath := filepath.Join(tempDir, "PXL_RESUME.dng")
	if err := os.WriteFile(testFilePath, []byte("resume"), 0644); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	if _, err := eng.EnqueueLocalCapture(testFilePath, "PXL_RESUME.dng", 1724000000, "local_uri_resume", "", ""); err != nil {
		t.Fatalf("EnqueueLocalCapture: %v", err)
	}

	// 1) Cancel before the first sync.
	eng.RequestCancel()
	first, err := eng.SyncUploads(context.Background(), 10)
	if err != nil {
		t.Fatalf("first SyncUploads: %v", err)
	}
	if first != 0 {
		t.Fatalf("first SyncUploads: expected 0 (cancelled), got %d", first)
	}
	if uploads != 0 {
		t.Fatalf("server saw %d uploads after cancel, want 0", uploads)
	}

	// 2) Next SyncBatch — engine resets the flag and processes the
	// item. Without the reset, this would still be 0.
	second, err := eng.SyncUploads(context.Background(), 10)
	if err != nil {
		t.Fatalf("second SyncUploads: %v", err)
	}
	if second != 1 {
		t.Fatalf("second SyncUploads: expected 1 (resumed), got %d", second)
	}
	if uploads != 1 {
		t.Fatalf("server saw %d uploads after resume, want 1", uploads)
	}
}

// TestSyncUploads_DedupNoNodeUUID_HardFailure: B.2.6 — server
// returns 409 with no nodeUuid; the engine must NOT mark the item
// complete (the audit's "asset permanently orphaned" failure mode).
func TestSyncUploads_DedupNoNodeUUID_HardFailure(t *testing.T) {
	tempDir := t.TempDir()
	dbPath := filepath.Join(tempDir, "engine_dedup_empty_test.db")
	q, err := queue.Open(dbPath)
	if err != nil {
		t.Fatalf("open queue: %v", err)
	}
	defer q.Close()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusConflict)
		_, _ = w.Write([]byte(`{"error":"duplicate"}`))
	}))
	defer server.Close()

	c := client.New(client.Config{BaseURL: server.URL, APIKey: "k", AgentID: "a"})
	eng := New(q, c)

	testFilePath := filepath.Join(tempDir, "PXL_DEDUP_EMPTY.dng")
	if err := os.WriteFile(testFilePath, []byte("payload"), 0644); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	item, err := eng.EnqueueLocalCapture(testFilePath, "PXL_DEDUP_EMPTY.dng", 1724000000, "local_uri_dup_empty", "", "")
	if err != nil {
		t.Fatalf("EnqueueLocalCapture: %v", err)
	}

	completed, err := eng.SyncUploads(context.Background(), 10)
	if err != nil {
		t.Fatalf("SyncUploads: %v", err)
	}
	if completed != 0 {
		t.Fatalf("expected 0 completed, got %d (item should NOT be marked complete with empty nodeUUID)", completed)
	}

	// Confirm the item is still PENDING (retry path), not COMPLETED.
	state, err := q.GetUploadItemByBlake3Hash(item.Blake3Hash)
	if err != nil || state == nil {
		t.Fatalf("GetUploadItemByBlake3Hash: %v", err)
	}
	if state.Status == queue.UploadCompleted {
		t.Fatalf("item is COMPLETED but 409 had no nodeUuid: %+v", state)
	}
}

// TestSyncUploads_Conflict409_RecordsNodeUUIDOnLocalMedia: when the upload
// itself is answered with the server's 409 dedup (the check-content
// pre-screen missed), the local media row must learn the existing node's
// UUID just as it does on the pre-screen and 201 paths. Without it the
// item's lineage events and Safe Space reclaim can never resolve a node.
func TestSyncUploads_Conflict409_RecordsNodeUUIDOnLocalMedia(t *testing.T) {
	tempDir := t.TempDir()
	q, err := queue.Open(filepath.Join(tempDir, "engine_409_node_test.db"))
	if err != nil {
		t.Fatalf("open queue: %v", err)
	}
	defer q.Close()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/v1/agent/upload" {
			_, _ = io.ReadAll(r.Body)
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusConflict)
			_ = json.NewEncoder(w).Encode(client.UploadResponse{
				NodeUUID: "existing-node-409",
				FilePath: "/storage/archive/PXL_409.dng",
			})
			return
		}
		// check-content (and anything else) misses, so the item is
		// streamed and the dedup answer comes from the upload itself.
		http.NotFound(w, r)
	}))
	defer server.Close()

	c := client.New(client.Config{BaseURL: server.URL, APIKey: "k", AgentID: "a"})
	eng := New(q, c)

	testFilePath := filepath.Join(tempDir, "PXL_409.dng")
	if err := os.WriteFile(testFilePath, []byte("409 dedup bytes"), 0644); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	const localID = "content://media/external/images/media/409"
	item, err := eng.EnqueueLocalCapture(testFilePath, "PXL_409.dng", 1724000000, localID, "", "")
	if err != nil {
		t.Fatalf("EnqueueLocalCapture: %v", err)
	}

	before, err := q.GetMediaByLocalID(localID)
	if err != nil {
		t.Fatalf("GetMediaByLocalID before sync: %v", err)
	}
	if before.NodeUUID != "" {
		t.Fatalf("precondition: local media row already has node %q", before.NodeUUID)
	}

	completed, err := eng.SyncUploads(context.Background(), 10)
	if err != nil {
		t.Fatalf("SyncUploads: %v", err)
	}
	if completed != 1 {
		t.Fatalf("expected the 409 dedup to complete the item, got %d completed", completed)
	}

	up, err := q.GetUploadItemByBlake3Hash(item.Blake3Hash)
	if err != nil || up == nil {
		t.Fatalf("GetUploadItemByBlake3Hash: %v", err)
	}
	if up.Status != queue.UploadCompleted || up.NodeUUID != "existing-node-409" {
		t.Fatalf("upload row after 409 dedup: %+v", up)
	}

	after, err := q.GetMediaByLocalID(localID)
	if err != nil {
		t.Fatalf("GetMediaByLocalID after sync: %v", err)
	}
	if after.NodeUUID != "existing-node-409" {
		t.Fatalf("local media row node = %q, want existing-node-409 (409 dedup must record it)", after.NodeUUID)
	}
}

func TestSyncUploads_CameraModel(t *testing.T) {
	const agentID = "dev-pairing"
	const unsafeModel = "\x00 \tSony/A\\7....IV\x7f \x00"
	const safeModel = "Sony-A-7.IV"
	longModel := strings.Repeat("α", 64)
	for _, tc := range []struct {
		name        string
		model       string
		legacyModel string
		want        string
	}{
		{name: "unknown"},
		{name: "known", model: "Canon EOS R6", want: "Canon EOS R6"},
		{name: "legacy pairing name", legacyModel: agentID},
		{name: "sanitized at enqueue", model: unsafeModel, want: safeModel},
		{name: "sanitized at upload", legacyModel: unsafeModel, want: safeModel},
		{name: "limited to 64 characters", model: longModel + "β", want: longModel},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var wantHeader []string
			if tc.want != "" {
				wantHeader = []string{tc.want}
			}
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != "/api/v1/agent/upload" {
					http.NotFound(w, r)
					return
				}
				if got := r.Header.Values("X-Camera-Model"); !slices.Equal(got, wantHeader) {
					t.Errorf("X-Camera-Model values = %q, want %q", got, wantHeader)
				}
				_, _ = io.Copy(io.Discard, r.Body)
				w.WriteHeader(http.StatusCreated)
				_ = json.NewEncoder(w).Encode(client.UploadResponse{
					OK:         true,
					NodeUUID:   "camera-model-node",
					Blake3Hash: r.Header.Get("X-Blake3-Hash"),
				})
			}))
			defer server.Close()

			dir := t.TempDir()
			q, err := queue.Open(filepath.Join(dir, "q.db"))
			if err != nil {
				t.Fatal(err)
			}
			defer q.Close()
			eng := New(q, client.New(client.Config{BaseURL: server.URL, AgentID: agentID}))
			path := filepath.Join(dir, "photo.jpg")
			if err := os.WriteFile(path, []byte("photo bytes"), 0o644); err != nil {
				t.Fatal(err)
			}
			item, err := eng.EnqueueLocalCapture(path, "photo.jpg", 1724000000, "local-photo", tc.model, "")
			if err != nil {
				t.Fatal(err)
			}
			if tc.legacyModel != "" {
				if _, err := q.DB().Exec("UPDATE upload_queue SET camera_model = ? WHERE id = ?", tc.legacyModel, item.ID); err != nil {
					t.Fatal(err)
				}
			} else if stored := uploadRow(t, q, item.ID).CameraModel; stored != tc.want {
				t.Errorf("stored camera_model = %q, want %q", stored, tc.want)
			}
			if n, err := eng.SyncUploads(context.Background(), 1); err != nil || n != 1 {
				t.Fatalf("SyncUploads = %d, %v; want 1, nil", n, err)
			}
		})
	}
}

func TestSyncUploads_BackgroundPreScreen(t *testing.T) {
	tempDir := t.TempDir()
	dbPath := filepath.Join(tempDir, "engine_prescreen_test.db")
	q, err := queue.Open(dbPath)
	if err != nil {
		t.Fatalf("open queue: %v", err)
	}
	defer q.Close()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/v1/agent/check-content" {
			_ = json.NewEncoder(w).Encode(client.ContentCheckResult{
				Found:    true,
				NodeUUID: "prescreened-node-uuid-123",
			})
			return
		}
		http.NotFound(w, r)
	}))
	defer server.Close()

	c := client.New(client.Config{BaseURL: server.URL, APIKey: "k", AgentID: "a"})
	eng := New(q, c)

	testFilePath := filepath.Join(tempDir, "PXL_PRESCREEN.dng")
	if err := os.WriteFile(testFilePath, []byte("prescreen bytes"), 0644); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}

	item, err := eng.EnqueueLocalCapture(testFilePath, "PXL_PRESCREEN.dng", 1724000000, "local_uri_prescreen", "", "")
	if err != nil {
		t.Fatalf("EnqueueLocalCapture: %v", err)
	}

	// Local enqueue is fast and PENDING
	if item.Status != queue.UploadPending {
		t.Fatalf("expected Status PENDING on enqueue, got %s", item.Status)
	}

	// Background sync runs pre-screen and marks completed without streaming bytes
	completedCount, err := eng.SyncUploads(context.Background(), 10)
	if err != nil || completedCount != 1 {
		t.Fatalf("SyncUploads failed: %v, count=%d", err, completedCount)
	}

	// Verify upload item in queue is completed
	state, err := q.GetUploadItemByBlake3Hash(item.Blake3Hash)
	if err != nil || state == nil {
		t.Fatalf("GetUploadItemByBlake3Hash failed: %v", err)
	}
	if state.Status != queue.UploadCompleted || state.NodeUUID != "prescreened-node-uuid-123" {
		t.Fatalf("unexpected upload state after background pre-screen: %+v", state)
	}
}

func TestSyncUploads_BackgroundPreScreen_MarkCompleteError(t *testing.T) {
	tempDir := t.TempDir()
	dbPath := filepath.Join(tempDir, "engine_prescreen_err_test.db")
	q, err := queue.Open(dbPath)
	if err != nil {
		t.Fatalf("open queue: %v", err)
	}
	defer q.Close()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/v1/agent/check-content" {
			_ = json.NewEncoder(w).Encode(client.ContentCheckResult{
				Found:    true,
				NodeUUID: "prescreened-node-uuid-123",
			})
			return
		}
		http.NotFound(w, r)
	}))
	defer server.Close()

	c := client.New(client.Config{BaseURL: server.URL, APIKey: "k", AgentID: "a"})
	eng := New(q, c)
	eng.markUploadComplete = func(int64, string) error {
		return errors.New("simulated db error")
	}

	testFilePath := filepath.Join(tempDir, "PXL_PRESCREEN_ERR.dng")
	if err := os.WriteFile(testFilePath, []byte("prescreen bytes"), 0644); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}

	item, err := eng.EnqueueLocalCapture(testFilePath, "PXL_PRESCREEN_ERR.dng", 1724000000, "local_uri_prescreen_err", "", "")
	if err != nil {
		t.Fatalf("EnqueueLocalCapture: %v", err)
	}

	completedCount, err := eng.SyncUploads(context.Background(), 10)
	if err != nil {
		t.Fatalf("SyncUploads returned unexpected error: %v", err)
	}
	if completedCount != 0 {
		t.Fatalf("expected 0 completed uploads when MarkUploadComplete fails, got %d", completedCount)
	}

	state, err := q.GetUploadItemByBlake3Hash(item.Blake3Hash)
	if err != nil || state == nil {
		t.Fatalf("GetUploadItemByBlake3Hash failed: %v", err)
	}
	if state.Status != queue.UploadPending {
		t.Fatalf("expected row to be released back to PENDING, got %s", state.Status)
	}
	if state.LastAttemptUnix != 0 {
		t.Fatalf("expected LastAttemptUnix 0 on released row so next sync can claim it, got %d", state.LastAttemptUnix)
	}
	if state.RetryCount != 0 {
		t.Fatalf("expected RetryCount 0 on released row, got %d", state.RetryCount)
	}

	// Next sync re-claims the released row and completes it once DB writes succeed.
	eng.markUploadComplete = nil
	completedCount, err = eng.SyncUploads(context.Background(), 10)
	if err != nil {
		t.Fatalf("second SyncUploads returned unexpected error: %v", err)
	}
	if completedCount != 1 {
		t.Fatalf("expected 1 completed upload on retry sync, got %d", completedCount)
	}
	state, err = q.GetUploadItemByBlake3Hash(item.Blake3Hash)
	if err != nil || state == nil {
		t.Fatalf("GetUploadItemByBlake3Hash after retry failed: %v", err)
	}
	if state.Status != queue.UploadCompleted {
		t.Fatalf("expected row to be COMPLETED on retry sync, got %s", state.Status)
	}
}
