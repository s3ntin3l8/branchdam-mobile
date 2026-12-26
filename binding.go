package branchdam

import (
	"context"
	"encoding/json"
	"fmt"
	"github.com/s3ntin3l8/branchdam-mobile/core/capturetime"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/s3ntin3l8/branchdam-mobile/core/engine"
)

// gomobile-compatible binding layer. gomobile's gobind skips methods that
// accept or return struct types; these wrappers use only primitives so
// they survive into the Java/Swift bindings.
//
// Access is serialized by a package-level RWMutex, NOT by the shell being
// single-threaded: EngineHolder.kt runs bindingOpen/bindingClose on
// syncExecutor (one thread) and the queries on queryExecutor (two), so a
// query really can be in flight while the engine is reopened or closed.
// Each binding call holds the READ lock for its whole duration (see
// acquireBindingEngine) and bindingOpen/bindingClose take the WRITE lock,
// which is what keeps the engine from being closed underneath a call.

var (
	bindingMu     sync.RWMutex
	bindingEngine *Engine

	// cancelTarget is bindingEngine published for the cancel bindings, which
	// must not take bindingMu: a waiting BindingOpen/BindingClose blocks new
	// readers, so a cancel would queue behind the very call it should end.
	cancelTarget atomic.Pointer[Engine]
)

// acquireBindingEngine returns the current engine together with a release
// function the caller MUST defer.
//
// The shells call this layer from two pools: syncExecutor (one thread) runs
// bindingOpen/bindingClose, and queryExecutor (two threads) runs the
// queries. A query can therefore be in flight while the engine is reopened
// or closed. Releasing the lock before the call returned left that window
// open: the engine could be closed underneath a query that had already
// passed its own closed-check, and the query would then fail against a
// closed database. For an enqueue that means the ingest intent is LOST
// rather than recorded in queue.db (invariant 1).
//
// Holding the read lock for the call's duration closes the window:
// bindingOpen/bindingClose take the WRITE lock, so they wait for every
// in-flight call to finish before they close anything.
func acquireBindingEngine() (*Engine, func(), error) {
	bindingMu.RLock()
	if bindingEngine == nil {
		bindingMu.RUnlock()
		return nil, nil, fmt.Errorf("engine not open")
	}
	return bindingEngine, bindingMu.RUnlock, nil
}

// BindingOpen initialises the engine from primitive parameters.
// devCleartextHosts is a comma-separated list of hosts allowed over
// HTTP in debug builds; pass "" in production to require HTTPS.
func BindingOpen(dbPath, baseURL, apiKey, agentID, clientVersion, devCleartextHosts string) error {
	bindingMu.Lock()
	defer bindingMu.Unlock()

	if bindingEngine != nil {
		_ = bindingEngine.Close()
		bindingEngine = nil
		cancelTarget.Store(nil)
	}

	var hosts []string
	if devCleartextHosts != "" {
		for _, h := range strings.Split(devCleartextHosts, ",") {
			h = strings.TrimSpace(h)
			if h != "" {
				hosts = append(hosts, h)
			}
		}
	}

	e, err := NewEngine(EngineOptions{
		DBPath:            dbPath,
		BaseURL:           baseURL,
		APIKey:            apiKey,
		AgentID:           agentID,
		ClientVersion:     clientVersion,
		DevCleartextHosts: hosts,
	})
	if err != nil {
		return err
	}
	bindingEngine = e
	cancelTarget.Store(e)
	return nil
}

// BindingClose closes the engine and releases resources.
func BindingClose() error {
	bindingMu.Lock()
	defer bindingMu.Unlock()
	if bindingEngine == nil {
		return nil
	}
	err := bindingEngine.Close()
	bindingEngine = nil
	cancelTarget.Store(nil)
	return err
}

// BindingEnqueueMedia enqueues a local media file for upload without an explicit source path hash.
// Returns the upload ID (>= 1) on success or 0 on error.
func BindingEnqueueMedia(localPath, filename, localID, cameraModel string,
	capturedAtUnix, sizeBytes int64) (int64, error) {
	return BindingEnqueueMediaWithSourceHash(localPath, filename, localID, cameraModel, "", capturedAtUnix, sizeBytes)
}

// BindingEnqueueMediaWithSourceHash enqueues a local media file for upload with an explicit sourcePathHash.
// Returns the upload ID (>= 1) on success or 0 on error.
func BindingEnqueueMediaWithSourceHash(localPath, filename, localID, cameraModel, sourcePathHash string,
	capturedAtUnix, sizeBytes int64) (int64, error) {
	return BindingEnqueueMediaWithBaseline(localPath, filename, localID, cameraModel, sourcePathHash, capturedAtUnix, sizeBytes, 0)
}

// BindingEnqueueMediaWithBaseline enqueues a local media file for upload and
// records its reclaim baseline: sizeBytes and modifiedUnix (unix seconds) are
// the original item's size and modification time as the shell read them from
// the platform media store (Android MediaStore SIZE / DATE_MODIFIED, iOS
// PHAsset modificationDate, else creationDate) before staging localPath. BindingReclaimSafeSpace
// re-verifies them before a delete (#229); 0 means not reported.
// Returns the upload ID (>= 1) on success or 0 on error.
func BindingEnqueueMediaWithBaseline(localPath, filename, localID, cameraModel, sourcePathHash string,
	capturedAtUnix, sizeBytes, modifiedUnix int64) (int64, error) {

	e, release, err := acquireBindingEngine()
	if err != nil {
		return 0, err
	}
	defer release()
	return e.EnqueueMedia(EnqueueMediaOptions{
		LocalPath:      localPath,
		Filename:       filename,
		LocalID:        localID,
		CameraModel:    cameraModel,
		SourcePathHash: sourcePathHash,
		CapturedAtUnix: capturedAtUnix,
		SizeBytes:      sizeBytes,
		ModifiedUnix:   modifiedUnix,
	})
}

// BindingEnqueueLineageEvent enqueues a lineage relationship event between
// two local media items, identified by the local IDs they were enqueued for
// upload under. Only exact (1.00) pairs are accepted; a lower confidence is
// REVIEW_REQUIRED and goes through BindingConfirmLineageEdge instead. See
// Engine.EnqueueLineageEvent.
func BindingEnqueueLineageEvent(parentLocalID, childLocalID,
	relationshipType, resolver string, confidence float64) (string, error) {

	e, release, err := acquireBindingEngine()
	if err != nil {
		return "", err
	}
	defer release()
	return e.EnqueueLineageEvent(
		parentLocalID, childLocalID, relationshipType, resolver,
		Confidence(confidence))
}

// BindingConfirmLineageEdge records the user's confirmation of a proposed
// lineage pair and queues its edge at the given confidence (never raised to
// 1.00); see Engine.ConfirmLineageEdge. Returns the event UUID.
func BindingConfirmLineageEdge(parentLocalID, childLocalID,
	relationshipType, resolver string, confidence float64) (string, error) {

	e, release, err := acquireBindingEngine()
	if err != nil {
		return "", err
	}
	defer release()
	return e.ConfirmLineageEdge(parentLocalID, childLocalID, relationshipType, resolver, Confidence(confidence))
}

// BindingRejectLineageEdge persists the user's rejection of a proposed
// lineage pair; see Engine.RejectLineageEdge.
func BindingRejectLineageEdge(parentLocalID, childLocalID,
	relationshipType, resolver string, confidence float64) error {

	e, release, err := acquireBindingEngine()
	if err != nil {
		return err
	}
	defer release()
	return e.RejectLineageEdge(parentLocalID, childLocalID, relationshipType, resolver, Confidence(confidence))
}

// BindingListLineageReviews returns the user's lineage review decisions as
// a JSON array; see Engine.LineageReviewsJSON.
func BindingListLineageReviews() (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "[]", err
	}
	defer release()
	return e.LineageReviewsJSON()
}

// BindingEnqueueDeleteEvent enqueues a local-delete lifecycle event for the
// local ID the media was enqueued for upload under (not a node UUID); see
// Engine.EnqueueDeleteEvent.
func BindingEnqueueDeleteEvent(localID string) (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "", err
	}
	defer release()
	return e.EnqueueDeleteEvent(localID)
}

// BindingEnqueueDeleteEventWithScope is BindingEnqueueDeleteEvent with a
// scope: "here", "everywhere", "review" (hide from Immich and list for review;
// sent as "here" to a server without that scope) or "" (the server applies
// the pairing's setting). Any other value is INVALID_INPUT.
func BindingEnqueueDeleteEventWithScope(localID, scope string) (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "", err
	}
	defer release()
	return e.EnqueueDeleteEventWithScope(localID, scope)
}

// BindingSyncBatch runs a sync cycle with the default retry policy.
// Returns "uploaded,eventsSent" string on success.
func BindingSyncBatch(timeoutSecs, batchSize int64) (string, error) {
	return BindingSyncBatchWithRetry(timeoutSecs, batchSize, 0, 0)
}

// BindingSyncBatchWithRetry is BindingSyncBatch with the retry policy
// spelled out: retryBackoffSecs is the base of the exponential backoff
// after a failed attempt and maxRetries the number of failed attempts
// before an item is FAILED (0 = the defaults, 10s and 5). See SyncOptions.
func BindingSyncBatchWithRetry(timeoutSecs, batchSize, retryBackoffSecs, maxRetries int64) (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "0,0", err
	}
	defer release()
	res, syncErr := e.SyncBatch(SyncOptions{
		TimeoutSecs:      int(timeoutSecs),
		BatchSize:        int(batchSize),
		RetryBackoffSecs: retryBackoffSecs,
		MaxRetries:       int(maxRetries),
		IncludeEvents:    true,
		IncludeUploads:   true,
	})
	if syncErr != nil {
		return "0,0", syncErr
	}
	return fmt.Sprintf("%d,%d", res.Uploaded, res.EventsSent), nil
}

// BindingSetDeviceState hands the engine the phone's storage, battery and
// connection figures (networkType: "wifi", "cellular" or "none") for the
// telemetry BindingSyncBatch sends at the end of each cycle. Call it before
// each sync. See Engine.SetDeviceState.
func BindingSetDeviceState(platform, deviceName string, totalBytes, freeBytes, batteryLevel int64, isCharging bool, networkType string) error {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return err
	}
	defer release()
	return e.SetDeviceState(platform, deviceName, totalBytes, freeBytes, batteryLevel, isCharging, networkType)
}

// BindingReportTelemetry sends telemetry outside a sync cycle, at most once
// per 15 minutes. A failed send is logged, not returned.
func BindingReportTelemetry() error {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return err
	}
	defer release()
	return e.ReportTelemetry()
}

// BindingIsMediaOffloaded returns the offload flag. On error returns false
// (fail-closed: shell refuses to delete).
func BindingIsMediaOffloaded(localID string) (bool, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return false, err
	}
	defer release()
	return e.IsMediaOffloaded(localID)
}

// BindingSetMediaOffloaded sets the offload flag directly.
func BindingSetMediaOffloaded(localID string, isOffloaded bool) error {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return err
	}
	defer release()
	return e.SetMediaOffloaded(localID, isOffloaded)
}

// BindingMarkMediaRestored tells the engine that a deleted item is back on the
// phone. See Engine.MarkMediaRestored.
func BindingMarkMediaRestored(localID string) error {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return err
	}
	defer release()
	return e.MarkMediaRestored(localID)
}

// BindingEnqueueRestoreEvent tells the engine that a deleted item is back on
// the phone and queues the restore for the server when needed. It returns the
// event's UUID, or "" when there is nothing to send. See
// Engine.EnqueueRestoreEvent.
func BindingEnqueueRestoreEvent(localID string) (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "", err
	}
	defer release()
	return e.EnqueueRestoreEvent(localID)
}

// BindingSetCancelFlag requests cancellation of the current sync batch,
// which still returns success. With no sync running, the next one's upload
// phase does nothing. See Engine.SetCancelFlag. It takes no binding lock, so it
// works while BindingOpen/BindingClose waits for that batch.
func BindingSetCancelFlag() error {
	e := cancelTarget.Load()
	if e == nil {
		return fmt.Errorf("engine not open")
	}
	return e.SetCancelFlag()
}

// BindingFetchNamingTemplate fetches the naming template from the server.
func BindingFetchNamingTemplate() (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "", err
	}
	defer release()
	return e.FetchNamingTemplate()
}

// BindingReclaimSafeSpace runs the atomic reclaim for a single local ID.
func BindingReclaimSafeSpace(localID string, sizeBytes, modifiedUnix int64) error {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return err
	}
	defer release()
	_, reclaimErr := e.ReclaimSafeSpace(localID, sizeBytes, modifiedUnix)
	return reclaimErr
}

// BindingCheckSafeSpaceCandidates checks a batch of local IDs for
// eligibility. localIDs is a comma-separated list. Returns a JSON-encoded
// string array of SafeSpaceVerdict objects.
func BindingCheckSafeSpaceCandidates(localIDs string) (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "", err
	}
	defer release()
	if localIDs == "" {
		return "[]", nil
	}
	ids := splitIDs(localIDs)
	candidates := make([]SafeSpaceCandidate, len(ids))
	for i, id := range ids {
		candidates[i] = SafeSpaceCandidate{LocalID: id}
	}
	verdicts, checkErr := e.CheckSafeSpaceCandidates(candidates)
	if checkErr != nil {
		return "", checkErr
	}
	b, err := json.Marshal(verdicts)
	if err != nil {
		return "", err
	}
	return string(b), nil
}

// BindingCheckSafeSpaceCandidatesWithState is BindingCheckSafeSpaceCandidates
// plus the local gate. states is a JSON array of
// {"localId":..., "sizeBytes":..., "modifiedUnix":...}: the shell's current
// media-store state for each item. An item whose state differs from the
// baseline recorded at enqueue (or that has none) comes back ineligible with
// a local-changed / no-local-baseline reason, as a reclaim would refuse it.
func BindingCheckSafeSpaceCandidatesWithState(states string) (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "", err
	}
	defer release()
	var in []struct {
		LocalID      string `json:"localId"`
		SizeBytes    int64  `json:"sizeBytes"`
		ModifiedUnix int64  `json:"modifiedUnix"`
	}
	if strings.TrimSpace(states) == "" {
		return "[]", nil
	}
	if err := json.Unmarshal([]byte(states), &in); err != nil {
		return "", newError(CodeInvalidInput, "states is not valid JSON: %v", err)
	}
	candidates := make([]SafeSpaceCandidate, len(in))
	for i, s := range in {
		candidates[i] = SafeSpaceCandidate{LocalID: s.LocalID, SizeBytes: s.SizeBytes, ModifiedUnix: s.ModifiedUnix}
	}
	verdicts, checkErr := e.CheckSafeSpaceCandidatesWithState(candidates)
	if checkErr != nil {
		return "", checkErr
	}
	b, err := json.Marshal(verdicts)
	if err != nil {
		return "", err
	}
	return string(b), nil
}

// BindingRawJpegPairs picks the RAW (.dng) items that have a JPEG with the same
// base name in the same folder. items is a JSON array of
// {"id":..., "folder":..., "name":...}; the result is a JSON array of the RAW
// IDs. It reads nothing from the engine and decides nothing about safety: the
// reclaim gate still runs on every returned ID.
func BindingRawJpegPairs(items string) (string, error) {
	if strings.TrimSpace(items) == "" {
		return "[]", nil
	}
	var in []engine.PairItem
	if err := json.Unmarshal([]byte(items), &in); err != nil {
		return "", newError(CodeInvalidInput, "items is not valid JSON: %v", err)
	}
	b, err := json.Marshal(engine.RawsWithJPEG(in))
	if err != nil {
		return "", err
	}
	return string(b), nil
}

// BindingGetServerAssets returns a JSON array of all server-backed media assets.
func BindingGetServerAssets() (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "[]", err
	}
	defer release()
	assets, err := e.GetServerAssets()
	if err != nil {
		return "[]", err
	}
	b, err := json.Marshal(assets)
	if err != nil {
		return "[]", err
	}
	return string(b), nil
}

// BindingListServerAssets returns a JSON array of the assets the server holds,
// annotated with this device's local state (see Engine.ListServerAssets). It
// returns an error, never an empty array, when the server cannot be read.
func BindingListServerAssets() (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "[]", err
	}
	defer release()
	assets, _, err := e.ListServerAssets()
	if err != nil {
		return "[]", err
	}
	b, err := json.Marshal(assets)
	if err != nil {
		return "[]", err
	}
	return string(b), nil
}

// BindingCancelListServerAssets aborts the server asset listing in flight, if
// any: that BindingListServerAssets[Page] call returns promptly with
// CONTEXT_CANCELED. It is a no-op when no listing runs or the engine is not
// open, and never affects another engine call. It takes no binding lock, so it
// works while BindingOpen/BindingClose waits for the listing.
func BindingCancelListServerAssets() {
	if e := cancelTarget.Load(); e != nil {
		e.CancelListServerAssets()
	}
}

// BindingListServerAssetsPage is BindingListServerAssets plus the truncation
// flag: a JSON object {"truncated":bool,"assets":[...]}. truncated is true when
// the server holds more assets than the list's page cap returned, so the
// shell must present the count as a lower bound. Errors return "{}".
func BindingListServerAssetsPage() (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "{}", err
	}
	defer release()
	assets, truncated, err := e.ListServerAssets()
	if err != nil {
		return "{}", err
	}
	b, err := json.Marshal(struct {
		Truncated bool              `json:"truncated"`
		Assets    []ServerAssetItem `json:"assets"`
	}{truncated, assets})
	if err != nil {
		return "{}", err
	}
	return string(b), nil
}

// BindingFetchServerThumbnail downloads the server's thumbnail for nodeUuid
// to destPath (written as destPath+".part", then renamed; no file is left on
// failure). It returns false, with no file, when the server has none. The
// call is bounded by a 20 s timeout. Errors: AUTH_FAILED, SERVER_UNSUPPORTED
// (a non-image 200 from a server without the route), INVALID_INPUT,
// NETWORK_ERROR.
func BindingFetchServerThumbnail(nodeUuid, destPath string) (bool, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return false, err
	}
	defer release()
	return e.FetchServerThumbnail(nodeUuid, destPath)
}

// BindingDownloadServerAsset downloads the server master of nodeUuid to
// destPath (see Engine.DownloadServerAsset): written as destPath+".part",
// resumed from an existing part after re-hashing it, verified against
// expectedBlake3 (64 hex, any case) and the server's X-Blake3-Hash, then
// renamed. No timeout; BindingCancelServerDownload stops it (CONTEXT_CANCELED,
// part kept). One download at a time (INVALID_INPUT "download already
// running"). Errors: AUTH_FAILED, NOT_FOUND, SERVER_UNSUPPORTED, HASH_MISMATCH,
// INVALID_INPUT, IO_ERROR, NETWORK_ERROR, CONTEXT_CANCELED. It holds the
// binding read lock for the whole call.
func BindingDownloadServerAsset(nodeUuid, expectedBlake3, destPath string) error {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return err
	}
	defer release()
	return e.DownloadServerAsset(nodeUuid, expectedBlake3, destPath)
}

// BindingCancelServerDownload aborts the server download in flight, if any.
// It takes no binding lock, so it works while BindingClose waits for the
// download; a no-op when none runs.
func BindingCancelServerDownload() {
	CancelServerDownload()
}

// BindingGetServerDownloadProgress returns {"nodeUuid":"…","bytes":n,"total":m}
// for the download in flight, or {} when none runs. total is 0 until the
// server's headers arrive.
func BindingGetServerDownloadProgress() string {
	return ServerDownloadProgress()
}

// BindingRecordDownloadedMedia records a copy saved from the server so it
// counts as backed up: a local_media_state row for localID (lifecycle ACTIVE,
// never offloaded, downloaded=1) that BindingGetAllMediaStatuses reports as
// COMPLETED, so intake never uploads it. A second call for the same localID
// updates only the baseline (sizeBytes, modifiedUnix), so the shells can
// record before publishing the file and again after. No upload row and no
// event is created. INVALID_INPUT for an empty localID or nodeUuid or a
// blake3Hash that is not 64 hex characters.
func BindingRecordDownloadedMedia(localID, nodeUuid, blake3Hash string, sizeBytes, modifiedUnix int64) error {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return err
	}
	defer release()
	return e.RecordDownloadedMedia(localID, nodeUuid, blake3Hash, sizeBytes, modifiedUnix)
}

// BindingIsDownloadedCopy reports whether localID was recorded by
// BindingRecordDownloadedMedia. The system-trash path must skip such items:
// deleting a downloaded copy never trashes the server master.
func BindingIsDownloadedCopy(localID string) (bool, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return false, err
	}
	defer release()
	return e.IsDownloadedCopy(localID)
}

// BindingForgetDownloadedMedia deletes localID's row only when it is a
// downloaded copy (no-op otherwise). Shells call it when saving fails after
// the first BindingRecordDownloadedMedia.
func BindingForgetDownloadedMedia(localID string) error {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return err
	}
	defer release()
	return e.ForgetDownloadedMedia(localID)
}

// BindingGetServerAssetDetail returns the server's detail for nodeUuid as a
// JSON object (the fields of the agent asset detail response: capturedAt,
// captureTimeSource, cameraMake, cameraModel, lensModel, width, height,
// durationMs, thumbState, tags and the list fields). The binding read lock is
// held for the whole call, bounded by a 20 s timeout. Errors: INVALID_INPUT
// (bad UUID, or "asset not found"), AUTH_FAILED, SERVER_UNSUPPORTED (an older
// server without the route), NETWORK_ERROR. Errors return "{}".
func BindingGetServerAssetDetail(nodeUuid string) (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "{}", err
	}
	defer release()
	d, err := e.GetServerAssetDetail(nodeUuid)
	if err != nil {
		return "{}", err
	}
	b, err := json.Marshal(d)
	if err != nil {
		return "{}", err
	}
	return string(b), nil
}

// BindingListServerCollections returns the server's collections as a JSON
// array of {id,name,shared,capturedFrom,capturedTo,hasOtherFilters,queryValid}
// (capturedFrom/To are RFC 3339 instants, "" when open). The call is bounded by
// a 20 s timeout. Errors: AUTH_FAILED, SERVER_UNSUPPORTED (a server without the
// route), NETWORK_ERROR; the result is "[]" alongside any error.
func BindingListServerCollections() (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "[]", err
	}
	defer release()
	items, err := e.ListServerCollections()
	if err != nil {
		return "[]", err
	}
	b, err := json.Marshal(items)
	if err != nil {
		return "[]", err
	}
	return string(b), nil
}

func splitIDs(s string) []string {
	var out []string
	for _, p := range strings.Split(s, ",") {
		p = strings.TrimSpace(p)
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}

// BindingComputeHashes streams localPath and returns its 64-hex-char BLAKE3-256
// digest. Used by the OTG ingest post-copy verification (T2-7) so the shell can
// detect a corrupt SD card mid-copy without keeping a second BLAKE3
// implementation in sync with the upload-side hash. Returns "" on error;
// callers should treat that as "hash unavailable, defer to upload-side".
func BindingComputeHashes(localPath string) (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "", err
	}
	defer release()
	if localPath == "" {
		return "", fmt.Errorf("local path is required")
	}
	hashes, hashErr := e.ComputeHashes(localPath, nil)
	if hashErr != nil {
		return "", hashErr
	}
	return hashes.Blake3, nil
}

// BindingLookupBlake3ForLocalID returns the BLAKE3-256 hash most recently
// recorded against localID in the local_media_state table, or "" if the
// localID is unknown. Used by the OTG ingest pipeline to detect the case
// where the same localID has been ingested before and produced a different
// hash — typically a sign that the source SD card is failing and the bytes
// have changed since the previous scan. The shell logs a warning when this
// happens but continues with the new hash (the source-of-truth is the file
// on disk, not the prior queue entry).
func BindingLookupBlake3ForLocalID(localID string) (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "", err
	}
	defer release()
	if localID == "" {
		return "", nil
	}
	state, lookupErr := e.queue.GetMediaByLocalID(localID)
	if lookupErr != nil {
		// sql.ErrNoRows is the "no prior ingest" case; not an error.
		if strings.Contains(lookupErr.Error(), "sql: no rows in result set") {
			return "", nil
		}
		return "", lookupErr
	}
	return state.Blake3Hash, nil
}

// BindingCheckContent calls GET /api/v1/agent/check-content with the given
// hashes. Returns a JSON-encoded ContentCheckResult string, or "" on error.
// Follows the BindingCheckSafeSpaceCandidates pattern for gomobile compatibility.
// Uses a 30-second timeout to prevent ANR on mobile if the server is slow.
func BindingCheckContent(fastHash, fullHash string) (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "", err
	}
	defer release()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	result, checkErr := e.client.CheckContent(ctx, fastHash, fullHash)
	if checkErr != nil {
		return "", checkErr
	}
	b, err := json.Marshal(result)
	if err != nil {
		return "", err
	}
	return string(b), nil
}

// BindingGetMediaStatus returns the status of a local media asset.
// Returns "OFFLOADED", "COMPLETED", "IN_PROGRESS", "PENDING", "FAILED", or "NOT_ENQUEUED".
func BindingGetMediaStatus(localID string) (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "NOT_ENQUEUED", err
	}
	defer release()
	return e.GetMediaStatus(localID)
}

// BindingGetAllMediaStatuses returns a JSON-encoded map of localID/localPath/srcPathHash -> status.
func BindingGetAllMediaStatuses() (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "{}", err
	}
	defer release()
	m, statusErr := e.GetAllMediaStatuses()
	if statusErr != nil {
		return "{}", statusErr
	}
	b, err := json.Marshal(m)
	if err != nil {
		return "{}", err
	}
	return string(b), nil
}

// BindingGetServerStates returns a JSON-encoded map of localID -> what the
// server last said about the item's node: "live", "trashed" or "missing".
// An item the server has not been asked about yet is absent. The sync cycle
// refreshes it (a limited batch per cycle), and an upload answered with a
// trashed node sets "trashed" at once.
func BindingGetServerStates() (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "{}", err
	}
	defer release()
	m, stateErr := e.GetServerStates()
	if stateErr != nil {
		return "{}", errToError(stateErr)
	}
	b, err := json.Marshal(m)
	if err != nil {
		return "{}", err
	}
	return string(b), nil
}

// BindingGetPendingRemovals returns a JSON array of the removals the server
// queued for this phone after it trashed the photos "everywhere" and the user
// has not decided on: {id, localId, fileName, trashedAtUnix}. A removal
// cancelled on the server (restored) drops out on the next sync. Identical
// photos share one removal on the server but get an entry each, with its own
// id; the server is answered once all of them are. The shell
// shows "Server trashed N photos. Remove from phone?" while it is not empty.
func BindingGetPendingRemovals() (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "[]", err
	}
	defer release()
	return e.PendingRemovalsJSON()
}

// BindingIsRemovedByServer reports whether the user removed localID from the
// phone because the server asked. The system-trash observer skips such an
// item, so its delete is never reported back.
func BindingIsRemovedByServer(localID string) (bool, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return false, err
	}
	defer release()
	return e.IsRemovedByServer(localID)
}

// BindingRecordRemovalResults stores the user's answers and sends them to the
// server. resultsJSON is an object of pending-entry id -> "removed" (the system
// delete went through; the removal is then never reported back as a delete
// event), "declined" (the user kept it), "not_found" (the item is already
// gone) or "kept_modified". Call it only after the system delete dialog was
// answered: nothing is recorded for a cancelled dialog, so the removals stay
// pending. A failed send is retried by the next sync.
func BindingRecordRemovalResults(resultsJSON string) error {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return err
	}
	defer release()
	return e.RecordRemovalResults(resultsJSON)
}

// BindingRequestReupload records that the user confirmed uploading localID
// again although the server trashed it. Call it right before enqueueing the
// item: that enqueue re-queues the upload and sends the bytes instead of
// answering from the existing completed row.
func BindingRequestReupload(localID string) error {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return err
	}
	defer release()
	return e.RequestReupload(localID)
}

// BindingCountPendingUploads returns the number of pending/in-progress uploads in the queue.
func BindingCountPendingUploads() (int64, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return 0, err
	}
	defer release()
	return e.CountPendingUploads()
}

// BindingRepairDeadlineUnix returns the Unix time (seconds) before which
// this device must be paired again because the server rotated its API key
// but could not deliver the new one (pendingRotation with an empty
// sealedApiKey), or 0 when no such rotation is pending. Set by a handshake
// (BindingFetchNamingTemplate, the pre-sync check in BindingSyncBatch);
// cleared by a handshake without pendingRotation or by adopting a rotated
// key. The shells' Settings screens show a re-pair prompt while it is set
// and in the future. See Engine.RepairDeadlineUnix.
func BindingRepairDeadlineUnix() (int64, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return 0, err
	}
	defer release()
	return e.RepairDeadlineUnix()
}

// BindingFailedEventsCount returns how many events this device posted that
// the server marked permanently FAILED (a server admin can re-queue them), or
// 0 while unknown (no handshake yet, or an older server). It comes from the
// latest handshake and is in memory only. See Engine.FailedEventsCount.
func BindingFailedEventsCount() (int64, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return 0, err
	}
	defer release()
	return e.FailedEventsCount()
}

// BindingRequiredClientVersion returns the server's minClientVersion (no
// leading "v") while this app's version is below it, i.e. an update is
// required, and "" otherwise. It comes from the latest handshake and is in
// memory only. The server keeps serving an older app, so this is a notice,
// not a block.
func BindingRequiredClientVersion() (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "", err
	}
	defer release()
	return e.RequiredClientVersion()
}

// BindingDeleteAction returns what the pairing does with a device delete,
// from the latest handshake: "ignore", "trash", "ask" or "hide_and_review"
// (the handshake's deleteAction, else its deleteDefault), or "" when
// unknown (no handshake yet, or an older server). It decides what happens to
// photos deleted in other apps, and Settings shows it read-only. A shell that
// calls it must handle "hide_and_review".
func BindingDeleteAction() (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "", err
	}
	defer release()
	return e.DeleteAction()
}

// BindingDeleteDefault is BindingDeleteAction for a shell that does not
// handle "hide_and_review" (iOS): that setting reads as "ask".
func BindingDeleteDefault() (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "", err
	}
	defer release()
	return e.DeleteDefault()
}

// BindingServerStorage returns the server's free space from the latest
// handshake and whether uploads are paused for lack of it, as JSON
// {"known":bool,"freeBytes":n,"totalBytes":n,"lowSpace":bool,"paused":bool}.
// known is false until the server sends an ingestTarget (an older server
// never does), and unknown is not full. paused is set when the server
// answered 507 STORAGE_FULL, which stops every upload, and also while some
// queued files are held back because they do not fit its free space: the
// files that fit still go out. Held files stay queued with no retry used,
// and a later sync sends them by itself once a handshake shows room. The
// Sync status screens show the free space and, while paused, "Server storage
// full: uploads paused". In memory only: a restarted app learns it again on
// its next sync.
func BindingServerStorage() (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "{}", err
	}
	defer release()
	return e.ServerStorageJSON()
}

// BindingCountFailedUploads returns the number of uploads that used up their
// retries (not part of BindingCountPendingUploads). The Android Sync screen
// shows it; the iOS one is wired up in issue #614.
func BindingCountFailedUploads() (int64, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return 0, err
	}
	defer release()
	return e.CountFailedUploads()
}

// BindingCountFailedEvents returns the number of FAILED events: out of
// retries, or refused by the server for good. No shell reads it yet. (Issue
// #647 shows the server's own failed-event count, which is a different one.)
func BindingCountFailedEvents() (int64, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return 0, err
	}
	defer release()
	return e.CountFailedEvents()
}

// BindingResetFailedUploads resets all FAILED upload items back to PENDING
// and lifts a pause for a full server disk (the manual retry).
func BindingResetFailedUploads() (int64, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return 0, err
	}
	defer release()
	return e.ResetFailedUploads()
}

// BindingRerootStagedPaths points queued uploads at the current
// staged_media and otg_staging directories; call it after BindingOpen, before
// any sync or staging cleanup. See Engine.RerootStagedPaths.
func BindingRerootStagedPaths(stagedMediaRoot, otgStagingRoot string) (int64, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return 0, err
	}
	defer release()
	return e.RerootStagedPaths(stagedMediaRoot, otgStagingRoot)
}

// BindingGetActiveUploadProgress returns JSON string of active upload metrics, or "" if none.
func BindingGetActiveUploadProgress() (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "", err
	}
	defer release()
	prog, progErr := e.GetActiveUploadProgress()
	if progErr != nil || prog == nil {
		return "", progErr
	}
	b, err := json.Marshal(prog)
	if err != nil {
		return "", err
	}
	return string(b), nil
}

// BindingStagePendingImport persists a camera-roll item awaiting the
// user's import confirmation; see Engine.StagePendingImport. Returns false
// (without error) when the user already skipped the item.
func BindingStagePendingImport(localID, localPath, filename, mimeType string, sizeBytes, capturedAtUnix int64) (bool, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return false, err
	}
	defer release()
	return e.StagePendingImport(localID, localPath, filename, mimeType, sizeBytes, capturedAtUnix)
}

// BindingListPendingImports returns the items awaiting an import decision
// as a JSON array; see Engine.ListPendingImportsJSON. limit <= 0 returns
// all of them.
func BindingListPendingImports(limit int64) (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "[]", err
	}
	defer release()
	return e.ListPendingImportsJSON(int(limit))
}

// BindingDeletePendingImport forgets a pending or skipped item; see
// Engine.DeletePendingImport.
func BindingDeletePendingImport(localID string) (bool, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return false, err
	}
	defer release()
	return e.DeletePendingImport(localID)
}

// BindingSuppressPendingImport records that the user skipped localID; see
// Engine.SuppressPendingImport.
func BindingSuppressPendingImport(localID string) error {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return err
	}
	defer release()
	return e.SuppressPendingImport(localID)
}

// BindingIsImportSuppressed reports whether the user skipped localID. On
// error returns false.
func BindingIsImportSuppressed(localID string) (bool, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return false, err
	}
	defer release()
	return e.IsImportSuppressed(localID)
}

// BindingCaptureTimeFromFilename returns the capture time in unix seconds
// encoded in a media filename (WhatsApp IMG|VID-YYYYMMDD-WAnnnn at 12:00,
// Screenshot_ stamps), read in the IANA zone tzID (e.g. "Europe/Berlin").
// It needs no open engine. It returns 0 when the name carries no valid date
// or tzID is unknown, so the shell falls back to its next date source.
func BindingCaptureTimeFromFilename(displayName, tzID string) int64 {
	loc, ok := captureLocation(tzID)
	if !ok {
		return 0
	}
	unix, ok := capturetime.FromFilename(displayName, loc)
	if !ok {
		return 0
	}
	return unix
}

// captureLocation resolves an IANA zone id, or an offset-style id such as
// "GMT+02:00", "UTC-0530" or "GMT+5" (what Android and iOS report for a
// manual-offset zone) into a fixed zone.
func captureLocation(tzID string) (*time.Location, bool) {
	if tzID == "" {
		return nil, false
	}
	if loc, err := time.LoadLocation(tzID); err == nil {
		return loc, true
	}
	rest := tzID
	switch {
	case strings.HasPrefix(rest, "GMT"), strings.HasPrefix(rest, "UTC"):
		rest = rest[3:]
	default:
		return nil, false
	}
	if len(rest) < 2 || (rest[0] != '+' && rest[0] != '-') {
		return nil, false
	}
	sign := 1
	if rest[0] == '-' {
		sign = -1
	}
	digits := strings.Replace(rest[1:], ":", "", 1)
	var h, m int
	switch len(digits) {
	case 1, 2:
		h = atoiDigits(digits)
	case 3:
		h, m = atoiDigits(digits[:1]), atoiDigits(digits[1:])
	case 4:
		h, m = atoiDigits(digits[:2]), atoiDigits(digits[2:])
	default:
		return nil, false
	}
	if h < 0 || m < 0 || h > 18 || m > 59 {
		return nil, false
	}
	return time.FixedZone(tzID, sign*(h*3600+m*60)), true
}

// atoiDigits parses a string of ASCII digits, or returns -1.
func atoiDigits(s string) int {
	n := 0
	for _, r := range s {
		if r < '0' || r > '9' {
			return -1
		}
		n = n*10 + int(r-'0')
	}
	return n
}
