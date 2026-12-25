package com.branchdam.mobile.otg

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.util.Log
import androidx.annotation.StringRes
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.R
import com.branchdam.mobile.observer.UploadStaging
import com.branchdam.mobile.service.OtgImportNotifier
import com.branchdam.mobile.service.OtgImportWorker
import com.branchdam.mobile.service.SyncScheduler
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileOutputStream
import java.util.Locale
import java.util.UUID
import java.util.concurrent.CancellationException

data class OtgIngestProgress(
    val currentFileIndex: Int,
    val totalFiles: Int,
    val currentFileName: String,
    val bytesProcessed: Long,
    val totalBytes: Long
) {
    val percentage: Float
        get() = if (totalBytes > 0) (bytesProcessed.toFloat() / totalBytes.toFloat()).coerceIn(0f, 1f) else 0f
}

/**
 * One file-level failure observed during an OTG ingest pass. Surfaced in
 * [OtgState.Completed.fileErrors] so the post-ingest dialog can show the
 * user which files were skipped and why (typically "File too large to
 * ingest" when the candidate exceeds [OtgIngestManager.MAX_OTG_STAGE_BYTES]
 * or "Copy failed mid-stream; SD card may be failing" when the bytes copied
 * don't match the candidate's reported sizeBytes).
 */
data class OtgIngestFileError(
    val candidate: OtgMediaCandidate,
    val message: String,
)

sealed class OtgState {
    object Idle : OtgState()
    data class Scanning(val deviceLabel: String) : OtgState()

    /**
     * A card reader was attached but its volume is not readable through
     * the filesystem (the norm since scoped storage). The user has to
     * pick the card's folder through the Storage Access Framework.
     */
    data class NeedsCardAccess(val deviceLabel: String) : OtgState()
    data class AwaitingConfirmation(
        val scanResult: OtgScanResult,
        /** Free space on the phone when the card was scanned. */
        val freeBytes: Long,
    ) : OtgState() {
        /** Whether the whole card fits above the free-space floor. */
        val fitsOnPhone: Boolean
            get() = UploadStaging.fitsAboveFreeSpaceFloor(scanResult.totalSizeBytes, freeBytes)
    }
    data class Ingesting(val progress: OtgIngestProgress) : OtgState()
    data class Completed(
        val importedCount: Int,
        val totalBytes: Long,
        val fileErrors: List<OtgIngestFileError> = emptyList(),
        val otherFiles: OtgOtherFiles = OtgOtherFiles(),
        /** Files not tried because the import stopped at the free-space floor. */
        val notImportedForSpace: Int = 0,
    ) : OtgState()

    /**
     * The import stopped before reaching every file: the reader was
     * detached, or the process was killed. Stays until dismissed.
     */
    data class Interrupted(
        val importedCount: Int,
        val totalFiles: Int,
        val failedCount: Int = 0,
    ) : OtgState()
    data class Error(val message: String) : OtgState()
}

/**
 * Optional callback for hashes the post-copy BLAKE3 verifier observes for a
 * given candidate. The first value is the freshly-computed hash, the second
 * is the prior hash recorded in the queue (empty string when this is the
 * first time we've seen the localID). Used by the OTG ingest pipeline to
 * log a warning when the two differ — usually a sign that the source SD
 * card is returning inconsistent bytes between scans.
 */
typealias OtgHashObserver = (candidate: OtgMediaCandidate, freshHashHex: String, priorHashHex: String) -> Unit

/**
 * Hash-source abstraction used by [OtgIngestManager] for the post-copy
 * BLAKE3 verify step. The first return value is the freshly-computed
 * BLAKE3-256 hex of the staged file, the second is the prior hash for
 * the same `localID` already recorded in the queue (empty string if
 * this is the first time we've seen the file). Returning `null` for the
 * fresh hash means "engine unavailable" — the verifier falls through
 * to the success path and the upload side will recompute the canonical
 * hash later.
 *
 * Production wiring is [DefaultOtgHashProvider], which delegates to
 * the gomobile-bound `EngineHolder`. Tests inject a custom provider to
 * exercise the prior/fresh mismatch case without loading the AAR.
 */
fun interface OtgHashProvider {
    fun lookup(localID: String, stagedFile: File): Pair<String?, String>
}

class DefaultOtgHashProvider : OtgHashProvider {
    override fun lookup(localID: String, stagedFile: File): Pair<String?, String> {
        // In a cold process the engine opens on a background thread; wait
        // for that first attempt so the verify step isn't skipped.
        EngineHolder.awaitInitialized(ENGINE_WAIT_MS)
        val fresh = EngineHolder.computeBlake3Hex(stagedFile.absolutePath)
        val prior = EngineHolder.lookupBlake3ForLocalID(localID)
        return Pair(fresh, prior)
    }
}

/**
 * Adds a verified staged copy to the engine's upload queue. Returns the
 * queue ID (> 0), or 0 when the engine refused it; the staged copy is
 * then deleted and the file reported as skipped.
 */
fun interface OtgEnqueuer {
    fun enqueue(stagedFile: File, candidate: OtgMediaCandidate): Long
}

class DefaultOtgEnqueuer : OtgEnqueuer {
    override fun enqueue(stagedFile: File, candidate: OtgMediaCandidate): Long {
        // enqueueMedia refuses (returns 0) until the engine is open.
        EngineHolder.awaitInitialized(ENGINE_WAIT_MS)
        return EngineHolder.enqueueMedia(
            localPath = stagedFile.absolutePath,
            filename = candidate.fileName,
            capturedAtUnix = candidate.lastModifiedUnix,
            localId = candidate.localId,
        )
    }
}

/**
 * How long the default hash provider and enqueuer wait for the engine's
 * first open attempt (see [EngineHolder.awaitInitialized]). Once that
 * attempt has finished, the wait returns at once.
 */
private const val ENGINE_WAIT_MS = 30_000L

class OtgIngestManager(
    private val context: Context? = null,
    private val scope: CoroutineScope = CoroutineScope(Dispatchers.IO),
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val hashObserver: OtgHashObserver? = null,
    private val hashProvider: OtgHashProvider = DefaultOtgHashProvider(),
    private val enqueuer: OtgEnqueuer = DefaultOtgEnqueuer(),
    private val mediaStatusProvider: (String) -> String = EngineHolder::getMediaStatus,
    private val microVideoEnqueuer: (
        localPath: String,
        filename: String,
        capturedAtUnix: Long,
        localId: String,
    ) -> Long = { localPath, filename, capturedAtUnix, localId ->
        EngineHolder.enqueueMedia(
            localPath = localPath,
            filename = filename,
            capturedAtUnix = capturedAtUnix,
            localId = localId,
        )
    },
    private val lineageEnqueuer: (
        parentLocalID: String,
        childLocalID: String,
        relationshipType: String,
        resolver: String,
        confidence: Double,
    ) -> String = EngineHolder::enqueueLineageEvent,
    private val sessionStore: OtgSessionStore = InMemoryOtgSessionStore(),
    private val importHost: (sessionId: String) -> Unit = {},
    private val onInterrupted: (OtgState.Interrupted) -> Unit = {},
    private val onInterruptionDismissed: () -> Unit = {},
    /** Starts an upload run for what an import has queued. */
    private val syncTrigger: () -> Unit = {},
    /** Usable bytes on the filesystem that holds the given staging directory. */
    private val freeSpaceProvider: (File) -> Long = { dir ->
        generateSequence(dir.absoluteFile) { it.parentFile }.firstOrNull { it.exists() }?.usableSpace ?: 0L
    },
) {
    private val _state = MutableStateFlow<OtgState>(OtgState.Idle)
    val state: StateFlow<OtgState> = _state.asStateFlow()

    /**
     * The current scan or import run. A cancelled import clears its state
     * only while it is still this job (see [confirmImport]). Guarded by
     * [jobLock]: the UI thread replaces it while a cancelled run on
     * [scope] checks it.
     */
    private var inFlightJob: Job? = null

    /**
     * Guards [inFlightJob] and every write to [_state]: [replaceInFlight]'s
     * swap, [clearRunAndPublish]'s clear-and-write, [publishIfCurrent]'s and
     * [clearIfCurrent]'s check-and-write are atomic with respect to each
     * other. Nothing inside it suspends.
     */
    private val jobLock = Any()

    /** The running import, or null. Guarded by [jobLock]. */
    private var session: OtgImportSession? = null

    /**
     * The USB device behind the current state, when a card event started
     * it; null for a folder picked by hand. Guarded by [jobLock].
     */
    private var deviceId: String? = null

    /** A card event held back by [deferIfBusy]. Guarded by [jobLock]. */
    private var deferredCard: DeferredCard? = null

    private class DeferredCard(val deviceId: String?, val replay: () -> Unit)

    init {
        // A session on disk at construction outlived its process.
        sessionStore.load()?.let { _state.value = it.interrupted() }
        releaseTreeGrant()
    }

    /**
     * Called when a USB mass storage / SD card is attached or selected via SAF.
     * Starts background scanning and transitions to AwaitingConfirmation upon completion.
     */
    fun onCardDetected(deviceLabel: String, directory: File, usbDeviceId: String? = null) {
        if (deferIfBusy(usbDeviceId) { onCardDetected(deviceLabel, directory, usbDeviceId) }) return
        synchronized(jobLock) { deviceId = usbDeviceId }
        startRun {
            val thisRun = coroutineContext[Job]
            publishIfCurrent(thisRun, OtgState.Scanning(deviceLabel))
            val result = withContext(ioDispatcher) {
                OtgCardScanner.scanDirectory(directory, deviceLabel)
            }
            if (result.candidates.isNotEmpty()) {
                publishIfCurrent(thisRun, awaitingConfirmation(result))
            } else {
                publishIfCurrent(thisRun, OtgState.Idle)
            }
        }
    }

    /**
     * Called when a card reader is attached but no readable mount was
     * found. Asks the user to pick the card through the system folder
     * picker instead of guessing a path (the phone's own DCIM is never a
     * fallback: importing it would re-upload the camera roll as if it
     * came from the card).
     */
    fun onCardNeedsAccess(deviceLabel: String, usbDeviceId: String? = null) {
        if (deferIfBusy(usbDeviceId) { onCardNeedsAccess(deviceLabel, usbDeviceId) }) return
        synchronized(jobLock) { deviceId = usbDeviceId }
        clearRunAndPublish(OtgState.NeedsCardAccess(deviceLabel))
    }

    /**
     * Called when a SAF DocumentTree URI is provided by the user.
     */
    fun onDocumentTreeSelected(
        treeUri: Uri,
        deviceLabel: String = text(R.string.otg_default_device_label, DEFAULT_DEVICE_LABEL),
    ) {
        synchronized(jobLock) {
            // Picked in answer to a card event: that reader stays the one in use.
            if (_state.value !is OtgState.NeedsCardAccess) deviceId = null
        }
        takeTreeGrant(treeUri)
        startRun {
            val thisRun = coroutineContext[Job]
            publishIfCurrent(thisRun, OtgState.Scanning(deviceLabel))
            val result = withContext(ioDispatcher) {
                if (context != null) {
                    OtgCardScanner.scanDocumentTree(context, treeUri, deviceLabel)
                } else {
                    OtgScanResult(deviceLabel, treeUri.toString(), emptyList())
                }
            }
            // The user picked this folder on purpose: say so when it holds
            // nothing importable instead of silently closing.
            publishIfCurrent(
                thisRun,
                if (result.candidates.isNotEmpty()) {
                    awaitingConfirmation(result)
                } else {
                    val empty = text(R.string.otg_error_no_media_in_folder, NO_MEDIA_IN_FOLDER)
                    val notice = context?.let { result.otherFiles.notice(it.resources) }
                    OtgState.Error(listOfNotNull(empty, notice).joinToString("\n\n"))
                },
            )
        }
    }

    /**
     * Human confirmation hook to proceed with the ingest. Each candidate
     * is copied into [destinationDir] (a fresh session directory under
     * [OtgStaging.root] by default), verified, and enqueued through
     * [enqueuer]. A file that fails any step is skipped and reported in
     * [OtgState.Completed.fileErrors]; the rest of the card still imports.
     * A sync is started after the first queued file, and again when the
     * run ends, however it ends, if anything was queued.
     * The run stops at the first file that would leave less than
     * [UploadStaging.MIN_FREE_SPACE_BYTES] free; it and the files after it
     * are counted in [OtgState.Completed.notImportedForSpace].
     * [onFileStaged] runs after a successful enqueue.
     */
    fun confirmImport(
        scanResult: OtgScanResult,
        destinationDir: File = defaultSessionDir(),
        onFileStaged: (file: File, candidate: OtgMediaCandidate) -> Unit = { _, _ -> }
    ) {
        val newSession = OtgImportSession(UUID.randomUUID().toString(), scanResult.candidates.size)
        startRun(newSession) {
            val thisRun = coroutineContext[Job]
            val candidates = scanResult.candidates
            val totalBytes = scanResult.totalSizeBytes
            // bytesProcessed drives the progress bar and also counts
            // skipped files; importedBytes is what actually got queued.
            var bytesProcessed = 0L
            var importedBytes = 0L
            var importedCount = 0
            // Set on the IO thread: a run cancelled during the enqueue never
            // counts the file, but it is queued all the same.
            var queuedAny = false
            var notImportedForSpace = 0
            val fileErrors = mutableListOf<OtgIngestFileError>()

            if (!destinationDir.exists()) {
                destinationDir.mkdirs()
            }

            try {
                for ((index, candidate) in candidates.withIndex()) {
                    if (!isActive) break

                    publishIfCurrent(
                        thisRun,
                        OtgState.Ingesting(
                            OtgIngestProgress(
                                currentFileIndex = index + 1,
                                totalFiles = candidates.size,
                                currentFileName = candidate.fileName,
                                bytesProcessed = bytesProcessed,
                                totalBytes = totalBytes
                            )
                        ),
                    )

                    val stageResult = withContext(ioDispatcher) {
                        copyCandidateToStage(candidate, destinationDir)
                    }
                    bytesProcessed += candidate.sizeBytes.coerceAtLeast(0L)

                    val stagedFile = when (stageResult) {
                        is StageResult.Success -> stageResult.stagedFile
                        is StageResult.Failure -> {
                            fileErrors += OtgIngestFileError(candidate, stageResult.message)
                            recordProgress(thisRun, importedCount, fileErrors.size)
                            continue
                        }
                        StageResult.OutOfSpace -> {
                            notImportedForSpace = candidates.size - index
                            break
                        }
                    }
                    val enqueueFailure = withContext(ioDispatcher) {
                        enqueueStaged(stagedFile, candidate).also { failure ->
                            if (failure == null && !queuedAny) {
                                queuedAny = true
                                triggerSync()
                            }
                        }
                    }
                    if (enqueueFailure != null) {
                        fileErrors += OtgIngestFileError(candidate, enqueueFailure)
                        recordProgress(thisRun, importedCount, fileErrors.size)
                        continue
                    }
                    importedBytes += candidate.sizeBytes
                    importedCount++
                    recordProgress(thisRun, importedCount, fileErrors.size)
                    try {
                        onFileStaged(stagedFile, candidate)
                    } catch (ce: CancellationException) {
                        throw ce
                    } catch (e: Exception) {
                        // The file is already queued; a failing observer
                        // must not abort the rest of the card.
                        Log.w(TAG, "onFileStaged failed for ${candidate.fileName}", e)
                    }
                }

                if (isActive) {
                    finishIfCurrent(
                        thisRun,
                        OtgState.Completed(
                            importedCount = importedCount,
                            totalBytes = importedBytes,
                            fileErrors = fileErrors,
                            otherFiles = scanResult.otherFiles,
                            notImportedForSpace = notImportedForSpace,
                        ),
                    )
                }
            } catch (ce: CancellationException) {
                // Cancelled by the user (cancelImport or reset already set
                // Idle and cleared inFlightJob) or by a newer run, such as
                // a card event publishing NeedsCardAccess or a second
                // confirmImport publishing its own Ingesting. Either way
                // the state belongs to someone else now. Only a run that is
                // still the current one (cancelled with its scope) clears
                // its own progress: checking the run, not the state type,
                // keeps a late cancellation from dismissing a newer
                // Ingesting.
                clearIfCurrent(thisRun)
            } catch (e: Exception) {
                val reason = e.message ?: text(R.string.otg_error_unknown, UNKNOWN_ERROR)
                finishIfCurrent(
                    thisRun,
                    OtgState.Error(text(R.string.otg_error_import_failed, IMPORT_FAILED, reason)),
                )
            } finally {
                // The run the first file started may already have drained
                // the queue, so the files after it need their own.
                if (queuedAny) {
                    withContext(NonCancellable + ioDispatcher) { triggerSync() }
                }
            }
        }
    }

    /** A failure here must not fail the import: the files stay queued. */
    private fun triggerSync() {
        try {
            syncTrigger()
        } catch (e: Exception) {
            Log.w(TAG, "could not start a sync after the card import", e)
        }
    }

    /**
     * Human cancellation hook to reject or skip the ingest.
     */
    fun cancelImport() {
        synchronized(jobLock) { deferredCard = null }
        discard()
    }

    /**
     * Resets state back to Idle after viewing completion, interruption or
     * error, then handles a card that was attached in the meantime.
     */
    fun reset() {
        val next = synchronized(jobLock) { deferredCard.also { deferredCard = null } }
        discard()
        next?.replay?.invoke()
    }

    /**
     * Called when a USB mass storage device is unplugged. Only the device
     * in use matters; for a hand-picked folder, whose device is unknown,
     * that is assumed when no other storage is left
     * ([otherStorageAttached]). A running import ends as
     * [OtgState.Interrupted]; a result already on screen stays.
     */
    fun onDeviceDetached(usbDeviceId: String, otherStorageAttached: Boolean) {
        val interrupted = synchronized(jobLock) {
            if (deferredCard?.deviceId == usbDeviceId) deferredCard = null
            val inUse = deviceId?.let { it == usbDeviceId } ?: !otherStorageAttached
            if (!inUse) return
            when {
                session != null -> interruptLocked()
                _state.value is OtgState.NeedsCardAccess ||
                    _state.value is OtgState.Scanning ||
                    _state.value is OtgState.AwaitingConfirmation -> {
                    discard()
                    null
                }
                else -> null
            }
        }
        interrupted?.let(onInterrupted)
    }

    /** Ends the import [sessionId] as interrupted, if it is still running. */
    fun interruptImport(sessionId: String) {
        val interrupted = synchronized(jobLock) {
            if (session?.id == sessionId) interruptLocked() else null
        }
        interrupted?.let(onInterrupted)
    }

    fun isImportRunning(sessionId: String): Boolean = synchronized(jobLock) { session?.id == sessionId }

    /** The stored session stays until the user dismisses the result. */
    private fun interruptLocked(): OtgState.Interrupted? {
        val result = session?.interrupted() ?: return null
        clearRunAndPublish(result)
        releaseTreeGrant()
        return result
    }

    /** Ends everything about the current run and goes to Idle. */
    private fun discard() {
        synchronized(jobLock) {
            val wasInterrupted = _state.value is OtgState.Interrupted
            clearRunAndPublish(OtgState.Idle)
            sessionStore.clear()
            releaseTreeGrant()
            if (wasInterrupted) onInterruptionDismissed()
        }
    }

    /**
     * Holds a card event back while an import runs or its interruption is
     * still unread, so neither is silently replaced. [reset] replays it.
     */
    private fun deferIfBusy(usbDeviceId: String?, replay: () -> Unit): Boolean = synchronized(jobLock) {
        val busy = session != null || _state.value is OtgState.Interrupted
        if (busy) deferredCard = DeferredCard(usbDeviceId, replay)
        busy
    }

    private fun recordProgress(run: Job?, done: Int, failed: Int) {
        synchronized(jobLock) {
            if (inFlightJob !== run) return
            val updated = session?.copy(done = done, failed = failed) ?: return
            session = updated
            sessionStore.save(updated)
        }
    }

    /** Publishes a run's final state and drops its stored session. */
    private fun finishIfCurrent(run: Job?, next: OtgState) {
        synchronized(jobLock) {
            if (inFlightJob !== run) return
            session = null
            sessionStore.clear()
            releaseTreeGrant()
            _state.value = next
        }
    }

    /**
     * The picker's grant ends with the activity; persist it so the copy
     * can outlive that.
     */
    private fun takeTreeGrant(treeUri: Uri) {
        val resolver = context?.contentResolver ?: return
        releaseTreeGrant()
        // A grant some other feature already holds is not ours to release.
        if (resolver.persistedUriPermissions.any { it.uri == treeUri }) return
        try {
            resolver.takePersistableUriPermission(treeUri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
            sessionStore.grantUri = treeUri.toString()
        } catch (e: SecurityException) {
            Log.w(TAG, "could not persist the card folder grant", e)
        }
    }

    private fun releaseTreeGrant() {
        val held = sessionStore.grantUri ?: return
        try {
            context?.contentResolver?.releasePersistableUriPermission(
                Uri.parse(held),
                Intent.FLAG_GRANT_READ_URI_PERMISSION,
            )
        } catch (e: SecurityException) {
            Log.w(TAG, "card folder grant already gone", e)
        }
        sessionStore.grantUri = null
    }

    /**
     * Launches [block] as the new current run. It is started lazily, after
     * [replaceInFlight] has made it current, so its body (and its
     * cancellation handler) never runs while [inFlightJob] still names an
     * older run, and every state it publishes comes after the swap.
     */
    private fun startRun(import: OtgImportSession? = null, block: suspend CoroutineScope.() -> Unit) {
        val run = scope.launch(start = CoroutineStart.LAZY, block = block)
        synchronized(jobLock) {
            replaceInFlight(run)
            if (import != null) {
                session = import
                sessionStore.save(import)
            }
        }
        // Before the run starts, so the host is in place for the first file.
        if (import != null) importHost(import.id)
        run.start()
    }

    /**
     * Makes [next] the current run and cancels the previous one, as one
     * step under [jobLock]. [next] is assigned before the cancel: a
     * cancelled run's handler, inline on this thread or later on another,
     * can never find itself still current.
     */
    private fun replaceInFlight(next: Job?) {
        synchronized(jobLock) {
            val previous = inFlightJob
            inFlightJob = next
            session = null
            previous?.cancel()
        }
    }

    /**
     * Ends the current run (if any) and publishes [next] as one step under
     * [jobLock], so a [startRun] on another thread cannot land between the
     * clear and the write and have its first state overwritten.
     */
    private fun clearRunAndPublish(next: OtgState) {
        synchronized(jobLock) {
            replaceInFlight(null)
            _state.value = next
        }
    }

    /**
     * Publishes [next] only while [run] is the current run, checked and
     * written under [jobLock]. A run's `isActive` check alone leaves a
     * window: cancelled right after it, a stale run would overwrite the
     * newer run's state. Every state a run publishes goes through here.
     */
    private fun publishIfCurrent(run: Job?, next: OtgState) {
        synchronized(jobLock) {
            if (inFlightJob === run) {
                _state.value = next
            }
        }
    }

    /**
     * A cancelled run's cleanup: clears the state to Idle only while [run]
     * is still the current run. The check, the write and the clear happen
     * under [jobLock], so a [replaceInFlight] on another thread cannot slip
     * in between the check and the write and have its newer state
     * (Scanning, Ingesting, NeedsCardAccess) overwritten with Idle.
     */
    private fun clearIfCurrent(run: Job?) {
        synchronized(jobLock) {
            if (inFlightJob === run) {
                inFlightJob = null
                session = null
                _state.value = OtgState.Idle
            }
        }
    }

    /**
     * Enqueues a verified staged copy. Returns null on success, or the
     * user-facing reason it was skipped; the staged copy is then deleted
     * so nothing unqueued lingers in staging.
     */
    private fun enqueueStaged(stagedFile: File, candidate: OtgMediaCandidate): String? {
        val id = try {
            enqueuer.enqueue(stagedFile, candidate)
        } catch (ce: CancellationException) {
            stagedFile.delete()
            throw ce
        } catch (e: Exception) {
            Log.w(TAG, "enqueue failed for ${candidate.fileName}", e)
            0L
        }
        if (id <= 0L) {
            stagedFile.delete()
            return text(R.string.otg_error_enqueue_failed, ENQUEUE_FAILED)
        }
        enqueueMicroVideoIfPresent(stagedFile, candidate)
        return null
    }

    /**
     * Extracts and queues the embedded micro video from the verified
     * [stagedFile] when [candidate] is a motion photo still, linking it to
     * [OtgMediaCandidate.localId] via `MOTION_PHOTO_CONTAINS`.
     */
    private fun enqueueMicroVideoIfPresent(stagedFile: File, candidate: OtgMediaCandidate) {
        if (candidate.isVideo) return
        UploadStaging.enqueueMicroVideo(
            stagedFile = stagedFile,
            parentLocalID = candidate.localId,
            childLocalID = "${candidate.localId}/microvideo",
            displayName = candidate.fileName,
            capturedAtUnix = candidate.lastModifiedUnix,
            enqueueMedia = microVideoEnqueuer,
            enqueueLineageEvent = lineageEnqueuer,
            statusProvider = mediaStatusProvider,
        )
    }

    /**
     * A user-facing message from strings.xml, formatted with [args]. JVM
     * unit tests build the manager without a Context; they get the
     * English [fallback], formatted with the same [args], which must be
     * the resource's own text (OtgIngestManagerFallbackTest pins that).
     */
    private fun text(@StringRes id: Int, fallback: String, vararg args: Any): String =
        context?.getString(id, *args)
            ?: if (args.isEmpty()) fallback else String.format(Locale.ROOT, fallback, *args)

    private fun stagingRoot(): File = context?.let { OtgStaging.root(it) }
        ?: File(System.getProperty("java.io.tmpdir"), "otg_staging")

    private fun defaultSessionDir(): File = OtgStaging.newSessionDir(stagingRoot())

    private suspend fun awaitingConfirmation(result: OtgScanResult): OtgState.AwaitingConfirmation =
        OtgState.AwaitingConfirmation(result, withContext(ioDispatcher) { freeSpaceProvider(stagingRoot()) })

    /**
     * Internal sealed result of [copyCandidateToStage]. Surfaces the
     * per-file error strings (size cap exceeded, mid-stream copy failure)
     * to [confirmImport] without throwing — a failure on one file must
     * not abort the rest of the scan.
     */
    private sealed class StageResult {
        data class Success(val stagedFile: File) : StageResult()
        data class Failure(val message: String) : StageResult()

        /** The copy would break, or has hit, the free-space limit. */
        object OutOfSpace : StageResult()
    }

    /**
     * Copies a candidate media file from the SD card (or SAF DocumentTree)
     * into [stageDir]. Verifies the copy produced exactly the bytes the
     * candidate's filesystem metadata claimed, then computes a fresh
     * BLAKE3-256 over the staged file via the Go engine. Returns a
     * [StageResult.Success] when all three checks pass; otherwise a
     * [StageResult.Failure] carrying a user-facing reason. The staged
     * file is deleted on any failure so a subsequent ingest pass doesn't
     * try to upload a corrupt partial.
     */
    private fun copyCandidateToStage(candidate: OtgMediaCandidate, stageDir: File): StageResult {
        if (candidate.sizeBytes > MAX_OTG_STAGE_BYTES) {
            return StageResult.Failure(
                text(
                    R.string.otg_error_file_too_large,
                    FILE_TOO_LARGE,
                    OtgMediaCandidate.formatBytes(candidate.sizeBytes),
                    OtgMediaCandidate.formatBytes(MAX_OTG_STAGE_BYTES),
                ),
            )
        }
        if (candidate.sizeBytes < 0) {
            return StageResult.Failure(text(R.string.otg_error_invalid_size, INVALID_SIZE))
        }

        val targetFile = OtgStaging.stagedFile(stageDir, candidate.relativePath)
            ?: return StageResult.Failure(
                text(R.string.otg_error_unsafe_path, UNSAFE_PATH, candidate.relativePath),
            )
        val partFile = OtgStaging.partFileFor(targetFile)
        // Shared with the gallery and automatic-import staging, which may be copying now.
        val claim = try {
            UploadStaging.claimSpace(candidate.sizeBytes) { freeSpaceProvider(stageDir) }
        } catch (e: UploadStaging.InsufficientSpaceException) {
            Log.w(TAG, "no room for ${candidate.fileName}", e)
            return StageResult.OutOfSpace
        }
        targetFile.parentFile?.mkdirs()

        try {
            val input = when {
                candidate.uri.startsWith("content://") && context != null ->
                    context.contentResolver.openInputStream(Uri.parse(candidate.uri))
                        ?: return StageResult.Failure(
                            text(R.string.otg_error_open_stream, OPEN_STREAM_FAILED, candidate.uri),
                        )
                candidate.uri.startsWith("file:/") -> File(java.net.URI(candidate.uri)).inputStream()
                else -> File(candidate.uri).inputStream()
            }
            // Copy to a .part file, flush it to disk, then rename: a crash
            // mid-copy never leaves a truncated file under the final name.
            val copiedBytes = input.use { stream ->
                FileOutputStream(partFile).use { output ->
                    val n = UploadStaging.copyWithinFloor(stream, output, claim)
                    output.fd.sync()
                    n
                }
            }

            if (copiedBytes != candidate.sizeBytes) {
                partFile.delete()
                return StageResult.Failure(
                    text(
                        R.string.otg_error_copy_truncated,
                        COPY_TRUNCATED,
                        OtgMediaCandidate.formatBytes(copiedBytes),
                        OtgMediaCandidate.formatBytes(candidate.sizeBytes),
                    ),
                )
            }
            if (!partFile.renameTo(targetFile)) {
                partFile.delete()
                return StageResult.Failure(
                    text(R.string.otg_error_finish_copy_failed, FINISH_COPY_FAILED),
                )
            }
            if (targetFile.length() != candidate.sizeBytes) {
                targetFile.delete()
                return StageResult.Failure(
                    text(
                        R.string.otg_error_size_mismatch,
                        SIZE_MISMATCH,
                        OtgMediaCandidate.formatBytes(targetFile.length()),
                        OtgMediaCandidate.formatBytes(candidate.sizeBytes),
                    ),
                )
            }

            val (freshHash, priorHash) = hashProvider.lookup(candidate.localId, targetFile)
            if (freshHash == null) {
                // Engine unavailable / hash skipped — fall through; the
                // upload side will compute the canonical hash later.
                Log.w(TAG, "BLAKE3 verify skipped for ${candidate.fileName}: engine unavailable")
                return StageResult.Success(targetFile)
            }

            hashObserver?.invoke(candidate, freshHash, priorHash)

            if (priorHash.isNotEmpty() && priorHash != freshHash) {
                Log.w(
                    TAG,
                    "BLAKE3 mismatch for ${candidate.fileName} (localID=${candidate.localId}): " +
                        "prior=$priorHash fresh=$freshHash — SD card may be returning inconsistent bytes"
                )
                // T2-7b: the audit's whole point was that a corrupt SD
                // card returning inconsistent bytes for the same file
                // must not silently proceed to the uploader. Delete the
                // staged copy and surface a per-file error so the
                // confirmation dialog can show the user which file was
                // skipped and why. (PR #91 only logged the mismatch —
                // the staged file was still handed to the uploader.)
                targetFile.delete()
                return StageResult.Failure(
                    text(R.string.otg_error_hash_mismatch, HASH_MISMATCH, candidate.fileName, freshHash, priorHash),
                )
            }

            return StageResult.Success(targetFile)
        } catch (ce: CancellationException) {
            partFile.delete()
            targetFile.delete()
            throw ce
        } catch (e: Exception) {
            partFile.delete()
            targetFile.delete()
            // Something else filled the phone while this file was copying.
            if (UploadStaging.isOutOfSpaceError(e)) return StageResult.OutOfSpace
            return StageResult.Failure(
                text(R.string.otg_error_copy_failed, COPY_FAILED, e.message ?: e.javaClass.simpleName),
            )
        } finally {
            claim.release()
        }
    }

    companion object {
        private const val TAG = "OtgIngestManager"

        // English text of the R.string.otg_error_* resources, for a
        // manager without a Context. OtgIngestManagerFallbackTest checks
        // each one against its resource.

        /** R.string.otg_error_no_media_in_folder. */
        internal const val NO_MEDIA_IN_FOLDER =
            "No photos or videos were found in the selected folder. Choose the card's root or its DCIM folder."

        /** R.string.otg_error_enqueue_failed. */
        internal const val ENQUEUE_FAILED = "Could not add to the upload queue"

        /** R.string.otg_error_unsafe_path; its one argument is the file's path on the card. */
        internal const val UNSAFE_PATH = "Skipped file with an unsafe path: %1\$s"

        /** R.string.otg_error_finish_copy_failed. */
        internal const val FINISH_COPY_FAILED = "Could not finish the staged copy"

        /** R.string.otg_default_device_label. */
        internal const val DEFAULT_DEVICE_LABEL = "SD Card"

        /** R.string.otg_error_unknown. */
        internal const val UNKNOWN_ERROR = "Unknown error"

        /** R.string.otg_error_import_failed. */
        internal const val IMPORT_FAILED = "Failed to import SD card media: %1\$s"

        /** R.string.otg_error_file_too_large. */
        internal const val FILE_TOO_LARGE = "File too large to ingest (%1\$s > %2\$s cap)"

        /** R.string.otg_error_invalid_size. */
        internal const val INVALID_SIZE = "Skipped file with invalid size metadata"

        /** R.string.otg_error_open_stream. */
        internal const val OPEN_STREAM_FAILED = "Could not open stream for content URI: %1\$s"

        /** R.string.otg_error_copy_truncated. */
        internal const val COPY_TRUNCATED = "Copy failed mid-stream; SD card may be failing (got %1\$s, expected %2\$s)"

        /** R.string.otg_error_size_mismatch. */
        internal const val SIZE_MISMATCH = "Staged file size mismatch (got %1\$s, expected %2\$s)"

        /** R.string.otg_error_hash_mismatch. */
        internal const val HASH_MISMATCH = "BLAKE3 mismatch: %1\$s re-hashed to %2\$s but the queue has %3\$s for the same localID — SD card may be returning inconsistent bytes"

        /** R.string.otg_error_copy_failed. */
        internal const val COPY_FAILED = "Copy failed: %1\$s"

        /**
         * Per-file size cap for staged copies. Chosen to comfortably
         * exceed the largest plausible single capture (a 4K ProRes RAW
         * clip tops out around 30 GB/hour) while still refusing obviously
         * bogus values from a corrupt SD card metadata read. Surfaced as
         * "File too large to ingest" in the post-pass summary when hit.
         */
        const val MAX_OTG_STAGE_BYTES: Long = 50L * 1024L * 1024L * 1024L

        @Volatile
        private var instance: OtgIngestManager? = null

        fun getInstance(context: Context): OtgIngestManager {
            return instance ?: synchronized(this) {
                instance ?: context.applicationContext.let { app ->
                    OtgIngestManager(
                        context = app,
                        sessionStore = PrefsOtgSessionStore(app),
                        importHost = { OtgImportWorker.start(app, it) },
                        onInterrupted = { OtgImportNotifier.showInterrupted(app, it) },
                        onInterruptionDismissed = { OtgImportNotifier.cancelInterrupted(app) },
                        syncTrigger = { SyncScheduler.triggerImmediateSync(app) },
                    )
                }.also { instance = it }
            }
        }
    }
}
