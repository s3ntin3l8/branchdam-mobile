package engine

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/hasher"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// isNotFoundErr reports whether err is the (database/sql).ErrNoRows
// sentinel from a missing-row scan. The engine treats "not found" as
// a normal "ineligible" outcome (no error) so the branchdam FFI
// surface can distinguish it from "ineligible, server said no".
func isNotFoundErr(err error) bool {
	return errors.Is(err, sql.ErrNoRows)
}

// ErrLocalFlagSetFailed is wrapped by the engine's SafeSpaceReclaim
// when the local SetMediaOffloaded write fails. The branchdam FFI
// surface matches on this sentinel (via errors.Is) to distinguish
// transient local-DB failures from genuine ineligible verdicts —
// without depending on the error message string.
var ErrLocalFlagSetFailed = errors.New("local flag set failed")

// ErrLocalReadFailed is wrapped by the engine's SafeSpaceReclaim
// when the local state-lookup fails with a non-ErrNoRows DB error
// (e.g. SQLITE_BUSY, corruption). The FFI surface maps this to
// DB_ERROR (transient, retry) — distinct from the ineligible
// verdict that an ErrNoRows "not found" produces.
var ErrLocalReadFailed = errors.New("local read failed")

type ActiveUploadProgress struct {
	ID               int64   `json:"id"`
	Filename         string  `json:"filename"`
	BytesSent        int64   `json:"bytesSent"`
	TotalBytes       int64   `json:"totalBytes"`
	SpeedBytesPerSec float64 `json:"speedBytesPerSec"`
	ItemIndex        int     `json:"itemIndex"`
	TotalItems       int     `json:"totalItems"`
}

type Engine struct {
	q *queue.Queue
	c *client.Client

	// cancelRequested is an atomic flag that the shell's SetCancelFlag
	// (via the branchdam FFI) sets and SyncUploads / SyncEvents read
	// + reset when they start. In-process atomic (not a
	// SQLite column) so a cancel is never persisted — persisting it
	// was the critical bug Hermes flagged in B.2.2.
	cancelRequested atomic.Bool

	// syncMu serialises SyncUploads / SyncEvents within the process, so
	// while one runs every IN_PROGRESS row it did not claim is an orphan.
	syncMu sync.Mutex

	// uploadRecordMu keeps dedup lookup, upload insertion and local media
	// recording together with completion, which publishes the node UUID.
	uploadRecordMu sync.Mutex

	// inflightCancel cancels the upload currently streaming, so
	// RequestCancel stops it mid-body rather than after it finishes.
	inflightMu     sync.Mutex
	inflightCancel context.CancelFunc

	// uploadBudget overrides UploadBudget; tests only.
	uploadBudget func(sizeBytes int64) time.Duration

	// hashSizeLimit overrides maxEnqueueFileBytes; tests only.
	hashSizeLimit int64

	// importReportInterval overrides importReportInterval; tests only.
	importReportInterval time.Duration

	// tusThreshold overrides tusThresholdBytes; tests only.
	tusThreshold int64

	// telemetry holds the shell's device figures; telemetryInterval
	// overrides telemetryInterval (tests only).
	telemetry         telemetryState
	telemetryInterval time.Duration

	// markUploadComplete overrides e.q.MarkUploadComplete; tests only.
	markUploadComplete func(id int64, nodeUUID string) error

	// space is the pause for a full server disk (serverspace.go).
	space serverSpaceState

	activeMu         sync.Mutex
	activeUpload     *ActiveUploadProgress
	lastProgressTime time.Time
	lastProgressSent int64
}

func (e *Engine) setActiveUpload(id int64, filename string, totalBytes int64, itemIndex int, totalItems int) {
	e.activeMu.Lock()
	defer e.activeMu.Unlock()
	now := time.Now()
	e.activeUpload = &ActiveUploadProgress{
		ID:               id,
		Filename:         filename,
		BytesSent:        0,
		TotalBytes:       totalBytes,
		SpeedBytesPerSec: 0,
		ItemIndex:        itemIndex,
		TotalItems:       totalItems,
	}
	e.lastProgressTime = now
	e.lastProgressSent = -1
}

func (e *Engine) updateActiveUploadProgress(bytesSent int64, totalBytes int64) {
	e.activeMu.Lock()
	defer e.activeMu.Unlock()
	if e.activeUpload == nil {
		return
	}
	now := time.Now()
	if e.lastProgressSent < 0 {
		e.lastProgressTime = now
		e.lastProgressSent = bytesSent
	} else {
		dt := now.Sub(e.lastProgressTime).Seconds()
		if dt >= 0.2 {
			dBytes := bytesSent - e.lastProgressSent
			if dBytes > 0 && dt > 0 {
				e.activeUpload.SpeedBytesPerSec = float64(dBytes) / dt
			}
			e.lastProgressTime = now
			e.lastProgressSent = bytesSent
		}
	}
	e.activeUpload.BytesSent = bytesSent
	if totalBytes > 0 {
		e.activeUpload.TotalBytes = totalBytes
	}
}

func (e *Engine) clearActiveUpload() {
	e.activeMu.Lock()
	defer e.activeMu.Unlock()
	e.activeUpload = nil
}

func (e *Engine) GetActiveUploadProgress() (*ActiveUploadProgress, error) {
	e.activeMu.Lock()
	defer e.activeMu.Unlock()
	if e.activeUpload == nil {
		return nil, nil
	}
	cp := *e.activeUpload
	return &cp, nil
}

// RequestCancel sets the in-process cancel flag and aborts the upload
// currently streaming, if any. The running SyncUploads / SyncEvents call
// observes it, returns every row it had claimed but not finished to
// PENDING, and returns the partial-sync counts with a nil error (unless the
// context has also ended). The flag stays set until the next SyncUploads /
// SyncEvents call starts; that call consumes it and does nothing.
func (e *Engine) RequestCancel() {
	e.cancelRequested.Store(true)
	e.inflightMu.Lock()
	cancel := e.inflightCancel
	e.inflightMu.Unlock()
	if cancel != nil {
		cancel()
	}
}

type SafeSpaceCandidate struct {
	LocalID        string `json:"localId"`
	NodeUUID       string `json:"nodeUuid"`
	Blake3Hash     string `json:"blake3Hash"`
	IsVerified     bool   `json:"isVerified"`
	IsEligible     bool   `json:"isEligible"`
	Tier           string `json:"tier"`
	LifecycleState string `json:"lifecycleState"`
	// Reason names the first reclaim gate the candidate failed. Empty
	// when IsEligible is true.
	Reason string `json:"reason,omitempty"`
}

// ReclaimTier is the only server storage tier whose copy authorises
// deleting the phone's original: the Tier-3 master archive. The server's
// tiers are TIER0_LOCAL_STAGING, TIER1_LOCAL_SCRATCH, TIER2_EXPORTS,
// TIER3_MASTER_ARCHIVE and PROJECTS; none but Tier 3 is a durable master.
const ReclaimTier = "TIER3_MASTER_ARCHIVE"

// reclaimLiveLifecycleStates are the server lifecycle states in which the
// archived master still exists and is reachable -- the same "live"
// definition the server's node-status endpoint and edge views use.
// TRASHED, MISSING and ARCHIVED (superseded) masters must never authorise a
// reclaim: deleting the phone copy would leave no live copy anywhere.
var reclaimLiveLifecycleStates = map[string]bool{
	"ACTIVE": true,
	"HIDDEN": true,
}

// Reclaim reason codes for the content-identity gate (#217). Each is the
// leading token of the Reason string the shells display verbatim, matching
// the "<gate>: <detail>" shape of the other reclaim reasons.
const (
	// ReasonNoServerHash: node-status returned no usable hash, so the
	// server's copy cannot be proven to be these bytes.
	ReasonNoServerHash = "no-server-hash"
	// ReasonHashMismatch: the selected server hash differs
	// from the BLAKE3 recorded locally at ingest.
	ReasonHashMismatch = "hash-mismatch"
	// ReasonNoLocalHash: queue.db holds no BLAKE3 for this item, so there
	// is nothing to compare the server hash against.
	ReasonNoLocalHash = "no-local-hash"
	// ReasonLocalChanged: the local item's current size or modification
	// time, as the shell read it just before the reclaim, differs from the
	// baseline recorded with its BLAKE3. Its bytes may have been replaced
	// since upload, so the recorded hash no longer proves the server holds
	// them (issue #229).
	ReasonLocalChanged = "local-changed"
	// ReasonNoLocalBaseline: queue.db holds no size or modification time
	// for this item (recorded before the baseline existed, or by a shell
	// that supplied none), so a change since upload cannot be ruled out.
	ReasonNoLocalBaseline = "no-local-baseline"
)

// LocalFileState is a local media item's size and modification time (unix
// seconds) as the shell reads them from the platform media store (Android
// MediaStore SIZE / DATE_MODIFIED, iOS PHAsset modificationDate, else creationDate). The core
// cannot open the original on either platform -- it only ever sees a staged
// copy -- so the shell supplies it: at enqueue, recorded as the reclaim
// baseline next to the BLAKE3, and again immediately before a reclaim
// deletes the item. A zero field means the platform does not report it.
type LocalFileState struct {
	SizeBytes    int64
	ModifiedUnix int64
}

// localChangedReason compares the state the shell read just before a
// reclaim (current) with the baseline recorded with the item's BLAKE3 and
// returns "" when the item is provably unchanged, or a reason otherwise.
// This mirrors branchdam-agent's prune, which re-checks disk size and
// mtime immediately before deleting: the BLAKE3 in queue.db describes the
// bytes at enqueue, and a localID whose bytes were replaced in place since
// would otherwise be deleted on the strength of a stale-but-matching hash.
// Each field the baseline recorded (non-zero) must match exactly; a row
// with no baseline at all is kept.
func localChangedReason(recorded *queue.LocalMediaState, current LocalFileState) string {
	if recorded.SizeBytes <= 0 && recorded.ModifiedUnix <= 0 {
		return ReasonNoLocalBaseline + ": no size or modification time recorded locally"
	}
	if recorded.SizeBytes > 0 && current.SizeBytes != recorded.SizeBytes {
		return fmt.Sprintf("%s: size %d differs from %d recorded at enqueue", ReasonLocalChanged, current.SizeBytes, recorded.SizeBytes)
	}
	if recorded.ModifiedUnix > 0 && current.ModifiedUnix != recorded.ModifiedUnix {
		return fmt.Sprintf("%s: modification time %d differs from %d recorded at enqueue", ReasonLocalChanged, current.ModifiedUnix, recorded.ModifiedUnix)
	}
	return ""
}

// reclaimIneligibleReason evaluates one node-status entry against every
// reclaim gate and returns "" when the local original may be deleted, or a
// reason naming the first gate that failed otherwise. Gates, in order:
// found on the server, hash-verified, on the Tier-3 master archive, in a
// live lifecycle state (ACTIVE or HIDDEN), and a case-insensitive match
// between the BLAKE3 recorded in queue.db at ingest and the server's
// ingestFullHash (or fullHash if blank). A missing hash on either side
// keeps the file.
func reclaimIneligibleReason(st client.NodeStatusItem, localHash string) string {
	serverHash, hashField := strings.TrimSpace(st.FullHash), "fullHash"
	if ingestHash := strings.TrimSpace(st.IngestFullHash); ingestHash != "" {
		serverHash, hashField = ingestHash, "ingestFullHash"
	}
	localHash = strings.TrimSpace(localHash)
	switch {
	case !st.Found:
		return "node not found on server"
	case !st.Verified:
		return "not verified on server"
	case st.Tier != ReclaimTier:
		return "tier ineligible: " + orNone(st.Tier)
	case !reclaimLiveLifecycleStates[st.LifecycleState]:
		return "lifecycle ineligible: " + orNone(st.LifecycleState)
	case serverHash == "":
		return ReasonNoServerHash + ": server returned no " + hashField
	case localHash == "":
		return ReasonNoLocalHash + ": no BLAKE3 hash recorded locally"
	case !strings.EqualFold(serverHash, localHash):
		return ReasonHashMismatch + ": server " + hashField + " differs from local hash"
	}
	return ""
}

func orNone(v string) string {
	if v == "" {
		return "<none>"
	}
	return v
}

// SafeSpaceVerdict is the engine's per-candidate verdict. Reason is
// empty when Eligible is true.
type SafeSpaceVerdict struct {
	LocalID  string
	Eligible bool
	Reason   string
}

// New also records which server c talks to in q: every successful handshake
// updates it (see queue.NoteServer).
func New(q *queue.Queue, c *client.Client) *Engine {
	if q != nil && c != nil {
		if err := q.SeedPairingKey(c.CurrentKey()); err != nil {
			slog.Warn("engine: recording the pairing failed", "err", err)
		}
		c.SetServerObserver(func(serverID, apiKey string) {
			if err := q.NoteServer(serverID, apiKey); err != nil {
				slog.Warn("engine: recording the server id failed", "err", err)
			}
		})
	}
	return &Engine{
		q: q,
		c: c,
	}
}

// EnqueueLocalCapture reads a local media file, calculates hashes, records local state, and queues for upload.
// It records no reclaim baseline; see EnqueueLocalCaptureWithBaseline.
func (e *Engine) EnqueueLocalCapture(localPath, filename string, capturedAtUnix int64, localID string, cameraModel, sourcePathHash string) (*queue.UploadItem, error) {
	return e.EnqueueLocalCaptureWithBaseline(localPath, filename, capturedAtUnix, localID, cameraModel, sourcePathHash, LocalFileState{})
}

// EnqueueLocalCaptureWithBaseline is EnqueueLocalCapture that also records
// baseline -- the original item's media-store size and modification time,
// read by the shell before it staged the bytes at localPath -- next to the
// BLAKE3 for localID. SafeSpaceReclaim compares it with the item's state
// just before deletion. Reading it before staging keeps the order
// fail-safe: a change between the read and the copy leaves the baseline
// describing the older bytes, so the reclaim sees a mismatch and keeps.
func (e *Engine) EnqueueLocalCaptureWithBaseline(localPath, filename string, capturedAtUnix int64, localID string, cameraModel, sourcePathHash string, baseline LocalFileState) (*queue.UploadItem, error) {
	srcPathHash := strings.ToLower(strings.TrimSpace(sourcePathHash))
	if srcPathHash != "" {
		if len(srcPathHash) != 64 || !client.IsLowerHex(srcPathHash) {
			return nil, &client.ClientError{
				Code:    client.CodeInvalidInput,
				Message: fmt.Sprintf("invalid sourcePathHash %q: must be 64 lowercase hex characters", sourcePathHash),
			}
		}
	}

	// B.2.5: Stat before Open so a missing-file failure surfaces with
	// the canonical IO_ERROR code at the FFI boundary rather than a
	// generic open error.
	//
	// The path crosses the FFI boundary from the native shell, so it is
	// not necessarily a file. A FIFO (or a device node) is the dangerous
	// case: opening a FIFO read-only blocks until some process opens the
	// write end, which would pin one of the shell's two query threads for
	// good. Stat does not block on a FIFO, so the check comes first, and
	// the open is non-blocking where the platform supports it.
	info, err := os.Stat(localPath)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, &client.ClientError{
				Code:    client.CodeIOError,
				Message: fmt.Sprintf("local file does not exist: %s", localPath),
				Cause:   err,
			}
		}
		return nil, &client.ClientError{
			Code:    client.CodeIOError,
			Message: fmt.Sprintf("stat local file: %v", err),
			Cause:   err,
		}
	}
	if !info.Mode().IsRegular() {
		return nil, &client.ClientError{
			Code:    client.CodeInvalidInput,
			Message: fmt.Sprintf("local path is not a regular file: %s", localPath),
		}
	}
	if err := e.checkHashSize(localPath, info.Size()); err != nil {
		return nil, err
	}

	file, err := os.OpenFile(localPath, os.O_RDONLY|openFlagsNonblock, 0)
	if err != nil {
		return nil, &client.ClientError{
			Code:    client.CodeIOError,
			Message: fmt.Sprintf("open local file: %v", err),
			Cause:   err,
		}
	}
	// B.2.5: defer close before the first non-error return.
	defer file.Close()

	// The check above is about the PATH; this one is about the file that
	// was actually opened, which is what will be hashed.
	opened, err := file.Stat()
	if err != nil {
		return nil, &client.ClientError{
			Code:    client.CodeIOError,
			Message: fmt.Sprintf("stat local file: %v", err),
			Cause:   err,
		}
	}
	if !opened.Mode().IsRegular() {
		return nil, &client.ClientError{
			Code:    client.CodeInvalidInput,
			Message: fmt.Sprintf("local path is not a regular file: %s", localPath),
		}
	}
	if err := e.checkHashSize(localPath, opened.Size()); err != nil {
		return nil, err
	}

	fastHash, fullHash, sizeBytes, mtime, err := hashOpenFile(file)
	if err != nil {
		return nil, &client.ClientError{
			Code:    client.CodeIOError,
			Message: fmt.Sprintf("hash local file: %v", err),
			Cause:   err,
		}
	}

	// The item localPath belongs to. A new upload row records it as its
	// owner, and so does a row repointed at localPath, so that a later change
	// to the file moves only this item (see queue.UpdateUploadContent).
	if srcPathHash == "" {
		if localID != "" {
			// Stable across iOS app launches where sandbox container UUID changes
			h := sha256.Sum256([]byte(localID))
			srcPathHash = hex.EncodeToString(h[:])
		} else if localPath != "" {
			h := sha256.Sum256([]byte(localPath))
			srcPathHash = hex.EncodeToString(h[:])
		}
	}

	e.uploadRecordMu.Lock()
	defer e.uploadRecordMu.Unlock()

	// Reset any previous FAILED entry for this file so re-enqueueing recovers it
	_ = e.q.ResetUploadByBlake3Hash(fullHash, localPath, srcPathHash, sizeBytes, mtime)

	// A confirmed "upload again" of an item the server trashed.
	forced := false
	if localID != "" {
		forced, _ = e.q.ConsumeReupload(localID)
	}

	// Dedup gate: check if this blake3Hash is already queued or uploaded
	if existing, err := e.q.GetUploadItemByBlake3Hash(fullHash); err == nil && existing != nil {
		recordNode := existing.NodeUUID
		requeued, err := e.requeueIfNeeded(existing, forced, localPath, srcPathHash, sizeBytes, mtime)
		if err != nil {
			return nil, err
		}
		if requeued != nil {
			existing, recordNode = requeued, ""
		}
		// A queued row whose file is gone (the staged copy was removed, or
		// its directory moved) would fail every attempt: send this copy
		// instead. A copy that still opens is kept.
		if existing.Status == queue.UploadPending && !opensAsRegularFile(existing.LocalPath) {
			if err := e.q.RepointPendingUpload(existing.ID, localPath, srcPathHash, sizeBytes, mtime); err != nil {
				return nil, err
			}
			refreshed, err := e.q.GetUploadItem(existing.ID)
			if err != nil {
				return nil, fmt.Errorf("read repointed upload: %w", err)
			}
			existing = refreshed
		}
		if localID != "" {
			if err := e.q.RecordLocalMediaWithBaseline(localID, recordNode, fullHash, "ACTIVE", baseline.SizeBytes, baseline.ModifiedUnix); err != nil {
				return nil, fmt.Errorf("record local media: %w", err)
			}
		}
		return existing, nil
	}

	item := &queue.UploadItem{
		LocalPath:      localPath,
		TargetFilename: filename,
		FastHash:       fastHash,
		Blake3Hash:     fullHash,
		CameraModel:    sanitizeCameraModel(cameraModel),
		SourcePathHash: srcPathHash,
		SizeBytes:      sizeBytes,
		CapturedAtUnix: capturedAtUnix,
		// Compared with the file just before upload: a change means
		// the hashes above are stale (see fileChangedSinceEnqueue).
		ModTimeUnixNano: mtime,
	}

	id, err := e.q.EnqueueUpload(item)
	if err != nil {
		return nil, fmt.Errorf("failed to enqueue upload: %w", err)
	}
	item.ID = id

	if localID != "" {
		if err := e.q.RecordLocalMediaWithBaseline(localID, "", fullHash, "ACTIVE", baseline.SizeBytes, baseline.ModifiedUnix); err != nil {
			return nil, fmt.Errorf("record local media: %w", err)
		}
	}

	return item, nil
}

// sanitizeCameraModel makes file metadata safe for the server's camera path.
func sanitizeCameraModel(model string) string {
	model = strings.Map(func(r rune) rune {
		switch {
		case unicode.IsControl(r):
			return -1
		case r == '/' || r == '\\':
			return '-'
		default:
			return r
		}
	}, model)
	for strings.Contains(model, "..") {
		model = strings.ReplaceAll(model, "..", ".")
	}
	model = strings.TrimSpace(model)
	count := 0
	for i := range model {
		if count == 64 {
			return strings.TrimSpace(model[:i])
		}
		count++
	}
	return model
}

// Retry and recovery defaults. SyncPolicy's zero value means these.
const (
	// DefaultRetryBackoffSecs is the base of the exponential retry
	// backoff: a row that was attempted before waits
	// base << retry_count seconds (capped at
	// queue.DefaultMaxRetryBackoffSecs, one hour) before it is claimed
	// again.
	DefaultRetryBackoffSecs = 10
	// DefaultMaxRetries is how many failed attempts move a row to FAILED.
	DefaultMaxRetries = 5
	// StaleClaimAge is how long a row may stay IN_PROGRESS before a sync
	// treats its claim as orphaned and hands it back. Every sync path
	// releases what it claimed before returning and syncs in one process
	// are serialised, so a row this old belongs to a sync that panicked,
	// failed to write its release, or ran in a process that died; the
	// margin keeps it far clear of any claim still being worked on.
	StaleClaimAge = 30 * time.Minute
)

// maxEnqueueFileBytes bounds the size of a file the enqueue path will
// hash.
//
// A media file is orders of magnitude below this: a photo is megabytes,
// even a long 4K ProRes clip is tens of gigabytes. The bound is not
// about legitimate media -- it is about making the work bounded. The
// hash streams the whole file, so without a cap a path that is not
// really a media file turns into an unbounded read on a phone's query
// thread. It matches the FFI surface's maxHashFileBytes.
const maxEnqueueFileBytes = 64 << 30 // 64 GiB

// Per-upload time budget. An upload is not bound by the batch deadline
// (SyncBatch's TimeoutSecs), which only stops new items from starting:
// a large video on a slow uplink would otherwise be cut off mid-stream on
// every attempt and burn its retries without ever finishing. Instead each
// upload gets UploadBaseBudget plus the time its size takes at
// UploadMinThroughputBytesPerSec, or the rest of the batch deadline if
// that is later. 128 KiB/s (about 1 Mbit/s) is a conservative floor for
// a usable mobile uplink; an upload slower than that across its whole
// length counts as a failed attempt. The caller's cancellation
// (SetCancelFlag, or a cancelled context) still stops an upload at once.
const (
	UploadBaseBudget               = 2 * time.Minute
	UploadMinThroughputBytesPerSec = 128 * 1024
)

// UploadBudget returns how long one upload of sizeBytes may take.
func UploadBudget(sizeBytes int64) time.Duration {
	if sizeBytes < 0 {
		sizeBytes = 0
	}
	return UploadBaseBudget + time.Duration(sizeBytes/UploadMinThroughputBytesPerSec+1)*time.Second
}

// SyncPolicy carries the retry options of one sync. Zero fields take the
// defaults above.
type SyncPolicy struct {
	// RetryBackoffSecs is the base of the exponential retry backoff.
	RetryBackoffSecs int64
	// MaxRetries is how many failed attempts move a row to FAILED.
	MaxRetries int
}

func (p SyncPolicy) normalized() SyncPolicy {
	if p.RetryBackoffSecs <= 0 {
		p.RetryBackoffSecs = DefaultRetryBackoffSecs
	}
	if p.MaxRetries <= 0 {
		p.MaxRetries = DefaultMaxRetries
	}
	return p
}

// reclaimStaleClaims hands back rows left IN_PROGRESS for longer than
// StaleClaimAge. Best-effort: a failure is logged and the sync goes on.
func (e *Engine) reclaimStaleClaims() {
	uploads, events, err := e.q.ReclaimStaleClaims(StaleClaimAge)
	if err != nil {
		slog.Warn("engine: reclaiming stale claims failed", "err", err)
		return
	}
	if uploads > 0 || events > 0 {
		slog.Warn("engine: reclaimed orphaned IN_PROGRESS rows", "uploads", uploads, "events", events)
	}
}

// interrupted reports whether the caller asked the current sync to stop:
// SetCancelFlag, or a context that was cancelled (not merely past its
// deadline; see uploadContext).
func (e *Engine) interrupted(ctx context.Context) bool {
	return e.cancelRequested.Load() || errors.Is(ctx.Err(), context.Canceled)
}

func (e *Engine) releaseUploads(items []*queue.UploadItem) {
	if len(items) == 0 {
		return
	}
	ids := make([]int64, len(items))
	for i, it := range items {
		ids[i] = it.ID
	}
	if err := e.q.ReleaseUploads(ids); err != nil {
		// The rows stay IN_PROGRESS until the stale-claim reclaim.
		slog.Warn("engine: releasing claimed uploads failed", "count", len(ids), "err", err)
	}
}

func (e *Engine) releaseEvents(events []*queue.EventItem) {
	if len(events) == 0 {
		return
	}
	ids := make([]int64, len(events))
	for i, it := range events {
		ids[i] = it.ID
	}
	if err := e.q.ReleaseEvents(ids); err != nil {
		slog.Warn("engine: releasing claimed events failed", "count", len(ids), "err", err)
	}
}

// uploadContext derives the context one upload runs under from the batch
// context: it has its own deadline (budget, or the batch deadline if that
// is later), ignores the batch deadline expiring, and is cancelled when
// the batch context is cancelled or SetCancelFlag is called. done must be
// called once the upload returns.
func (e *Engine) uploadContext(batch context.Context, budget time.Duration) (ctx context.Context, done func()) {
	deadline := time.Now().Add(budget)
	if d, ok := batch.Deadline(); ok && d.After(deadline) {
		deadline = d
	}
	ctx, cancel := context.WithDeadline(context.WithoutCancel(batch), deadline)
	stop := context.AfterFunc(batch, func() {
		if errors.Is(batch.Err(), context.Canceled) {
			cancel()
		}
	})

	e.inflightMu.Lock()
	e.inflightCancel = cancel
	e.inflightMu.Unlock()
	// A SetCancelFlag that landed before inflightCancel was set would
	// otherwise be missed until the upload finished.
	if e.cancelRequested.Load() {
		cancel()
	}

	return ctx, func() {
		e.inflightMu.Lock()
		e.inflightCancel = nil
		e.inflightMu.Unlock()
		stop()
		cancel()
	}
}

// SyncUploads processes a batch of pending uploads with the default
// SyncPolicy. See SyncUploadsWithPolicy.
func (e *Engine) SyncUploads(ctx context.Context, batchSize int) (int, error) {
	return e.SyncUploadsWithPolicy(ctx, batchSize, SyncPolicy{})
}

// SyncUploadsWithPolicy claims a batch of pending uploads and streams them
// to the server, returning how many completed.
//
// Every claimed row leaves IN_PROGRESS before this returns. Rows the batch
// never reached, and a row whose upload was interrupted by the caller, go
// back to PENDING without using a retry; the batch context's deadline only
// stops new uploads from starting (an upload in flight runs under its own
// budget, see UploadBudget). A 401/403 from the server stops the batch the
// same way and is returned as a client.ClientError with CodeAuthFailed (the
// device must be re-paired) or CodeAccountDisabled (its owner is disabled), and no row should exhaust its retries in
// the meantime. A server that cannot be reached at all stops it the same way,
// as a NETWORK_ERROR wrapping ErrServerUnreachable (see checkReachable).
func (e *Engine) SyncUploadsWithPolicy(ctx context.Context, batchSize int, policy SyncPolicy) (_ int, retErr error) {
	if batchSize <= 0 {
		batchSize = 5
	}
	p := policy.normalized()

	// Syncs in one process run one at a time, so no claim this process
	// holds can be mistaken for an orphan by reclaimStaleClaims.
	e.syncMu.Lock()
	defer e.syncMu.Unlock()

	// B.2.2: capture + reset the cancel flag on entry. A flag already set
	// (while idle, or left over from an earlier phase) makes this call a
	// no-op; the one after it runs normally.
	cancelled := e.cancelRequested.Swap(false)

	if cancelled {
		slog.Info("engine: sync cancelled before claim")
		return 0, ctx.Err()
	}

	e.reclaimStaleClaims()

	if ok, err := e.confirmPairing(ctx); !ok {
		return 0, err
	}

	// A full server disk holds every upload back, with the queue untouched.
	if e.uploadsPausedForSpace(ctx) {
		return 0, nil
	}

	items, err := e.claimUploadsThatFit(batchSize, p)
	if err != nil {
		return 0, err
	}

	defer e.clearActiveUpload()

	// Report the batch to the server as an import run. Best effort: it
	// never changes the batch's result.
	run := e.startImportRun(items)
	defer func() {
		run.finish(client.IsAuthError(retErr) || errors.Is(retErr, ErrServerUnreachable) || (run != nil && run.allFailed()))
	}()

	completedCount := 0
	for i, item := range items {
		// B.2.2: also check the flag between items so a
		// SetCancelFlag mid-batch halts gracefully. Unstarted items
		// go back to PENDING untouched.
		if e.cancelRequested.Load() || ctx.Err() != nil {
			e.releaseUploads(items[i:])
			return completedCount, ctx.Err()
		}

		e.setActiveUpload(item.ID, item.TargetFilename, item.SizeBytes, i+1, len(items))
		run.begin(item)

		outcome, upErr := e.uploadPendingItem(ctx, item, p, run)
		e.clearActiveUpload()
		run.end(item, outcome)
		switch outcome {
		case uploadCompleted:
			completedCount++
		case uploadReleased:
			e.releaseUploads(items[i+1:])
			return completedCount, ctx.Err()
		case uploadAuthFailed, uploadUnreachable:
			e.releaseUploads(items[i+1:])
			return completedCount, upErr
		case uploadServerFull:
			e.releaseUploads(items[i+1:])
			return completedCount, nil
		}
	}

	return completedCount, nil
}

type uploadOutcome int

const (
	// uploadFailed: the attempt was recorded against the row (a retry
	// counted, or a terminal failure), or the row was handed back to
	// PENDING for the next sync without one; the batch goes on.
	uploadFailed uploadOutcome = iota
	uploadCompleted
	// uploadReleased: the caller interrupted the upload, or the batch
	// deadline passed before it started; the row is back to PENDING with
	// no retry used and the batch stops.
	uploadReleased
	// uploadAuthFailed: the server rejected the device's credentials; the
	// row is back to PENDING with no retry used and the batch stops.
	uploadAuthFailed
	// uploadServerFull: the server answered 507 STORAGE_FULL; the row is
	// back to PENDING with no retry used, uploads are paused, and the
	// batch stops.
	uploadServerFull
	// uploadUnreachable: the server gave no HTTP response; the row is back
	// to PENDING with no retry used and the batch stops.
	uploadUnreachable
)

// fileChangedSinceEnqueue reports whether the file at an upload's path no
// longer matches what was hashed at enqueue: a different size, or (on rows
// that recorded it) a different modification time.
func fileChangedSinceEnqueue(item *queue.UploadItem, info os.FileInfo) bool {
	if info.Size() != item.SizeBytes {
		return true
	}
	return item.ModTimeUnixNano != 0 && info.ModTime().UnixNano() != item.ModTimeUnixNano
}

// checkHashSize rejects a file that is too large to hash, so that hashing
// it stays bounded work. The limit is maxEnqueueFileBytes unless a test
// lowered it.
func (e *Engine) checkHashSize(localPath string, size int64) error {
	limit := int64(maxEnqueueFileBytes)
	if e.hashSizeLimit > 0 {
		limit = e.hashSizeLimit
	}
	if size <= limit {
		return nil
	}
	return &client.ClientError{
		Code:    client.CodeInvalidInput,
		Message: fmt.Sprintf("local file is too large to hash: %s (%d bytes)", localPath, size),
	}
}

// hashOpenFile hashes file from its current offset and returns the
// modification time it had before hashing. Recording the pre-hash mtime
// means a write that lands during the hash leaves a stored mtime that no
// longer matches, so the pre-upload re-stat catches it.
func hashOpenFile(file *os.File) (fastHash, fullHash string, sizeBytes, mtimeUnixNano int64, err error) {
	info, err := file.Stat()
	if err != nil {
		return "", "", 0, 0, fmt.Errorf("stat: %w", err)
	}
	fastHash, fullHash, sizeBytes, err = hasher.HashReader(file, info.Size())
	if err != nil {
		return "", "", 0, 0, err
	}
	return fastHash, fullHash, sizeBytes, info.ModTime().UnixNano(), nil
}

// refreshChangedUpload re-hashes an upload whose file changed after it was
// enqueued and records the new hashes, so the bytes are not sent with a
// stale hash the server would reject on every retry. file is rewound for
// streaming afterwards.
func (e *Engine) refreshChangedUpload(file *os.File, item *queue.UploadItem) (*queue.UploadItem, error) {
	// The re-hash is the one hash site the size bound did not reach. It
	// fires exactly when the file's size differs from the one recorded at
	// enqueue, so a path replaced with a file of ANY size would be read to
	// EOF while the batch holds the engine's read lock. Bound it the same
	// way the other two hash sites are bounded -- a one-time stall per row
	// is still a stall the sync thread pays for.
	info, err := file.Stat()
	if err != nil {
		return nil, fmt.Errorf("stat for re-hash: %w", err)
	}
	if err := e.checkHashSize(item.LocalPath, info.Size()); err != nil {
		return nil, err
	}
	fastHash, fullHash, sizeBytes, mtime, err := hashOpenFile(file)
	if err != nil {
		return nil, fmt.Errorf("re-hash: %w", err)
	}
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return nil, fmt.Errorf("rewind: %w", err)
	}
	if err := e.q.UpdateUploadContent(item.ID, fastHash, fullHash, sizeBytes, mtime); err != nil {
		return nil, fmt.Errorf("record new hashes: %w", err)
	}
	slog.Info("engine: file changed since enqueue; re-hashed before upload",
		"id", item.ID, "localPath", item.LocalPath,
		"oldSize", item.SizeBytes, "newSize", sizeBytes, "hashChanged", fullHash != item.Blake3Hash)
	refreshed := *item
	refreshed.FastHash = fastHash
	refreshed.Blake3Hash = fullHash
	refreshed.SizeBytes = sizeBytes
	refreshed.ModTimeUnixNano = mtime
	// UpdateUploadContent dropped a saved tus upload of other bytes.
	if fullHash != item.Blake3Hash {
		refreshed.TusUploadURL = ""
	}
	return &refreshed, nil
}

// preScreen asks the server whether it already holds item's content (by
// hash) and, if so, completes the row with that node and reports true so
// the payload is not streamed. A non-nil error means the server reported
// a match but MarkUploadComplete failed (the row was released back to
// PENDING). Otherwise any check error means "not known": upload anyway.
func (e *Engine) preScreen(ctx context.Context, item *queue.UploadItem) (bool, error) {
	if e.c == nil {
		return false, nil
	}
	checkRes, checkErr := e.c.CheckContent(ctx, item.FastHash, item.Blake3Hash)
	// found:false with trashed:true is content in the server's trash:
	// nothing is uploaded again, and the item reads as trashed on the server.
	trashed := checkErr == nil && !checkRes.Found && checkRes.Trashed
	if checkErr == nil && (trashed || strings.EqualFold(checkRes.LifecycleState, "TRASHED")) && e.q.IsForcedReupload(item.ID) {
		// The user confirmed uploading this again: send the bytes.
		return false, nil
	}
	if checkErr != nil || (!checkRes.Found && !trashed) || checkRes.NodeUUID == "" {
		return false, nil
	}
	slog.Info("engine: background sync pre-screen dedup — content already exists on server",
		"nodeUUID", checkRes.NodeUUID, "localPath", item.LocalPath)
	// Completing the row clears its saved tus URL, after which nothing
	// would free the partial upload's slot. DELETE never touches an
	// ingested node (branchDAM only removes the staging directory), so it
	// is safe whatever state the upload is in.
	if item.TusUploadURL != "" {
		e.deleteTusUpload(ctx, item.TusUploadURL)
	}
	if err := e.completeUpload(item, checkRes.NodeUUID); err != nil {
		// The row was handed back, so the next sync asks again.
		return false, err
	}
	if trashed || strings.EqualFold(checkRes.LifecycleState, "TRASHED") {
		e.noteUploadLifecycle(checkRes.NodeUUID, "TRASHED")
	}
	return true, nil
}

// uploadPendingItem attempts to open, re-check, pre-screen and stream
// upload a single claimed item, and records the outcome on its row. Uses a helper method
// so defer file.Close() runs cleanly per-item.
func (e *Engine) uploadPendingItem(ctx context.Context, item *queue.UploadItem, p SyncPolicy, run *importRun) (uploadOutcome, error) {
	// B.2.5: Stat before Open so a missing file surfaces as IO_ERROR.
	// An unreadable file can't have changed into other content, so the
	// server may still already hold what was hashed at enqueue.
	info, statErr := os.Stat(item.LocalPath)
	if statErr != nil {
		if done, err := e.preScreen(ctx, item); err != nil {
			return uploadFailed, err
		} else if done {
			return uploadCompleted, nil
		}
		e.failUpload(ctx, item, fmt.Sprintf("%s%v", queue.MissingFileErrorPrefix, statErr), p)
		return uploadFailed, statErr
	}

	// The path crosses the FFI boundary from the native shell, so it is
	// not necessarily a file. A FIFO (or a device node) is the dangerous
	// case: opening a FIFO read-only blocks until some process opens the
	// write end, which would hold the engine's read lock for the whole
	// batch -- the close and every later query queue behind it. Stat does
	// not block on a FIFO, so the check comes first, and the open is
	// non-blocking where the platform supports it.
	if !info.Mode().IsRegular() {
		if done, err := e.preScreen(ctx, item); err != nil {
			return uploadFailed, err
		} else if done {
			return uploadCompleted, nil
		}
		notRegular := &client.ClientError{
			Code:    client.CodeInvalidInput,
			Message: fmt.Sprintf("local path is not a regular file: %s", item.LocalPath),
		}
		e.failUpload(ctx, item, notRegular.Error(), p)
		return uploadFailed, notRegular
	}

	file, openErr := os.OpenFile(item.LocalPath, os.O_RDONLY|openFlagsNonblock, 0)
	if openErr != nil {
		if done, err := e.preScreen(ctx, item); err != nil {
			return uploadFailed, err
		} else if done {
			return uploadCompleted, nil
		}
		e.failUpload(ctx, item, fmt.Sprintf("file open failed: %v", openErr), p)
		return uploadFailed, openErr
	}
	// B.2.5: defer close inside helper method so cleanup is guaranteed.
	defer file.Close()

	// The check above is about the PATH; this one is about the file that
	// was actually opened, which is what will be uploaded.
	//
	// There is no test over this one, and there cannot be a deterministic
	// one: the case it exists for is the path being swapped for a FIFO
	// between the stat and the open, which needs a race to land. The
	// portable test that covers the same refusal (a directory instead of
	// a file) happens to be caught by the path check as well, so it does
	// not discriminate between the two. The POSIX test pins the pre-open
	// path check, which is the one with observable teeth; this one closes
	// the window the pre-open check cannot see.
	opened, openedStatErr := file.Stat()
	if openedStatErr != nil {
		if done, err := e.preScreen(ctx, item); err != nil {
			return uploadFailed, err
		} else if done {
			return uploadCompleted, nil
		}
		e.failUpload(ctx, item, fmt.Sprintf("file stat failed: %v", openedStatErr), p)
		return uploadFailed, openedStatErr
	}
	if !opened.Mode().IsRegular() {
		if done, err := e.preScreen(ctx, item); err != nil {
			return uploadFailed, err
		} else if done {
			return uploadCompleted, nil
		}
		notRegular := &client.ClientError{
			Code:    client.CodeInvalidInput,
			Message: fmt.Sprintf("local path is not a regular file: %s", item.LocalPath),
		}
		e.failUpload(ctx, item, notRegular.Error(), p)
		return uploadFailed, notRegular
	}

	if fileChangedSinceEnqueue(item, opened) {
		savedTusURL := item.TusUploadURL
		refreshed, err := e.refreshChangedUpload(file, item)
		if err != nil {
			e.failUpload(ctx, item, fmt.Sprintf("file changed since enqueue: %v", err), p)
			return uploadFailed, err
		}
		item = refreshed
		// A saved tus upload of other bytes was forgotten with the old
		// hashes; free its slot on the server too.
		if savedTusURL != "" && refreshed.TusUploadURL == "" {
			e.deleteTusUpload(ctx, savedTusURL)
		}
		e.updateActiveUploadProgress(0, item.SizeBytes)
	}

	// Runs after the re-stat so it asks about the bytes on disk now.
	if done, err := e.preScreen(ctx, item); err != nil {
		return uploadFailed, err
	} else if done {
		return uploadCompleted, nil
	}
	// The batch ran out of time (or was cancelled) before the upload
	// started: don't start one it can no longer afford.
	if e.cancelRequested.Load() || ctx.Err() != nil {
		e.releaseUploads([]*queue.UploadItem{item})
		return uploadReleased, ctx.Err()
	}

	cam := item.CameraModel
	// Older app versions stored the pairing identity when the model was missing.
	if e.c != nil && cam == e.c.AgentID() {
		cam = ""
	}

	uploadOpts := client.UploadOptions{
		CameraModel:    sanitizeCameraModel(cam),
		FastHash:       item.FastHash,
		Blake3Hash:     item.Blake3Hash,
		SourcePathHash: item.SourcePathHash,
		CapturedAtUnix: item.CapturedAtUnix,
		ProgressFn: func(bytesSent int64, totalBytes int64) {
			e.updateActiveUploadProgress(bytesSent, totalBytes)
			run.progress(bytesSent, totalBytes)
		},
	}

	budget := UploadBudget(item.SizeBytes)
	if e.uploadBudget != nil {
		budget = e.uploadBudget(item.SizeBytes)
	}
	uploadCtx, done := e.uploadContext(ctx, budget)
	defer done()
	if e.usesTus(item.SizeBytes) {
		return e.uploadViaTus(ctx, uploadCtx, file, item, uploadOpts, p)
	}
	resp, uploadErr := e.c.UploadStream(uploadCtx, file, item.SizeBytes, item.TargetFilename, uploadOpts)
	if uploadErr != nil {
		return e.handleUploadError(ctx, item, uploadErr, p)
	}

	if resp.IsDedup {
		slog.Info("engine: upload dedup — server acknowledged existing content via X-Dedup",
			"existingUUID", resp.NodeUUID, "localPath", item.LocalPath)
	}
	return e.finishUploadLifecycle(item, resp.NodeUUID, resp.LifecycleState)
}

// handleUploadError records a failed upload request on item's row: the
// UploadStream and tus paths share it, so an interrupt, AUTH_FAILED, a
// hard ClientError and a network failure mean the same on both.
func (e *Engine) handleUploadError(ctx context.Context, item *queue.UploadItem, uploadErr error, p SyncPolicy) (uploadOutcome, error) {
	// Interrupted by the caller: the attempt says nothing about the
	// item, so it goes back to PENDING without using a retry.
	if e.interrupted(ctx) {
		slog.Info("engine: upload interrupted; item returned to queue", "id", item.ID, "localPath", item.LocalPath)
		e.releaseUploads([]*queue.UploadItem{item})
		return uploadReleased, uploadErr
	}
	// A full server disk says nothing about the item: it goes back to
	// PENDING with no retry used, a saved tus upload is kept to resume, and
	// uploads pause until the server reports room again.
	if client.IsStorageFullError(uploadErr) {
		e.releaseUploads([]*queue.UploadItem{item})
		e.pauseForServerSpace("server answered 507 STORAGE_FULL")
		return uploadServerFull, uploadErr
	}
	if client.IsAuthError(uploadErr) {
		slog.Warn("engine: server rejected device credentials; stopping upload batch", "id", item.ID)
		e.releaseUploads([]*queue.UploadItem{item})
		return uploadAuthFailed, uploadErr
	}
	if client.IsPermanentError(uploadErr) {
		e.rejectUpload(ctx, item, uploadErr.Error())
		return uploadFailed, uploadErr
	}
	// B.2.6: handle the new structured dedup / hash-mismatch
	// codes by surfacing them as typed errors; the engine
	// distinguishes "soft dedup, mark complete" from "hard
	// dedup failure, re-queue" via the Code.
	var ce *client.ClientError
	if errors.As(uploadErr, &ce) {
		switch ce.Code {
		case client.CodeDedupNoNodeUUID, client.CodeHashMismatch, client.CodeResponseTooLarge:
			// Hard failure; mark as failed so it retries.
			e.failUpload(ctx, item, uploadErr.Error(), p)
			return uploadFailed, uploadErr
		}
	}
	if dedupResp, ok := client.AsDedupResponse(uploadErr); ok {
		slog.Info("engine: upload dedup — server returned existing node",
			"existingUUID", dedupResp.NodeUUID, "localPath", item.LocalPath)
		return e.finishUpload(item, dedupResp.NodeUUID)
	}
	if outcome, err, stop := e.stopUnreachable(ctx, item, uploadErr); stop {
		return outcome, err
	}
	// Anything else, including the upload running past its own
	// budget, is a failed attempt.
	e.failUpload(ctx, item, uploadErr.Error(), p)
	return uploadFailed, uploadErr
}

// completeUpload is the one place an upload row is completed: it records
// nodeUUID on the row (which also clears any saved tus upload URL) and on
// the local media rows that recorded the item's BLAKE3, so lineage events
// and Safe Space reclaim can resolve the node. If the row cannot be
// marked, it is handed back to PENDING rather than stranded IN_PROGRESS,
// and the error is returned.
func (e *Engine) completeUpload(item *queue.UploadItem, nodeUUID string) error {
	e.uploadRecordMu.Lock()
	defer e.uploadRecordMu.Unlock()

	markComplete := e.q.MarkUploadComplete
	if e.markUploadComplete != nil {
		markComplete = e.markUploadComplete
	}
	if err := markComplete(item.ID, nodeUUID); err != nil {
		slog.Warn("engine: failed to mark upload complete; row released",
			"id", item.ID, "nodeUUID", nodeUUID, "err", err)
		e.releaseUploads([]*queue.UploadItem{item})
		return err
	}
	if err := e.q.UpdateLocalMediaNodeUUID(item.Blake3Hash, nodeUUID); err != nil {
		slog.Warn("engine: failed to update local media state nodeUUID", "blake3", item.Blake3Hash, "err", err)
	}
	return nil
}

// finishUpload completes item with nodeUUID (see completeUpload) and
// reports the outcome.
func (e *Engine) finishUpload(item *queue.UploadItem, nodeUUID string) (uploadOutcome, error) {
	return e.finishUploadLifecycle(item, nodeUUID, "")
}

// finishUploadLifecycle is finishUpload for an answer that carried the
// node's lifecycle state: a TRASHED node marks the item trashed on the server.
func (e *Engine) finishUploadLifecycle(item *queue.UploadItem, nodeUUID, lifecycleState string) (uploadOutcome, error) {
	if err := e.completeUpload(item, nodeUUID); err != nil {
		return uploadFailed, err
	}
	e.noteUploadLifecycle(nodeUUID, lifecycleState)
	return uploadCompleted, nil
}

// tusThresholdBytes is the size from which a file is sent as a resumable
// tus upload (uploadViaTus) instead of one /upload body, so an
// interrupted transfer resumes from the server's offset.
const tusThresholdBytes = 64 << 20

// tusDeleteTimeout bounds a best-effort DELETE of an abandoned tus upload.
const tusDeleteTimeout = 10 * time.Second

func (e *Engine) usesTus(sizeBytes int64) bool {
	threshold := int64(tusThresholdBytes)
	if e.tusThreshold > 0 {
		threshold = e.tusThreshold
	}
	return sizeBytes >= threshold
}

// uploadViaTus sends item as a resumable tus upload (branchDAM
// docs/agent-api.md §4.1). It resumes the upload saved on the row, or
// creates one and saves its URL in queue.db before sending any bytes, and
// then PATCHes the rest of the file from the server's offset. The URL is
// kept on every path that leaves bytes worth resuming (interrupt,
// AUTH_FAILED, network errors, the budget running out) and cleared once
// the upload completes or is abandoned.
//
// ctx is the batch context, consulted only for e.interrupted; every
// request runs under uploadCtx.
func (e *Engine) uploadViaTus(ctx, uploadCtx context.Context, file *os.File, item *queue.UploadItem, opts client.UploadOptions, p SyncPolicy) (uploadOutcome, error) {
	created := false   // a fresh upload was created in this attempt
	repatched := false // the PATCH was retried after an offset mismatch
	for {
		var offset int64
		if item.TusUploadURL == "" {
			uploadURL, err := e.c.TusCreate(uploadCtx, item.SizeBytes, item.TargetFilename, opts)
			if err != nil {
				return e.tusFailed(ctx, uploadCtx, item, err, p)
			}
			created = true
			if err := e.q.SetTusUploadURL(item.ID, uploadURL); err != nil {
				// Without the URL on record a restart could not resume
				// it, and it would hold one of the device's partial
				// upload slots until it expires.
				slog.Warn("engine: failed to record tus upload URL; abandoning it", "id", item.ID, "err", err)
				e.deleteTusUpload(uploadCtx, uploadURL)
				e.releaseUploads([]*queue.UploadItem{item})
				return uploadFailed, err
			}
			item.TusUploadURL = uploadURL
		} else {
			off, err := e.c.TusOffset(uploadCtx, item.TusUploadURL)
			if err != nil {
				if !created && !e.interrupted(ctx) && tusUploadUnusable(err) {
					// Expired, unknown to this server, or a URL the
					// client refuses to send the key to: start over.
					slog.Info("engine: saved tus upload is gone; creating a new one", "id", item.ID, "err", err)
					if cerr := e.clearTusURL(item); cerr != nil {
						e.releaseUploads([]*queue.UploadItem{item})
						return uploadFailed, cerr
					}
					continue
				}
				return e.tusFailed(ctx, uploadCtx, item, err, p)
			}
			offset = off
		}

		if offset == item.SizeBytes {
			// Every byte is on the server already; there is nothing to
			// PATCH, only the node to look up.
			return e.resolveTusResult(ctx, uploadCtx, item, p)
		}
		if offset > item.SizeBytes {
			err := fmt.Errorf("tus upload holds %d bytes, more than the file's %d", offset, item.SizeBytes)
			e.abandonTusUpload(uploadCtx, item)
			e.failUpload(uploadCtx, item, err.Error(), p)
			return uploadFailed, err
		}
		// The body is never replayed: every PATCH reads the file afresh
		// from the server's offset.
		if _, err := file.Seek(offset, io.SeekStart); err != nil {
			e.failUpload(uploadCtx, item, fmt.Sprintf("seek to tus offset %d: %v", offset, err), p)
			return uploadFailed, err
		}
		resp, err := e.c.TusPatch(uploadCtx, item.TusUploadURL, file, offset, item.SizeBytes, opts)
		if err == nil {
			if resp.IsDedup {
				slog.Info("engine: tus upload dedup — server returned existing node",
					"existingUUID", resp.NodeUUID, "localPath", item.LocalPath)
			}
			return e.finishUploadLifecycle(item, resp.NodeUUID, resp.LifecycleState)
		}
		if !e.interrupted(ctx) && !client.IsAuthError(err) {
			switch {
			case errors.Is(err, client.ErrTusResultUnknown):
				return e.resolveTusResult(ctx, uploadCtx, item, p)
			case errors.Is(err, client.ErrTusUploadGone) && !created:
				slog.Info("engine: tus upload expired mid-transfer; creating a new one", "id", item.ID)
				if cerr := e.clearTusURL(item); cerr != nil {
					e.releaseUploads([]*queue.UploadItem{item})
					return uploadFailed, cerr
				}
				continue
			case errors.Is(err, client.ErrTusOffsetMismatch) && !repatched:
				// The server's offset is not ours (or the upload is
				// already complete): HEAD again and PATCH once more.
				repatched = true
				continue
			case isHashMismatch(err):
				// The final PATCH committed every byte, so there is no
				// partial upload left. If the server holds our content
				// under our full hash, complete from that; otherwise
				// tusFailed abandons the upload and the next attempt
				// starts over.
				if res, cerr := e.c.CheckContent(uploadCtx, item.FastHash, item.Blake3Hash); cerr == nil && res.Found && res.NodeUUID != "" {
					slog.Info("engine: tus hash check failed but content check found the node",
						"nodeUUID", res.NodeUUID, "localPath", item.LocalPath, "err", err)
					return e.finishUpload(item, res.NodeUUID)
				}
			}
		}
		return e.tusFailed(ctx, uploadCtx, item, err, p)
	}
}

// tusUploadUnusable reports whether a HEAD failed because the saved upload
// cannot be resumed at all: the server no longer knows it, or the client
// refuses the URL (another host or mount, as after re-pairing with a
// different server), which would otherwise fail every attempt.
func tusUploadUnusable(err error) bool {
	if errors.Is(err, client.ErrTusUploadGone) {
		return true
	}
	var ce *client.ClientError
	return errors.As(err, &ce) && ce.Code == client.CodeInvalidInput
}

func isHashMismatch(err error) bool {
	var ce *client.ClientError
	return errors.As(err, &ce) && ce.Code == client.CodeHashMismatch
}

// tusFailed records a tus request that failed for good in this attempt.
// A rejected upload is terminal for that upload, and a hash mismatch on
// the final PATCH that check-content could not resolve means the server
// committed bytes that are not ours: either way it is deleted (freeing one of the device's partial upload
// slots) and its URL cleared, so the next attempt starts over. A gone
// upload only loses its URL. Everything else keeps the URL for the next
// attempt and is handled exactly as an UploadStream failure; the attempt
// that moves the row to FAILED deletes the upload first (failUpload),
// since nothing will resume it.
func (e *Engine) tusFailed(ctx, uploadCtx context.Context, item *queue.UploadItem, err error, p SyncPolicy) (uploadOutcome, error) {
	if !e.interrupted(ctx) && !client.IsAuthError(err) && item.TusUploadURL != "" {
		switch {
		case errors.Is(err, client.ErrTusUploadRejected), isHashMismatch(err):
			e.abandonTusUpload(uploadCtx, item)
		case errors.Is(err, client.ErrTusUploadGone):
			if cerr := e.clearTusURL(item); cerr != nil {
				slog.Warn("engine: failed to clear expired tus upload URL", "id", item.ID, "err", cerr)
			}
		}
	}
	return e.handleUploadError(ctx, item, err, p)
}

// resolveTusResult completes an upload whose bytes the server holds in
// full but whose result it did not send (a final PATCH retried after a
// lost answer, or an upload already complete). Only a check-content
// "found" (a full-hash match) with a node completes the row. An
// interrupted attempt or an auth failure hands the row back without using
// a retry. Anything else is a failed attempt (failUpload): the URL is kept
// so a later attempt can find the ingest finished, the retry backoff and
// MaxRetries apply, and the attempt that uses up the last retry deletes the
// upload. Without that bound a row the server never ingests would be
// claimed first on every sync, and a batch of them would starve the queue.
func (e *Engine) resolveTusResult(ctx, uploadCtx context.Context, item *queue.UploadItem, p SyncPolicy) (uploadOutcome, error) {
	res, err := e.c.CheckContent(uploadCtx, item.FastHash, item.Blake3Hash)
	if err == nil && res.Found && res.NodeUUID != "" {
		slog.Info("engine: tus upload complete; node resolved by content check",
			"nodeUUID", res.NodeUUID, "localPath", item.LocalPath)
		return e.finishUpload(item, res.NodeUUID)
	}
	if e.interrupted(ctx) {
		e.releaseUploads([]*queue.UploadItem{item})
		return uploadReleased, err
	}
	if client.IsAuthError(err) {
		e.releaseUploads([]*queue.UploadItem{item})
		return uploadAuthFailed, err
	}
	if outcome, uerr, stop := e.stopUnreachable(ctx, item, err); stop {
		return outcome, uerr
	}
	if err == nil {
		err = fmt.Errorf("tus upload %d is complete but the server has not ingested it yet", item.ID)
	}
	slog.Info("engine: tus upload complete but its node is not known yet; counted as a failed attempt",
		"id", item.ID, "retries", item.RetryCount+1, "maxRetries", p.MaxRetries, "err", err)
	e.failUpload(uploadCtx, item, err.Error(), p)
	return uploadFailed, err
}

// failUpload records a failed attempt on item's row (MarkUploadFailed). It
// is where an attempt is marked failed (a permanent server answer goes to
// rejectUpload instead). On the attempt that
// uses up the last retry, the row moves to FAILED and nothing will resume
// its tus upload, so the upload is DELETEd and its URL cleared first. The
// row is still claimed by this attempt, so no other attempt uses that URL.
func (e *Engine) failUpload(ctx context.Context, item *queue.UploadItem, msg string, p SyncPolicy) {
	if item.TusUploadURL != "" && item.RetryCount+1 >= p.MaxRetries {
		e.abandonTusUpload(ctx, item)
	}
	if err := e.q.MarkUploadFailed(item.ID, msg, p.MaxRetries); err != nil {
		slog.Warn("engine: failed to record failed upload attempt", "id", item.ID, "err", err)
	}
}

// clearTusURL forgets item's tus upload, in queue.db and in memory. The
// in-memory copy is cleared even if the write fails.
func (e *Engine) clearTusURL(item *queue.UploadItem) error {
	item.TusUploadURL = ""
	return e.q.SetTusUploadURL(item.ID, "")
}

// abandonTusUpload deletes item's tus upload on the server (best effort)
// and forgets it.
func (e *Engine) abandonTusUpload(ctx context.Context, item *queue.UploadItem) {
	e.deleteTusUpload(ctx, item.TusUploadURL)
	if err := e.clearTusURL(item); err != nil {
		slog.Warn("engine: failed to clear abandoned tus upload URL", "id", item.ID, "err", err)
	}
}

// deleteTusUpload asks the server to drop a tus upload this device no
// longer needs, so it does not hold one of the device's partial upload
// slots until it expires. Best effort: it runs even after ctx was
// cancelled or expired, bounded by tusDeleteTimeout, and a failure is
// only logged (the server expires the upload after 24 h idle).
func (e *Engine) deleteTusUpload(ctx context.Context, uploadURL string) {
	if e.c == nil || uploadURL == "" {
		return
	}
	delCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), tusDeleteTimeout)
	defer cancel()
	if err := e.c.TusDelete(delCtx, uploadURL); err != nil {
		slog.Warn("engine: deleting abandoned tus upload failed", "err", err)
	}
}

// SyncEvents dispatches pending events with the default SyncPolicy. See
// SyncEventsWithPolicy.
func (e *Engine) SyncEvents(ctx context.Context, batchSize int) (int, error) {
	return e.SyncEventsWithPolicy(ctx, batchSize, SyncPolicy{})
}

// SyncEventsWithPolicy dispatches pending lifecycle events to the central
// branchDAM server and returns how many were accepted. Lineage and delete
// events are translated from their queued local-ID form into the server's
// schema first (see planEvent): an event whose media has not reached the
// server yet is deferred without using a retry, one with nothing to act on
// is SKIPPED, and one the server could never accept is FAILED without
// being sent. A 4xx answer other than 401/403/408/429 is terminal for that
// event (FAILED with the status and response body), so one bad payload
// cannot jam the queue; transport errors, 5xx, 408 and 429 are retried.
// A 401/403 stops the batch and is returned as a client.ClientError with
// CodeAuthFailed or CodeAccountDisabled; a server that cannot be reached at all stops it with a
// NETWORK_ERROR wrapping ErrServerUnreachable (see checkReachable); and
// cancellation or the batch deadline stops it too: in
// those cases the event in flight and every event not yet reached go back
// to PENDING without using a retry.
func (e *Engine) SyncEventsWithPolicy(ctx context.Context, batchSize int, policy SyncPolicy) (int, error) {
	if batchSize <= 0 {
		batchSize = 10
	}
	p := policy.normalized()

	e.syncMu.Lock()
	defer e.syncMu.Unlock()

	// B.2.2: see SyncUploads.
	cancelled := e.cancelRequested.Swap(false)

	if cancelled {
		slog.Info("engine: event sync cancelled before claim")
		return 0, ctx.Err()
	}

	e.reclaimStaleClaims()

	if ok, err := e.confirmPairing(ctx); !ok {
		return 0, err
	}

	events, err := e.q.ClaimPendingEvents(batchSize, p.RetryBackoffSecs, p.MaxRetries)
	if err != nil {
		return 0, fmt.Errorf("claim events failed: %w", err)
	}

	e.learnReviewScope(ctx, events)

	sentCount := 0
	for i, evt := range events {
		if e.cancelRequested.Load() || ctx.Err() != nil {
			e.releaseEvents(events[i:])
			return sentCount, ctx.Err()
		}

		plan := e.planEvent(evt)
		switch plan.action {
		case actionDefer:
			_ = e.q.MarkEventDeferred(evt.ID, plan.reason)
			continue
		case actionSkip:
			slog.Info("engine: event not sent", "eventUUID", evt.EventUUID, "eventType", evt.EventType, "reason", plan.reason)
			_ = e.q.MarkEventTerminal(evt.ID, queue.EventSkipped, plan.reason)
			continue
		case actionFail:
			slog.Warn("engine: event dropped", "eventUUID", evt.EventUUID, "eventType", evt.EventType, "reason", plan.reason)
			_ = e.q.MarkEventTerminal(evt.ID, queue.EventFailed, plan.reason)
			continue
		case actionRetry:
			_ = e.q.MarkEventFailed(evt.ID, plan.reason, p.MaxRetries)
			continue
		}

		_, err := e.c.SubmitEvent(ctx, evt.EventUUID, evt.EventType, plan.payload)
		if err != nil {
			// Cancelled, or out of batch time, mid-request: not the
			// event's fault, and nothing to probe for.
			if e.cancelRequested.Load() || ctx.Err() != nil {
				e.releaseEvents(events[i:])
				return sentCount, ctx.Err()
			}
			reachErr := e.checkReachable(ctx, err)
			// Cancelled during the probe.
			if e.cancelRequested.Load() || ctx.Err() != nil {
				e.releaseEvents(events[i:])
				return sentCount, ctx.Err()
			}
			if client.IsAuthError(err) {
				slog.Warn("engine: server rejected device credentials; stopping event batch", "eventUUID", evt.EventUUID)
				e.releaseEvents(events[i:])
				return sentCount, err
			}
			if reachErr != nil {
				e.releaseEvents(events[i:])
				return sentCount, reachErr
			}
			var ce *client.ClientError
			if errors.As(err, &ce) && ce.StatusCode != 0 &&
				(client.IsPermanentError(err) || !client.IsRetryableStatus(ce.StatusCode)) {
				reason := fmt.Sprintf("server rejected event: http %d", ce.StatusCode)
				if ce.Body != "" {
					reason += ": " + ce.Body
				}
				slog.Warn("engine: event rejected by server", "eventUUID", evt.EventUUID, "eventType", evt.EventType, "status", ce.StatusCode)
				_ = e.q.MarkEventTerminal(evt.ID, queue.EventFailed, reason)
				continue
			}
			_ = e.q.MarkEventFailed(evt.ID, err.Error(), p.MaxRetries)
			continue
		}

		if err := e.q.MarkEventSent(evt.ID); err != nil {
			// Still IN_PROGRESS; hand it back. Re-sending reuses the
			// event UUID, which the server treats as idempotent.
			e.releaseEvents([]*queue.EventItem{evt})
			continue
		}

		sentCount++
	}

	return sentCount, nil
}

// CheckSafeSpaceCandidates queries the server to determine which local items are safely archived.
func (e *Engine) CheckSafeSpaceCandidates(ctx context.Context, localIDs []string) ([]SafeSpaceCandidate, error) {
	candidateMap := make(map[string]SafeSpaceCandidate, len(localIDs))
	var queryUUIDs []string
	idToLocal := make(map[string][]string)

	for _, localID := range localIDs {
		state, err := e.q.GetMediaByLocalID(localID)
		if err != nil || state == nil || state.NodeUUID == "" {
			candidateMap[localID] = SafeSpaceCandidate{
				LocalID:    localID,
				IsVerified: false,
				IsEligible: false,
				Reason:     "localID not found in local state",
			}
			continue
		}

		candidateMap[localID] = SafeSpaceCandidate{
			LocalID:    localID,
			NodeUUID:   state.NodeUUID,
			Blake3Hash: state.Blake3Hash,
			IsVerified: false,
			IsEligible: false,
			// Overwritten below if the server answers for this node.
			Reason: "server has no record of node",
		}
		if _, seen := idToLocal[state.NodeUUID]; !seen {
			queryUUIDs = append(queryUUIDs, state.NodeUUID)
		}
		idToLocal[state.NodeUUID] = append(idToLocal[state.NodeUUID], localID)
	}

	if len(queryUUIDs) > 0 {
		// GetNodeStatuses splits the query into server-sized batches
		// (client.MaxNodeStatusBatch), so a large library does not fail
		// the whole scan with a 400.
		statuses, err := e.c.GetNodeStatuses(ctx, queryUUIDs)
		if err != nil {
			return nil, fmt.Errorf("failed to query node statuses: %w", err)
		}

		for _, st := range statuses {
			localIDsForNode, exists := idToLocal[st.NodeUUID]
			if !exists {
				continue
			}

			for _, localID := range localIDsForNode {
				// Per localID: rows sharing a node may still carry
				// different recorded hashes, and each is checked
				// against its own.
				reason := reclaimIneligibleReason(st, candidateMap[localID].Blake3Hash)
				candidateMap[localID] = SafeSpaceCandidate{
					LocalID:        localID,
					NodeUUID:       st.NodeUUID,
					Blake3Hash:     candidateMap[localID].Blake3Hash,
					IsVerified:     st.Verified,
					IsEligible:     reason == "",
					Tier:           st.Tier,
					LifecycleState: st.LifecycleState,
					Reason:         reason,
				}
			}
		}
	}

	// Build stable output ordered by input localIDs
	candidates := make([]SafeSpaceCandidate, 0, len(localIDs))
	for _, localID := range localIDs {
		candidates = append(candidates, candidateMap[localID])
	}

	return candidates, nil
}

// CheckSafeSpaceCandidatesWithState is CheckSafeSpaceCandidates plus the
// local gate SafeSpaceReclaim ends with: an item the server accepts is
// still ineligible when its current media-store state (current, keyed by
// localID; a missing key counts as unknown) does not match the baseline
// recorded at enqueue. The batch verdict then agrees with what a reclaim
// would do, so a listing built from it never offers an item the reclaim
// would refuse.
func (e *Engine) CheckSafeSpaceCandidatesWithState(ctx context.Context, localIDs []string, current map[string]LocalFileState) ([]SafeSpaceCandidate, error) {
	candidates, err := e.CheckSafeSpaceCandidates(ctx, localIDs)
	if err != nil {
		return nil, err
	}
	for i := range candidates {
		c := &candidates[i]
		if !c.IsEligible {
			continue
		}
		state, err := e.q.GetMediaByLocalID(c.LocalID)
		switch {
		case err != nil && !isNotFoundErr(err):
			// A read failure is not "not found": keep the item, say why.
			c.IsEligible = false
			c.Reason = "local state lookup: " + err.Error()
			continue
		case err != nil || state == nil:
			c.IsEligible = false
			c.Reason = "localID not found in local state"
			continue
		}
		if reason := localChangedReason(state, current[c.LocalID]); reason != "" {
			c.IsEligible = false
			c.Reason = reason
		}
	}
	return candidates, nil
}

// SafeSpaceReclaim marks an asset as intentionally offloaded to suppress
// trashing deletion events. B.2.7: this is the engine-owned atomic
// reclaim — the server is re-queried to confirm the node is found,
// hash-verified, on the Tier-3 master archive, live (ACTIVE or HIDDEN)
// with an ingestFullHash (or fullHash if blank) equal to the locally
// recorded BLAKE3. The local flag is set only inside the same logical
// operation. If the server
// says "not eligible", the flag is not set and the verdict's Reason
// explains why.
//
// current is the item's media-store state as the shell read it
// immediately before calling (and so before deleting): it must match the
// baseline recorded with the BLAKE3 (see localChangedReason), otherwise
// the item is kept with ReasonLocalChanged or ReasonNoLocalBaseline. That
// last gate runs after the server's, so a server-side refusal is still
// the reason reported when both would fail.
//
// Returns SafeSpaceVerdict with Eligible=true on success; callers
// (the branchdam FFI surface) should only delete the local file
// after seeing Eligible=true.
func (e *Engine) SafeSpaceReclaim(ctx context.Context, localID string, current LocalFileState) (SafeSpaceVerdict, error) {
	if localID == "" {
		return SafeSpaceVerdict{Reason: "localID is required"}, errors.New("localID is required")
	}

	// Look up the current state in the local queue. A missing row
	// (sql.ErrNoRows from the GetMediaByLocalID scan) is a legitimate
	// "ineligible, not found" outcome — the engine returns a
	// SafeSpaceVerdict with Eligible=false and Reason="not found";
	// the second return value is nil so the caller can distinguish
	// "ineligible, not found" from "ineligible, server said no".
	state, err := e.q.GetMediaByLocalID(localID)
	if err != nil {
		if isNotFoundErr(err) {
			return SafeSpaceVerdict{
				LocalID:  localID,
				Eligible: false,
				Reason:   "localID not found in local state",
			}, nil
		}
		return SafeSpaceVerdict{LocalID: localID, Reason: "local state lookup: " + err.Error()},
			fmt.Errorf("%w: %s", ErrLocalReadFailed, err)
	}
	if state == nil || state.NodeUUID == "" {
		return SafeSpaceVerdict{
			LocalID:  localID,
			Eligible: false,
			Reason:   "localID not found in local state",
		}, nil
	}

	// Re-query the server for the current status of this node.
	statuses, err := e.c.GetNodeStatuses(ctx, []string{state.NodeUUID})
	if err != nil {
		return SafeSpaceVerdict{LocalID: localID, Reason: "server status query failed"},
			fmt.Errorf("get node status: %w", err)
	}
	// Only trust the entry the server returned for this node; an entry
	// for any other UUID says nothing about this asset.
	var st *client.NodeStatusItem
	for i := range statuses {
		if statuses[i].NodeUUID == state.NodeUUID {
			st = &statuses[i]
			break
		}
	}
	if st == nil {
		return SafeSpaceVerdict{LocalID: localID, Reason: "server has no record of node"},
			errors.New("server has no record of node")
	}
	if reason := reclaimIneligibleReason(*st, state.Blake3Hash); reason != "" {
		return SafeSpaceVerdict{LocalID: localID, Reason: reason}, errors.New(reason)
	}
	// Last gate, local: the recorded hash only speaks for the bytes the
	// item had at enqueue. Re-verify it is still those bytes (#229).
	if reason := localChangedReason(state, current); reason != "" {
		return SafeSpaceVerdict{LocalID: localID, Reason: reason}, errors.New(reason)
	}

	// All gates passed. Mark the local asset as offloaded.
	if err := e.q.SetMediaOffloaded(localID, true); err != nil {
		return SafeSpaceVerdict{LocalID: localID, Reason: "local flag set failed"},
			fmt.Errorf("%w: %v", ErrLocalFlagSetFailed, err)
	}
	return SafeSpaceVerdict{LocalID: localID, Eligible: true}, nil
}

// GetMediaStatus returns the backup status of a media item by localID.
func (e *Engine) GetMediaStatus(localID string) (string, error) {
	return e.q.GetMediaStatus(localID)
}

// GetAllMediaStatuses returns a map of localID/localPath/srcPathHash -> status for all tracked items.
func (e *Engine) GetAllMediaStatuses() (map[string]string, error) {
	return e.q.GetAllMediaStatuses()
}

// CountPendingUploads returns the number of pending/in-progress uploads in the queue.
func (e *Engine) CountPendingUploads() (int64, error) {
	return e.q.CountPendingUploads()
}

// ResetFailedUploads resets all FAILED upload items back to PENDING.
//
// It is also the manual retry for uploads paused by a full server disk
// (ResumeUploads).
func (e *Engine) ResetFailedUploads() (int64, error) {
	e.ResumeUploads()
	return e.q.ResetFailedUploads()
}
