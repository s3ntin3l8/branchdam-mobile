package com.branchdam.mobile

import android.util.Log
import androidx.exifinterface.media.ExifInterface
import io.branchdam.core.branchdam.Branchdam
import java.io.File
import java.util.concurrent.Callable
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Single-instance holder for the gomobile-bound branchdam engine. All
 * public methods dispatch through a single-threaded executor because
 * gomobile's Go→JNI transport is blocking; the call returns synchronously
 * to the caller.
 *
 * The underlying binding uses the Branchdam.bindingXxx static methods
 * (primitive-only signatures that survive gobind). When the native
 * library is absent (unit tests without the AAR), all calls fall back
 * to mock values so the existing test suite keeps working.
 *
 * The mock fallback exists for that case only. With the library
 * loaded but the engine not open yet (a cold start, before
 * [initialize] finishes), nothing is recorded, so the methods below
 * report failure -- "" / false / 0 -- instead of a mock value, the way
 * [enqueueMedia] already does. A caller that treats a success value
 * as "the work was done" would otherwise drop the work for good
 * (#304).
 */
object EngineHolder {
    private const val TAG = "EngineHolder"

    private val exifImageExtensions = setOf(
        "jpg", "jpeg", "heic", "heif", "png", "webp", "tif", "tiff",
        "dng", "cr2", "nef", "nrw", "arw", "orf", "rw2", "pef", "raf", "srw",
    )

    private val syncExecutor = Executors.newSingleThreadExecutor()
    private val queryExecutor = Executors.newFixedThreadPool(2)

    // The Server Gallery walk (up to 30 s against a slow server) gets its own
    // thread so it can't hold the shared query pool (#426). One thread means a
    // refresh during a slow walk waits for it (core timeout 30 s); that is the
    // price of never taking a second thread from other engine work.
    private val serverListing = LatestOnlyRunner(
        Executors.newSingleThreadExecutor(),
        cancelRunning = { cancelListServerAssetsBinding() },
    )

    // Server thumbnails: up to 4 in flight, on their own threads so a grid of
    // slow fetches can't take the shared query pool from other engine work.
    private val thumbnailExecutor = Executors.newFixedThreadPool(MAX_CONCURRENT_THUMBNAILS)

    // nodeUuid -> when the server last said it has no thumbnail, so scrolling
    // a grid doesn't re-ask for the same missing ones.
    private val thumbnailLocks = java.util.concurrent.ConcurrentHashMap<String, Any>()
    private val thumbnailMisses = java.util.concurrent.ConcurrentHashMap<String, Long>()

    @Volatile
    private var isInitialized = false

    private val nativeAvailable = AtomicBoolean(false)

    /**
     * Released once the first [initialize] attempt finishes, whether it
     * succeeded or not. BranchDamApplication opens the engine on a
     * background thread, so a component woken in a cold process (a
     * notification action, say) waits on it via [awaitInitialized]
     * instead of reading "not initialized" and dropping its work.
     */
    private val firstInitAttempt = FirstAttemptGate()

    init {
        try {
            Branchdam.touch()
            nativeAvailable.set(true)
        } catch (_: Throwable) {
            nativeAvailable.set(false)
        }
    }

    /**
     * The state the holder had at startup: the native library's
     * availability (the init block above sets it) and whether the engine
     * was open ([isInitialized] starts false). [resetStateForTest] puts
     * both back.
     */
    private val nativeLibraryAvailable: Boolean = nativeAvailable.get()
    private val initializedAtStartup: Boolean = isInitialized

    /**
     * Puts the holder into a chosen state so a test can exercise the
     * "the native library is loaded, but the engine is not open yet"
     * branch. [nativeAvailable] mirrors the library being loadable and
     * [initialized] mirrors [initialize] having completed. Tests reset
     * the holder with [resetStateForTest] when they are done.
     */
    @androidx.annotation.VisibleForTesting
    internal fun setStateForTest(nativeAvailable: Boolean, initialized: Boolean) {
        this.nativeAvailable.set(nativeAvailable)
        isInitialized = initialized
    }

    /** Restores the state the holder had at startup. */
    @androidx.annotation.VisibleForTesting
    internal fun resetStateForTest() {
        nativeAvailable.set(nativeLibraryAvailable)
        isInitialized = initializedAtStartup
        enqueueMediaBinding = Branchdam::bindingEnqueueMediaWithBaseline
        listServerAssetsBinding = Branchdam::bindingListServerAssetsPage
        cancelListServerAssetsBinding = Branchdam::bindingCancelListServerAssets
        fetchServerThumbnailBinding = Branchdam::bindingFetchServerThumbnail
        downloadServerAssetBinding = Branchdam::bindingDownloadServerAsset
        cancelServerDownloadBinding = Branchdam::bindingCancelServerDownload
        serverDownloadProgressBinding = Branchdam::bindingGetServerDownloadProgress
        recordDownloadedMediaBinding = Branchdam::bindingRecordDownloadedMedia
        isDownloadedCopyBinding = Branchdam::bindingIsDownloadedCopy
        forgetDownloadedMediaBinding = Branchdam::bindingForgetDownloadedMedia
        listServerCollectionsBinding = Branchdam::bindingListServerCollections
        thumbnailCacheDirProvider = { BranchDamApplication.instance.cacheDir }
        thumbnailMisses.clear()
    }

    fun initialize(
        dbPath: String,
        baseURL: String,
        apiKey: String = "",
        agentID: String = "pixel-fold",
        version: String = BuildConfig.VERSION_NAME,
        devCleartextHosts: String = "",
    ): Boolean {
        if (!nativeAvailable.get()) return false
        return try {
            syncExecutor.submit(Callable {
                Branchdam.bindingOpen(dbPath, baseURL, apiKey, agentID, version, devCleartextHosts)
            }).get()
            isInitialized = true
            true
        } catch (t: Throwable) {
            Log.w(TAG, "bindingOpen failed: $t")
            isInitialized = false
            false
        } finally {
            firstInitAttempt.release()
        }
    }

    /**
     * Blocks the calling (background) thread until the first
     * [initialize] attempt has finished, or [timeoutMs] passes, and
     * returns [isInitialized]. Returns false at once when the native
     * library is absent. Never call it on the main thread.
     */
    fun awaitInitialized(timeoutMs: Long): Boolean {
        if (!nativeAvailable.get()) return false
        return firstInitAttempt.await(timeoutMs) { isInitialized }
    }

    fun shutdown() {
        if (!nativeAvailable.get()) return
        try {
            syncExecutor.submit(Callable { Branchdam.bindingClose() }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "bindingClose failed: $t")
        }
        isInitialized = false
    }

    fun isInitialized(): Boolean = isInitialized

    @androidx.annotation.VisibleForTesting
    internal var listServerAssetsBinding: () -> String = Branchdam::bindingListServerAssetsPage

    @androidx.annotation.VisibleForTesting
    internal var cancelListServerAssetsBinding: () -> Unit = Branchdam::bindingCancelListServerAssets

    @androidx.annotation.VisibleForTesting
    internal var enqueueMediaBinding: (String, String, String, String, String, Long, Long, Long) -> Long =
        Branchdam::bindingEnqueueMediaWithBaseline

    /**
     * Enqueues [localPath] for upload under [localId]. [baseline] is the
     * original item's MediaStore size and modification time, read before
     * the bytes were staged; the engine records it with the BLAKE3 and
     * re-verifies it before a Safe-Space reclaim deletes the item (#229).
     */
    fun enqueueMedia(
        localPath: String,
        filename: String,
        capturedAtUnix: Long,
        localId: String,
        baseline: com.branchdam.mobile.triage.LocalFileState = com.branchdam.mobile.triage.LocalFileState.UNKNOWN,
    ): Long {
        if (nativeAvailable.get() && !isInitialized) return 0L
        if (!nativeAvailable.get()) return 1L
        return try {
            queryExecutor.submit(Callable {
                val cameraModel = if (filename.substringAfterLast('.', "").lowercase() in exifImageExtensions) {
                    runCatching {
                        if (!File(localPath).isFile) return@runCatching ""
                        ExifInterface(localPath).getAttribute(ExifInterface.TAG_MODEL).orEmpty()
                    }.getOrDefault("")
                } else {
                    ""
                }
                enqueueMediaBinding(
                    localPath, filename, localId, cameraModel, "", capturedAtUnix,
                    baseline.sizeBytes, baseline.modifiedUnix,
                )
            }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "enqueueMedia failed: $t")
            0L
        }
    }

    /**
     * Records a lineage edge between two local media items. Returns the
     * event's UUID, or "" when nothing was recorded -- the engine is not
     * open yet, or the call failed. An empty result means "not done":
     * the caller must not treat the edge as recorded.
     */
    fun enqueueLineageEvent(
        parentLocalID: String,
        childLocalID: String,
        relationshipType: String = "DERIVED_FROM",
        resolver: String = "android_camera_pair",
        confidence: Double = 1.00,
    ): String {
        if (!nativeAvailable.get()) return java.util.UUID.randomUUID().toString()
        if (!isInitialized) return ""
        return try {
            queryExecutor.submit(Callable {
                Branchdam.bindingEnqueueLineageEvent(parentLocalID, childLocalID, relationshipType, resolver, confidence)
            }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "enqueueLineageEvent failed: $t")
            ""
        }
    }

    /**
     * Records a delete event for [localID]. Returns the event's UUID, or
     * "" when nothing was recorded -- the engine is not open yet, or the
     * call failed. An empty result means "not done": the caller must not
     * treat the delete as sent.
     */
    fun enqueueDeleteEvent(localID: String, scope: String = ""): String {
        if (!nativeAvailable.get()) return java.util.UUID.randomUUID().toString()
        if (!isInitialized) return ""
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingEnqueueDeleteEventWithScope(localID, scope) }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "enqueueDeleteEvent failed: $t")
            ""
        }
    }

    /**
     * Tells the engine a deleted item is back on the phone; it queues the
     * restore for the server when this device's delete hid the item there.
     * Returns the event's UUID, "" when there is nothing to send, or null
     * when nothing was recorded (not open yet, or the call failed), so the
     * caller tries again.
     */
    fun enqueueRestoreEvent(localID: String): String? {
        if (!nativeAvailable.get()) return ""
        if (!isInitialized) return null
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingEnqueueRestoreEvent(localID) }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "enqueueRestoreEvent failed: $t")
            null
        }
    }

    /**
     * Reads the phone's storage, battery and connection for the core's
     * telemetry. Set by [BranchDamApplication]; null in unit tests.
     */
    @Volatile
    var deviceStateProvider: (() -> DeviceState?)? = null

    /**
     * Hands the core the current device figures, so the telemetry it sends
     * at the end of a sync cycle (or from [reportTelemetry]) carries them.
     * Best effort: a failure is logged and never reaches the caller.
     */
    private fun pushDeviceState() {
        try {
            val s = deviceStateProvider?.invoke() ?: return
            Branchdam.bindingSetDeviceState(
                s.platform, s.deviceName, s.totalBytes, s.freeBytes,
                s.batteryLevel.toLong(), s.isCharging, s.networkType,
            )
        } catch (t: Throwable) {
            Log.w(TAG, "pushDeviceState failed: $t")
        }
    }

    /**
     * Sends telemetry outside a sync cycle; the core sends at most one per
     * 15 minutes. Blocks the calling thread; call it off the main thread.
     */
    fun reportTelemetry() {
        if (!nativeAvailable.get() || !isInitialized) return
        try {
            syncExecutor.submit(Callable {
                pushDeviceState()
                Branchdam.bindingReportTelemetry()
            }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "reportTelemetry failed: $t")
        }
    }

    fun syncBatch(timeoutSecs: Int = 120, batchSize: Int = 10): Boolean =
        syncBatchDetailed(timeoutSecs, batchSize) is SyncBatchOutcome.Success

    /**
     * Runs one sync batch and reports how it ended, keeping the core's
     * error code (AUTH_FAILED, CONTEXT_CANCELED, NETWORK_ERROR, ...) so
     * the caller can tell "re-pair this device" from a transient
     * failure.
     *
     * Blocks the calling thread until the batch finishes. When the
     * calling thread is interrupted (SyncWorker runs this inside
     * `runInterruptible`) the InterruptedException propagates; the Go
     * batch keeps running on [syncExecutor] until [setCancelFlag]
     * stops it.
     */
    @Throws(InterruptedException::class)
    fun syncBatchDetailed(timeoutSecs: Int = 120, batchSize: Int = 10): SyncBatchOutcome {
        if (!nativeAvailable.get()) return SyncBatchOutcome.Failed(null, "native engine unavailable")
        val future = syncExecutor.submit(Callable {
            pushDeviceState()
            Branchdam.bindingSyncBatch(timeoutSecs.toLong(), batchSize.toLong())
        })
        return try {
            parseSyncBatchCounts(future.get())
        } catch (e: InterruptedException) {
            throw e
        } catch (t: Throwable) {
            val cause = (t as? java.util.concurrent.ExecutionException)?.cause ?: t
            Log.w(TAG, "syncBatch failed: $cause")
            SyncBatchOutcome.Failed(coreErrorCode(cause.message), cause.message ?: cause.toString())
        }
    }

    /**
     * Signals an in-flight [syncBatch] to abort at the next per-item
     * checkpoint. Fire-and-forget signal that does not block the
     * caller. Dispatched via [queryExecutor] so it isn't blocked behind
     * an active [syncBatch] on [syncExecutor]. (B.2.2)
     */
    fun setCancelFlag() {
        if (!nativeAvailable.get() || !isInitialized) return
        queryExecutor.submit {
            try {
                Branchdam.bindingSetCancelFlag()
            } catch (t: Throwable) {
                Log.w(TAG, "setCancelFlag failed: $t")
            }
        }
    }

    fun isMediaOffloaded(localID: String): Boolean {
        if (!nativeAvailable.get() || !isInitialized) return false
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingIsMediaOffloaded(localID) }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "isMediaOffloaded failed: $t")
            false
        }
    }

    fun getMediaStatus(localID: String): String {
        if (!nativeAvailable.get()) return mockMediaStatusMap[localID] ?: "NOT_ENQUEUED"
        if (!isInitialized) return "NOT_ENQUEUED"
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingGetMediaStatus(localID) }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "getMediaStatus failed: $t")
            "NOT_ENQUEUED"
        }
    }

    /**
     * Like [getMediaStatus] but `null` when the engine can't answer, so a
     * caller can tell a failed query from "never enqueued".
     */
    fun getMediaStatusOrNull(localID: String): String? {
        if (!nativeAvailable.get()) return mockMediaStatusMap[localID] ?: "NOT_ENQUEUED"
        if (!isInitialized) return null
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingGetMediaStatus(localID) }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "getMediaStatusOrNull failed: $t")
            null
        }
    }

    /**
     * True when the server holds (or will hold, once the queued upload ends)
     * a node for [localID]: its status is COMPLETED, PENDING or IN_PROGRESS.
     * NOT_ENQUEUED and FAILED have no node to trash. Unlike [getMediaStatus]
     * this throws when the engine can't answer (not open, DB error), so a
     * caller never mistakes a failed query for "never uploaded".
     */
    fun hasServerCopy(localID: String): Boolean {
        val status = if (!nativeAvailable.get()) {
            mockMediaStatusMap[localID] ?: "NOT_ENQUEUED"
        } else {
            check(isInitialized) { "engine not initialized" }
            queryExecutor.submit(Callable { Branchdam.bindingGetMediaStatus(localID) }).get()
        }
        return status == "COMPLETED" || status == "PENDING" || status == "IN_PROGRESS"
    }

    fun getAllMediaStatuses(): Map<String, String> = getAllMediaStatusesOrNull() ?: emptyMap()

    /**
     * Returns all media statuses keyed by local ID, or `null` when the engine
     * is not initialized or the query fails (distinct from an empty queue,
     * which returns `emptyMap()`).
     */
    fun getAllMediaStatusesOrNull(): Map<String, String>? {
        if (!nativeAvailable.get()) return mockMediaStatusMap
        if (!isInitialized) return null
        return try {
            val jsonStr = queryExecutor.submit(Callable { Branchdam.bindingGetAllMediaStatuses() }).get()
            if (jsonStr.isNullOrEmpty() || jsonStr == "{}") return emptyMap()
            val jsonObj = org.json.JSONObject(jsonStr)
            val result = mutableMapOf<String, String>()
            val keys = jsonObj.keys()
            while (keys.hasNext()) {
                val key = keys.next()
                result[key] = jsonObj.getString(key)
            }
            result
        } catch (t: Throwable) {
            Log.w(TAG, "getAllMediaStatuses failed: $t")
            null
        }
    }

    /**
     * What the server last said about each uploaded item, keyed by local ID:
     * "live", "trashed" or "missing". Items the server was never asked about
     * are absent. Empty when the engine is not initialized or the query fails,
     * so a failure never reads as "trashed".
     */
    fun getServerStates(): Map<String, String> {
        if (!nativeAvailable.get()) return mockServerStateMap
        if (!isInitialized) return emptyMap()
        return try {
            val jsonStr = queryExecutor.submit(Callable { Branchdam.bindingGetServerStates() }).get()
            if (jsonStr.isNullOrEmpty() || jsonStr == "{}") return emptyMap()
            val jsonObj = org.json.JSONObject(jsonStr)
            val result = mutableMapOf<String, String>()
            val keys = jsonObj.keys()
            while (keys.hasNext()) {
                val key = keys.next()
                result[key] = jsonObj.getString(key)
            }
            result
        } catch (t: Throwable) {
            Log.w(TAG, "getServerStates failed: $t")
            emptyMap()
        }
    }

    /**
     * A removal the server queued after it trashed the photo "everywhere":
     * [id] names this entry (identical photos get one each), [localId] is the camera-roll item's content URI.
     */
    data class PendingRemoval(
        val id: Long,
        val localId: String,
        val fileName: String,
        val trashedAtUnix: Long,
    )

    /**
     * The removals the user has not decided on yet (oldest trash first).
     * Empty when the engine is not initialized or the query fails.
     */
    fun getPendingRemovals(): List<PendingRemoval> {
        if (!nativeAvailable.get()) return mockPendingRemovals.toList()
        if (!isInitialized) return emptyList()
        return try {
            val jsonStr = queryExecutor.submit(Callable { Branchdam.bindingGetPendingRemovals() }).get()
            if (jsonStr.isNullOrEmpty() || jsonStr == "[]") return emptyList()
            val arr = org.json.JSONArray(jsonStr)
            List(arr.length()) { i ->
                val o = arr.getJSONObject(i)
                PendingRemoval(
                    id = o.getLong("id"),
                    localId = o.getString("localId"),
                    fileName = o.optString("fileName", ""),
                    trashedAtUnix = o.optLong("trashedAtUnix", 0L),
                )
            }
        } catch (t: Throwable) {
            Log.w(TAG, "getPendingRemovals failed: $t")
            emptyList()
        }
    }

    /**
     * Stores the user's answer to each removal (id -> "removed", "declined"
     * or "not_found") and sends them to the server. Returns false when the
     * answers were not stored, so the removals stay pending.
     */
    fun recordRemovalResults(results: Map<Long, String>): Boolean {
        if (results.isEmpty()) return true
        if (!nativeAvailable.get()) {
            mockRemovalResults.putAll(results)
            mockPendingRemovals.removeAll { it.id in results }
            return true
        }
        if (!isInitialized) return false
        return try {
            val json = org.json.JSONObject()
            for ((id, result) in results) json.put(id.toString(), result)
            queryExecutor.submit(Callable { Branchdam.bindingRecordRemovalResults(json.toString()) }).get()
            true
        } catch (t: Throwable) {
            Log.w(TAG, "recordRemovalResults failed: $t")
            false
        }
    }

    /**
     * True when [localId] was removed from the phone because the server
     * asked, so its delete must never be reported back. A failure reads as
     * false: the core skips such a delete event itself.
     */
    fun isRemovedByServer(localId: String): Boolean {
        if (!nativeAvailable.get()) return localId in mockRemovedByServer
        if (!isInitialized) return false
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingIsRemovedByServer(localId) }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "isRemovedByServer failed: $t")
            false
        }
    }

    /**
     * Records the user's confirmed "upload again" for an item the server
     * trashed. Call it right before [enqueueMedia] for the same [localId]:
     * that enqueue then re-queues the upload and sends the bytes.
     */
    fun requestReupload(localId: String) {
        if (!nativeAvailable.get() || !isInitialized) return
        try {
            queryExecutor.submit(Callable { Branchdam.bindingRequestReupload(localId) }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "requestReupload failed: $t")
        }
    }

    fun countPendingUploads(): Long {
        if (!nativeAvailable.get()) return mockPendingUploadsCount
        if (!isInitialized) return 0L
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingCountPendingUploads() }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "countPendingUploads failed: $t")
            0L
        }
    }

    /**
     * Unix seconds before which this device must be paired again because
     * the server rotated its API key but could not deliver the new one
     * (`Branchdam.bindingRepairDeadlineUnix`, #218), or 0 when no such
     * rotation is pending. The engine learns it on a handshake.
     */
    fun repairDeadlineUnix(): Long {
        if (!nativeAvailable.get() || !isInitialized) return 0L
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingRepairDeadlineUnix() }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "repairDeadlineUnix failed: $t")
            0L
        }
    }

    /**
     * How many events this device posted that the server marked permanently
     * FAILED (`Branchdam.bindingFailedEventsCount`), or 0 when unknown (no
     * handshake yet, an older server, or the engine is closed).
     */
    fun failedEventsCount(): Long {
        if (!nativeAvailable.get() || !isInitialized) return 0L
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingFailedEventsCount() }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "failedEventsCount failed: $t")
            0L
        }
    }

    /**
     * The pairing's delete setting from the latest handshake
     * (`Branchdam.bindingDeleteAction`): "ignore", "trash", "ask" or
     * "hide_and_review", or "" when unknown (no handshake yet, an older server, or the engine is
     * closed).
     */
    fun deleteDefault(): String {
        if (!nativeAvailable.get() || !isInitialized) return ""
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingDeleteAction() }).get() ?: ""
        } catch (t: Throwable) {
            Log.w(TAG, "deleteDefault failed: $t")
            ""
        }
    }

    /**
     * The server's minimum app version while this app is older than it
     * (`Branchdam.bindingRequiredClientVersion`), or "" when no update is
     * required, the engine is closed or the call fails.
     */
    fun requiredClientVersion(): String {
        if (!nativeAvailable.get() || !isInitialized) return ""
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingRequiredClientVersion() }).get() ?: ""
        } catch (t: Throwable) {
            Log.w(TAG, "requiredClientVersion failed: $t")
            ""
        }
    }

    /**
     * The server's free space from the latest handshake and whether uploads
     * are paused because its disk is full (`Branchdam.bindingServerStorage`).
     * [ServerStorage.UNKNOWN] when the engine is closed or the call fails.
     */
    fun serverStorage(): ServerStorage {
        if (!nativeAvailable.get() || !isInitialized) return ServerStorage.UNKNOWN
        return try {
            parseServerStorage(queryExecutor.submit(Callable { Branchdam.bindingServerStorage() }).get())
        } catch (t: Throwable) {
            Log.w(TAG, "serverStorage failed: $t")
            ServerStorage.UNKNOWN
        }
    }

    internal fun parseServerStorage(json: String?): ServerStorage {
        if (json.isNullOrBlank()) return ServerStorage.UNKNOWN
        return try {
            val obj = org.json.JSONObject(json)
            ServerStorage(
                known = obj.optBoolean("known", false),
                freeBytes = obj.optLong("freeBytes", 0L),
                totalBytes = obj.optLong("totalBytes", 0L),
                lowSpace = obj.optBoolean("lowSpace", false),
                paused = obj.optBoolean("paused", false),
            )
        } catch (t: Throwable) {
            ServerStorage.UNKNOWN
        }
    }

    /** Uploads that used up their retries; [countPendingUploads] excludes them. */
    fun countFailedUploads(): Long {
        if (!nativeAvailable.get() || !isInitialized) return 0L
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingCountFailedUploads() }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "countFailedUploads failed: $t")
            0L
        }
    }

    fun resetFailedUploads(): Long {
        if (!nativeAvailable.get() || !isInitialized) return 0L
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingResetFailedUploads() }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "resetFailedUploads failed: $t")
            0L
        }
    }

    fun getActiveUploadProgress(): ActiveUploadProgress? {
        if (!nativeAvailable.get() || !isInitialized) return null
        return try {
            val jsonStr = queryExecutor.submit(Callable { Branchdam.bindingGetActiveUploadProgress() }).get()
            if (jsonStr.isNullOrBlank()) null else parseActiveUploadProgress(jsonStr)
        } catch (t: Throwable) {
            Log.w(TAG, "getActiveUploadProgress failed: $t")
            null
        }
    }

    private fun parseActiveUploadProgress(jsonStr: String): ActiveUploadProgress? {
        return try {
            val obj = org.json.JSONObject(jsonStr)
            ActiveUploadProgress(
                id = obj.optLong("id", 0L),
                filename = obj.optString("filename", ""),
                bytesSent = obj.optLong("bytesSent", 0L),
                totalBytes = obj.optLong("totalBytes", 0L),
                speedBytesPerSec = obj.optDouble("speedBytesPerSec", 0.0),
                itemIndex = obj.optInt("itemIndex", 0),
                totalItems = obj.optInt("totalItems", 0)
            )
        } catch (t: Throwable) {
            null
        }
    }

    @androidx.annotation.VisibleForTesting
    internal val mockMediaStatusMap = java.util.concurrent.ConcurrentHashMap<String, String>()
    internal val mockPendingRemovals = java.util.concurrent.CopyOnWriteArrayList<PendingRemoval>()
    internal val mockRemovalResults = java.util.concurrent.ConcurrentHashMap<Long, String>()
    internal val mockRemovedByServer: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()
    internal val mockServerStateMap = java.util.concurrent.ConcurrentHashMap<String, String>()

    @androidx.annotation.VisibleForTesting
    internal var mockPendingUploadsCount: Long = 0L

    /**
     * Records the offloaded flag for [localID]. Returns true only when the
     * flag was written: with the engine not open yet the call fails and
     * reports false, so the caller knows the flag is still stale.
     */
    fun setMediaOffloaded(localID: String, isOffloaded: Boolean): Boolean {
        if (!nativeAvailable.get()) return true
        if (!isInitialized) return false
        return try {
            queryExecutor.submit(Callable {
                Branchdam.bindingSetMediaOffloaded(localID, isOffloaded)
                true
            }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "setMediaOffloaded failed: $t")
            false
        }
    }

    fun fetchNamingTemplate(): String {
        if (!nativeAvailable.get()) return MOCK_NAMING_TEMPLATE
        if (!isInitialized) return ""
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingFetchNamingTemplate() }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "fetchNamingTemplate failed: $t")
            MOCK_NAMING_TEMPLATE
        }
    }

    /**
     * Attempts a handshake with the server to verify reachability and
     * authentication. Returns true if the handshake succeeded, false
     * otherwise. The actual `withTimeoutOrNull` wrapper lives in
     * [SyncStatusViewModel] / [SettingsViewModel]; this method
     * blocks on the gomobile binding for as long as the network
     * round-trip takes.
     */
    fun testConnection(): Boolean {
        return testConnectionDetailed() == null
    }

    /** [testConnectionDetailed]'s non-core failures; [handshakeFailureRes] translates them. */
    const val ENGINE_NOT_INITIALIZED = "Engine not initialized"
    const val HANDSHAKE_FAILED = "Handshake failed"

    /**
     * Attempts a handshake with the server to verify reachability and
     * authentication. Returns null if successful, or the detailed
     * error message string if the handshake fails.
     */
    fun testConnectionDetailed(): String? {
        if (!nativeAvailable.get() || !isInitialized) return ENGINE_NOT_INITIALIZED
        return try {
            queryExecutor.submit(Callable {
                Branchdam.bindingFetchNamingTemplate()
                null
            }).get()
        } catch (t: Throwable) {
            val msg = t.cause?.message ?: t.message ?: HANDSHAKE_FAILED
            Log.w(TAG, "testConnection detailed failed: $msg")
            msg
        }
    }

    /**
     * Runs the engine's reclaim gate for [localID]. [current] is the
     * item's MediaStore size and modification time read immediately
     * before this call; the engine refuses (`local-changed`) unless it
     * matches the baseline recorded at enqueue (#229). A refusal carries
     * the core's error message as its reason, so the caller can tell a
     * local gate from a server-side one.
     */
    fun reclaimSafeSpace(
        localID: String,
        current: com.branchdam.mobile.triage.LocalFileState,
    ): com.branchdam.mobile.triage.ReclaimGateResult {
        if (!nativeAvailable.get()) {
            return com.branchdam.mobile.triage.ReclaimGateResult(approved = false, reason = "engine unavailable")
        }
        return try {
            queryExecutor.submit(Callable {
                Branchdam.bindingReclaimSafeSpace(localID, current.sizeBytes, current.modifiedUnix)
            }).get()
            com.branchdam.mobile.triage.ReclaimGateResult(approved = true)
        } catch (t: Throwable) {
            val cause = (t as? java.util.concurrent.ExecutionException)?.cause ?: t
            Log.w(TAG, "reclaimSafeSpace failed: $cause")
            com.branchdam.mobile.triage.ReclaimGateResult(approved = false, reason = cause.message ?: cause.toString())
        }
    }

    /**
     * Asks the engine which of [candidates] (local ID plus current media-store state) are safe to reclaim. The engine
     * looks up each local ID's node UUID, batches the server's
     * node-status calls and applies the same reclaim gate as
     * [reclaimSafeSpace] (verified, Tier-3 master, live). Returns null
     * when the engine is unavailable or the server could not be asked, so
     * the caller can tell "nothing eligible" from "couldn't check".
     */
    fun checkSafeSpaceCandidates(
        candidates: List<Pair<String, com.branchdam.mobile.triage.LocalFileState>>,
    ): List<com.branchdam.mobile.triage.SafeSpaceVerdict>? {
        if (candidates.isEmpty()) return emptyList()
        if (!nativeAvailable.get() || !isInitialized) return null
        return try {
            // The binding takes a comma-separated list; chunk it so one
            // call never carries an unbounded string across JNI.
            candidates.chunked(SAFE_SPACE_CHECK_CHUNK).flatMap { chunk ->
                val states = org.json.JSONArray()
                for ((id, state) in chunk) {
                    states.put(
                        org.json.JSONObject()
                            .put("localId", id)
                            .put("sizeBytes", state.sizeBytes)
                            .put("modifiedUnix", state.modifiedUnix),
                    )
                }
                val json = queryExecutor.submit(Callable {
                    Branchdam.bindingCheckSafeSpaceCandidatesWithState(states.toString())
                }).get()
                com.branchdam.mobile.triage.parseSafeSpaceVerdicts(json)
            }
        } catch (t: Throwable) {
            Log.w(TAG, "checkSafeSpaceCandidates failed: $t")
            null
        }
    }

    private const val SAFE_SPACE_CHECK_CHUNK = 200

    /**
     * The IDs of the RAW (.dng) items that have a JPEG of the same base name in the
     * same folder (the core's pairing rule). Empty when the engine library is
     * unavailable or the call fails, so the RAW mode then offers nothing.
     */
    fun rawIdsWithJpeg(items: List<com.branchdam.mobile.triage.PairInput>): Set<String> {
        if (items.isEmpty() || !nativeAvailable.get()) return emptySet()
        return try {
            val input = org.json.JSONArray()
            for (it in items) {
                input.put(org.json.JSONObject().put("id", it.id).put("folder", it.folder).put("name", it.name))
            }
            val json = queryExecutor.submit(Callable { Branchdam.bindingRawJpegPairs(input.toString()) }).get()
            val out = org.json.JSONArray(json)
            (0 until out.length()).map { out.getString(it) }.toSet()
        } catch (t: Throwable) {
            Log.w(TAG, "rawIdsWithJpeg failed: $t")
            emptySet()
        }
    }

    /**
     * Streams localPath through the BLAKE3-256 hasher and returns the
     * 64-hex-character digest. Used by the OTG ingest pipeline (T2-7) to
     * verify a staged file's bytes match what the source claimed before
     * the upload-side hash is computed. Returns null when the engine is
     * unavailable or the hash can't be computed — the caller treats that
     * as "verify skipped, defer to upload-side BLAKE3".
     */
    fun computeBlake3Hex(localPath: String): String? {
        if (!nativeAvailable.get()) return null
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingComputeHashes(localPath) })
                .get()
        } catch (t: Throwable) {
            Log.w(TAG, "computeBlake3Hex($localPath) failed: $t")
            null
        }
    }

    /**
     * Lists what the branchDAM server holds (every source, not only this
     * device's uploads), each item annotated with this device's local state.
     * Returns null when the engine is unavailable or closed. A server or
     * credential failure is thrown (the core's error code in the message),
     * not turned into an empty list, so the caller can show the error rather
     * than "no assets". Display-only: never feed it to the reclaim gates.
     */
    fun getServerAssets(): com.branchdam.mobile.servergallery.ServerAssetList? {
        if (!nativeAvailable.get() || !isInitialized) return null
        val json = try {
            serverListing.run { listServerAssetsBinding() }
        } catch (e: java.util.concurrent.CancellationException) {
            throw e // superseded by a newer listing
        } catch (e: Throwable) {
            Log.w(TAG, "getServerAssets failed: $e")
            throw e
        }
        return com.branchdam.mobile.servergallery.parseServerAssetList(json)
    }

    @androidx.annotation.VisibleForTesting
    internal var getServerAssetDetailBinding: (String) -> String = Branchdam::bindingGetServerAssetDetail

    /**
     * The server's detail (camera, dimensions, tags) for [nodeUuid], run on
     * the engine query pool. Returns null when the engine is unavailable or
     * closed. A core failure is thrown with its code in the message (see
     * [coreErrorCode]: SERVER_UNSUPPORTED for an older server, INVALID_INPUT
     * "asset not found"). Interrupting the calling thread (a cancelled
     * coroutine under runInterruptible) cancels the queued task and returns
     * promptly; a call already inside the core finishes on its own, bounded
     * by the binding's 20 s timeout.
     */
    fun getServerAssetDetail(nodeUuid: String): com.branchdam.mobile.servergallery.ServerAssetDetail? {
        if (!nativeAvailable.get() || !isInitialized) return null
        val future = queryExecutor.submit(Callable { getServerAssetDetailBinding(nodeUuid) })
        val json = try {
            future.get()
        } catch (e: InterruptedException) {
            future.cancel(true)
            throw e
        } catch (e: java.util.concurrent.ExecutionException) {
            Log.w(TAG, "getServerAssetDetail failed: ${e.cause}")
            throw e.cause ?: e
        }
        return com.branchdam.mobile.servergallery.parseServerAssetDetail(json)
    }

    @androidx.annotation.VisibleForTesting
    internal var fetchServerThumbnailBinding: (String, String) -> Boolean =
        Branchdam::bindingFetchServerThumbnail

    @androidx.annotation.VisibleForTesting
    internal var listServerCollectionsBinding: () -> String = Branchdam::bindingListServerCollections

    /**
     * The server's collections (saved searches) with their capture-date bounds.
     * Returns null when the engine is unavailable or closed. A server or
     * credential failure is thrown (the core's error code in the message:
     * AUTH_FAILED, SERVER_UNSUPPORTED), not turned into an empty list. The core
     * bounds the call at 20 s. Blocks the caller, so call it off the main thread.
     */
    fun listServerCollections(): List<com.branchdam.mobile.ui.gallery.ServerCollection>? {
        if (!nativeAvailable.get() || !isInitialized) return null
        val json = try {
            queryExecutor.submit(Callable { listServerCollectionsBinding() }).get()
        } catch (e: java.util.concurrent.ExecutionException) {
            throw e.cause ?: e
        }
        return com.branchdam.mobile.ui.gallery.parseServerCollections(json)
    }

    @androidx.annotation.VisibleForTesting
    internal var thumbnailCacheDirProvider: () -> File = { BranchDamApplication.instance.cacheDir }

    /**
     * The server's thumbnail for [nodeUuid] as a JPEG file under
     * `cacheDir/server_thumbs/`, or null when the server has none, the engine
     * is unavailable, or the fetch failed. A cached file is returned without
     * calling the engine; otherwise the core downloads it (atomically, via a
     * `.part` file) through the signed agent route. Blocks the caller, so call
     * it off the main thread. At most [MAX_CONCURRENT_THUMBNAILS] fetches run at
     * once.
     */
    fun fetchServerThumbnail(nodeUuid: String): File? {
        if (!THUMBNAIL_NODE_UUID.matches(nodeUuid)) return null
        val dir = File(thumbnailCacheDirProvider(), "server_thumbs")
        val dest = File(dir, "$nodeUuid.jpg")
        if (dest.isFile && dest.length() > 0) return dest
        if (!nativeAvailable.get() || !isInitialized) return null
        val missAt = thumbnailMisses[nodeUuid]
        if (missAt != null && System.currentTimeMillis() - missAt < THUMBNAIL_MISS_TTL_MS) return null
        // One fetch per uuid at a time: the binding writes a fixed `.part` path,
        // so concurrent calls would truncate and interleave each other.
        val lock = thumbnailLocks.computeIfAbsent(nodeUuid) { Any() }
        synchronized(lock) {
            if (dest.isFile && dest.length() > 0) return dest
            return try {
                dir.mkdirs()
                val found = thumbnailExecutor.submit(Callable {
                    fetchServerThumbnailBinding(nodeUuid, dest.absolutePath)
                }).get()
                if (found) {
                    thumbnailMisses.remove(nodeUuid)
                    dest
                } else {
                    thumbnailMisses[nodeUuid] = System.currentTimeMillis()
                    null
                }
            } catch (e: InterruptedException) {
                Thread.currentThread().interrupt()
                null
            } catch (t: Throwable) {
                Log.w(TAG, "fetchServerThumbnail failed: $t")
                // Back off like a miss so a down or hanging server does not
                // refill the pool for every card that scrolls into view.
                thumbnailMisses[nodeUuid] = System.currentTimeMillis()
                null
            }
        }
    }

    // -----------------------------------------------------------------
    // Saving a server asset to the phone (download + downloaded-copy rows)
    // -----------------------------------------------------------------

    @androidx.annotation.VisibleForTesting
    internal var downloadServerAssetBinding: (String, String, String) -> Unit = Branchdam::bindingDownloadServerAsset

    @androidx.annotation.VisibleForTesting
    internal var cancelServerDownloadBinding: () -> Unit = Branchdam::bindingCancelServerDownload

    @androidx.annotation.VisibleForTesting
    internal var serverDownloadProgressBinding: () -> String = Branchdam::bindingGetServerDownloadProgress

    @androidx.annotation.VisibleForTesting
    internal var recordDownloadedMediaBinding: (String, String, String, Long, Long) -> Unit =
        Branchdam::bindingRecordDownloadedMedia

    @androidx.annotation.VisibleForTesting
    internal var isDownloadedCopyBinding: (String) -> Boolean = Branchdam::bindingIsDownloadedCopy

    @androidx.annotation.VisibleForTesting
    internal var forgetDownloadedMediaBinding: (String) -> Unit = Branchdam::bindingForgetDownloadedMedia

    private fun requireEngine() {
        check(nativeAvailable.get() && isInitialized) { "native engine unavailable" }
    }

    /**
     * Downloads the server master of [nodeUuid] to [destPath], verified against
     * [expectedBlake3] and resumable from `destPath.part`. Blocks until done, so
     * call it off the main thread; it deliberately skips the query pool (no
     * timeout, it would starve the other engine calls). Throws with the core's
     * code in the message (CONTEXT_CANCELED after [cancelServerDownload]).
     */
    fun downloadServerAsset(nodeUuid: String, expectedBlake3: String, destPath: String) {
        requireEngine()
        downloadServerAssetBinding(nodeUuid, expectedBlake3, destPath)
    }

    /** Stops the server download in flight, keeping its part file. A no-op without an engine. */
    fun cancelServerDownload() {
        if (!nativeAvailable.get()) return
        try {
            cancelServerDownloadBinding()
        } catch (t: Throwable) {
            Log.w(TAG, "cancelServerDownload failed: $t")
        }
    }

    /** The core's `{"nodeUuid","bytes","total"}` progress JSON, or `{}` when none runs. */
    fun serverDownloadProgress(): String {
        if (!nativeAvailable.get() || !isInitialized) return "{}"
        return try {
            serverDownloadProgressBinding()
        } catch (t: Throwable) {
            "{}"
        }
    }

    /**
     * Records a saved copy as backed up (see BindingRecordDownloadedMedia). A second
     * call for the same [localId] only updates the baseline. Throws on failure.
     */
    fun recordDownloadedMedia(localId: String, nodeUuid: String, blake3: String, sizeBytes: Long, modifiedUnix: Long) {
        requireEngine()
        recordDownloadedMediaBinding(localId, nodeUuid, blake3, sizeBytes, modifiedUnix)
    }

    /** Drops the downloaded-copy row for [localId] (a no-op for any other row). Throws on failure. */
    fun forgetDownloadedMedia(localId: String) {
        requireEngine()
        forgetDownloadedMediaBinding(localId)
    }

    /**
     * True when [localId] is a copy saved from the server. Throws when the engine
     * can't answer (not open, DB error): callers keep the server master then.
     * Without the native library (JVM mock) nothing is a downloaded copy.
     */
    fun isDownloadedCopy(localId: String): Boolean {
        if (!nativeAvailable.get()) return false
        check(isInitialized) { "engine not initialized" }
        return queryExecutor.submit(Callable { isDownloadedCopyBinding(localId) }).get()
    }

    private const val MAX_CONCURRENT_THUMBNAILS = 4
    private const val THUMBNAIL_MISS_TTL_MS = 5 * 60 * 1000L
    private val THUMBNAIL_NODE_UUID =
        Regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")

    /**
     * Returns the BLAKE3-256 hash most recently recorded against localID
     * in the local_media_state table, or "" if the localID has never
     * been ingested. Used by the OTG ingest pipeline (T2-7) to detect
     * the "same localID, different bytes" case that usually indicates a
     * failing SD card mid-scan: the caller logs a warning when the prior
     * hash is non-empty AND differs from the freshly computed hash.
     */
    fun lookupBlake3ForLocalID(localID: String): String {
        if (!nativeAvailable.get() || localID.isEmpty()) return ""
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingLookupBlake3ForLocalID(localID) })
                .get() ?: ""
        } catch (t: Throwable) {
            Log.w(TAG, "lookupBlake3ForLocalID($localID) failed: $t")
            ""
        }
    }

    // -----------------------------------------------------------------
    // Pending imports (the core's pending_import table)
    //
    // A camera-roll item waiting for the user's "Import now" / "Skip"
    // answer is persisted in the core's queue DB, so the intent outlives
    // the app process. Without the native library (JVM unit tests) the
    // same contract is served from the in-memory mock below.
    // -----------------------------------------------------------------

    /** Result of [stagePendingImport]. */
    enum class StageResult {
        /** The item is now recorded as awaiting the user's decision. */
        STAGED,

        /** The user already skipped the item; it was not re-offered. */
        SUPPRESSED,

        /** Nothing was recorded (engine not open, DB error). */
        FAILED,
    }

    fun stagePendingImport(
        localId: String,
        localPath: String,
        filename: String,
        mimeType: String,
        sizeBytes: Long,
        capturedAtUnix: Long,
    ): StageResult {
        if (localId.isEmpty()) return StageResult.FAILED
        if (!nativeAvailable.get()) {
            return mockPendingImports.stage(
                PendingImport(localId, localPath, filename, mimeType, sizeBytes, capturedAtUnix, mockPendingImports.clock())
            )
        }
        if (!isInitialized) return StageResult.FAILED
        return try {
            val staged = queryExecutor.submit(Callable {
                Branchdam.bindingStagePendingImport(localId, localPath, filename, mimeType, sizeBytes, capturedAtUnix)
            }).get()
            if (staged) StageResult.STAGED else StageResult.SUPPRESSED
        } catch (t: Throwable) {
            Log.w(TAG, "stagePendingImport failed: $t")
            StageResult.FAILED
        }
    }

    /**
     * Items still awaiting an import decision, oldest capture first, or
     * null when they can't be read (engine not open, DB error). A null
     * is not "nothing pending": callers must leave their state alone.
     */
    fun listPendingImports(limit: Int = 0): List<PendingImport>? {
        if (!nativeAvailable.get()) return mockPendingImports.list(limit)
        if (!isInitialized) return null
        return try {
            val json = queryExecutor.submit(Callable {
                Branchdam.bindingListPendingImports(limit.toLong())
            }).get()
            parsePendingImports(json)
        } catch (t: Throwable) {
            Log.w(TAG, "listPendingImports failed: $t")
            null
        }
    }

    /** Forgets localId (after it was imported). True when a row was removed. */
    fun deletePendingImport(localId: String): Boolean {
        if (localId.isEmpty()) return false
        if (!nativeAvailable.get()) return mockPendingImports.delete(localId)
        if (!isInitialized) return false
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingDeletePendingImport(localId) }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "deletePendingImport failed: $t")
            false
        }
    }

    /** Records that the user skipped localId. True when it was recorded. */
    fun suppressPendingImport(localId: String): Boolean {
        if (localId.isEmpty()) return false
        if (!nativeAvailable.get()) {
            mockPendingImports.suppress(localId)
            return true
        }
        if (!isInitialized) return false
        return try {
            queryExecutor.submit(Callable {
                Branchdam.bindingSuppressPendingImport(localId)
                true
            }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "suppressPendingImport failed: $t")
            false
        }
    }

    /** Whether the user skipped localId. False when it can't be read. */
    fun isImportSuppressed(localId: String): Boolean {
        if (localId.isEmpty()) return false
        if (!nativeAvailable.get()) return mockPendingImports.isSuppressed(localId)
        if (!isInitialized) return false
        return try {
            queryExecutor.submit(Callable { Branchdam.bindingIsImportSuppressed(localId) }).get()
        } catch (t: Throwable) {
            Log.w(TAG, "isImportSuppressed failed: $t")
            false
        }
    }

    /** In-memory stand-in for pending_import when the AAR is absent. */
    @androidx.annotation.VisibleForTesting
    internal val mockPendingImports = MockPendingImportStore()

    private const val MOCK_NAMING_TEMPLATE =
        "{yyyy}/{yyyy}-{mm}-{dd}_{camera_model}/{original_name}"
}

data class ActiveUploadProgress(
    val id: Long,
    val filename: String,
    val bytesSent: Long,
    val totalBytes: Long,
    val speedBytesPerSec: Double,
    val itemIndex: Int,
    val totalItems: Int
) {
    val progressFraction: Float
        get() = if (totalBytes > 0) (bytesSent.toFloat() / totalBytes.toFloat()).coerceIn(0f, 1f) else 0f

    val formattedTransferred: String
        get() = com.branchdam.mobile.ui.gallery.formatFileSize(bytesSent)

    val formattedTotal: String
        get() = com.branchdam.mobile.ui.gallery.formatFileSize(totalBytes)

    val formattedSpeed: String
        get() = if (speedBytesPerSec > 0) "${com.branchdam.mobile.ui.gallery.formatFileSize(speedBytesPerSec.toLong())}/s" else "0 B/s"
}

/**
 * The one-shot gate behind [EngineHolder.awaitInitialized]: [await]
 * blocks until [release] has been called once (the first initialize
 * attempt finished, successfully or not) or the timeout passes, then
 * reports readiness via the caller's `isReady`. Readiness is re-read
 * after the wait rather than carried by the gate, so a later successful
 * initialize (or a shutdown) is what callers see.
 */
internal class FirstAttemptGate {
    private val latch = CountDownLatch(1)

    /** Marks the first attempt finished; later calls are no-ops. */
    fun release() {
        latch.countDown()
    }

    /**
     * Returns [isReady] at once when it is already true; otherwise waits
     * up to [timeoutMs] for [release] and returns [isReady] then. An
     * interrupted wait returns early with the thread's interrupt flag
     * restored.
     */
    fun await(timeoutMs: Long, isReady: () -> Boolean): Boolean {
        if (isReady()) return true
        try {
            latch.await(timeoutMs, TimeUnit.MILLISECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
        return isReady()
    }
}

fun defaultEngineDbPath(filesDir: File): String = File(filesDir, InstallationGuard.DB_NAME).absolutePath

/** How an [EngineHolder.syncBatchDetailed] call ended. */
sealed class SyncBatchOutcome {
    /**
     * The batch finished without error, uploading [uploaded] files and sending
     * [eventsSent] events.
     */
    data class Success(val uploaded: Int = 0, val eventsSent: Int = 0) : SyncBatchOutcome()

    /**
     * The batch failed. [code] is the core's error code (see
     * branchdam.go's Code* constants) or null when the error carried
     * none.
     */
    data class Failed(val code: String?, val message: String) : SyncBatchOutcome()
}

/**
 * Parses the `"uploaded,eventsSent"` string returned by `BindingSyncBatch`.
 * Malformed values fall back to `0,0` so a garbled string stops the drain loop
 * rather than spinning.
 */
internal fun parseSyncBatchCounts(raw: String?): SyncBatchOutcome.Success {
    val parts = raw?.trim()?.split(',') ?: return SyncBatchOutcome.Success()
    if (parts.size != 2) return SyncBatchOutcome.Success()
    val uploaded = parts[0].trim().toIntOrNull()?.coerceAtLeast(0) ?: 0
    val eventsSent = parts[1].trim().toIntOrNull()?.coerceAtLeast(0) ?: 0
    return SyncBatchOutcome.Success(uploaded = uploaded, eventsSent = eventsSent)
}

/** Error codes the core reports that the Android shell acts on. */
object CoreErrorCodes {
    /** The server rejected this device's credentials: re-pair it. */
    const val AUTH_FAILED = "AUTH_FAILED"

    /** The user who paired this device is disabled: wait for an admin, don't re-pair. */
    const val ACCOUNT_DISABLED = "ACCOUNT_DISABLED"

    /** The server predates the asset list, asset detail or collections endpoint: update the server. */
    const val SERVER_UNSUPPORTED = "SERVER_UNSUPPORTED"

    /** No usable answer from the server: unreachable, or a non-2xx status. */
    const val NETWORK_ERROR = "NETWORK_ERROR"

    /**
     * A sync batch ran out of time, or a server download or listing was
     * cancelled. A batch stopped by SetCancelFlag is a success, not this.
     */
    const val CONTEXT_CANCELED = "CONTEXT_CANCELED"

    /** The path is one the server keeps for itself: retrying cannot help. */
    const val PATH_RESERVED = "PATH_RESERVED"

    /** Another live node already holds the path: retrying cannot help. */
    const val PATH_CONFLICT = "PATH_CONFLICT"
}

private val CORE_ERROR_CODE = Regex("""branchdam: ([A-Z][A-Z0-9_]*):""")

/**
 * Extracts the core's error code from a gomobile exception message. The
 * core's errors render as `branchdam: <CODE>: <message>` (branchdam.Error);
 * anything else yields null.
 */
fun coreErrorCode(message: String?): String? =
    message?.let { CORE_ERROR_CODE.find(it)?.groupValues?.get(1) }

/** A camera-roll item awaiting the user's import decision. */
data class PendingImport(
    val localId: String,
    val localPath: String,
    val filename: String,
    val mimeType: String,
    val sizeBytes: Long,
    val capturedAtUnix: Long,
    val createdAtUnix: Long,
)

/**
 * Parses the JSON array BindingListPendingImports returns (the core's
 * queue.PendingImport objects). Rows without a localId are dropped.
 */
fun parsePendingImports(json: String?): List<PendingImport> {
    if (json.isNullOrBlank()) return emptyList()
    val array = org.json.JSONArray(json)
    val out = ArrayList<PendingImport>(array.length())
    for (i in 0 until array.length()) {
        val obj = array.optJSONObject(i) ?: continue
        val localId = obj.optString("localId", "")
        if (localId.isEmpty()) continue
        out.add(
            PendingImport(
                localId = localId,
                localPath = obj.optString("localPath", ""),
                filename = obj.optString("filename", ""),
                mimeType = obj.optString("mimeType", ""),
                sizeBytes = obj.optLong("sizeBytes", 0L),
                capturedAtUnix = obj.optLong("capturedAtUnix", 0L),
                createdAtUnix = obj.optLong("createdAtUnix", 0L),
            )
        )
    }
    return out
}

/**
 * Mirrors the core's pending_import semantics for JVM tests: staging a
 * skipped item is refused, re-staging a pending one refreshes it (keeping
 * its createdAt), suppressing works whether or not the item was staged.
 */
internal class MockPendingImportStore {
    /** Seconds since the epoch stamped as createdAt; tests may replace it. */
    @Volatile
    var clock: () -> Long = { System.currentTimeMillis() / 1000L }

    private val pending = LinkedHashMap<String, PendingImport>()
    private val suppressed = HashSet<String>()

    @Synchronized
    fun stage(item: PendingImport): EngineHolder.StageResult {
        if (item.localId in suppressed) return EngineHolder.StageResult.SUPPRESSED
        val existing = pending[item.localId]
        pending[item.localId] = if (existing != null) item.copy(createdAtUnix = existing.createdAtUnix) else item
        return EngineHolder.StageResult.STAGED
    }

    @Synchronized
    fun list(limit: Int): List<PendingImport> {
        val all = pending.values.sortedWith(compareBy({ it.capturedAtUnix }, { it.localId }))
        return if (limit > 0) all.take(limit) else all
    }

    @Synchronized
    fun delete(localId: String): Boolean {
        val removedPending = pending.remove(localId) != null
        val removedSuppressed = suppressed.remove(localId)
        return removedPending || removedSuppressed
    }

    @Synchronized
    fun suppress(localId: String) {
        pending.remove(localId)
        suppressed.add(localId)
    }

    @Synchronized
    fun isSuppressed(localId: String): Boolean = localId in suppressed

    @Synchronized
    fun clear() {
        pending.clear()
        suppressed.clear()
    }
}

/**
 * The server's disk as the core reports it (`BindingServerStorage`). [known]
 * is false until a handshake carries an ingestTarget; unknown is not full.
 * [paused]: uploads are held back for lack of server space.
 */
data class ServerStorage(
    val known: Boolean = false,
    val freeBytes: Long = 0L,
    val totalBytes: Long = 0L,
    val lowSpace: Boolean = false,
    val paused: Boolean = false,
) {
    companion object {
        val UNKNOWN = ServerStorage()
    }
}
