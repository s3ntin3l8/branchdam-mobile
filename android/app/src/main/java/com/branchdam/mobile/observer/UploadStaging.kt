package com.branchdam.mobile.observer

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.util.Log
import androidx.core.content.ContextCompat
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.lineage.MotionPhotoExtractor
import com.branchdam.mobile.otg.OtgStaging
import com.branchdam.mobile.triage.LocalFileState
import com.branchdam.mobile.triage.queryLocalFileState
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.util.UUID
import java.util.concurrent.CancellationException

internal typealias UploadEnqueuer = (
    localPath: String,
    filename: String,
    capturedAtUnix: Long,
    localId: String,
    baseline: LocalFileState,
) -> Long

internal typealias LineageEnqueuer = (
    parentLocalID: String,
    childLocalID: String,
    relationshipType: String,
    resolver: String,
    confidence: Double,
) -> String

/** Where the bytes the Go engine hashes and uploads come from. */
enum class UploadSource {
    /** API 28: legacy storage; the MediaStore DATA path is readable and unredacted. */
    DATA_PATH,

    /**
     * API 29+ with ACCESS_MEDIA_LOCATION: copy the original bytes
     * (`MediaStore.setRequireOriginal`) into the no-backup staging dir.
     */
    STAGE_ORIGINAL,

    /**
     * API 29+ without ACCESS_MEDIA_LOCATION: copy what the ContentResolver
     * serves (location redacted). Still staged because scoped storage
     * makes the DATA path unreadable on API 29.
     */
    STAGE_REDACTED,
}

/** Pure decision: how an item should be read for upload. */
fun chooseUploadSource(sdkInt: Int, hasMediaLocation: Boolean): UploadSource = when {
    sdkInt < 29 -> UploadSource.DATA_PATH
    hasMediaLocation -> UploadSource.STAGE_ORIGINAL
    else -> UploadSource.STAGE_REDACTED
}

/**
 * A path the Go engine can open for an item, and whether the bytes
 * behind it are the item's *original* content.
 *
 * A location-redacted copy is not the original: the server archives the
 * stripped bytes, so a hash match says nothing about the original and
 * the item must never be reclaimed (#303).
 */
data class UploadPath(val path: String, val isOriginal: Boolean)

/**
 * A staged copy of an item's bytes and whether it holds the item's
 * original bytes (#303).
 */
internal data class StagedFile(val file: File, val isOriginal: Boolean)

/**
 * Pure decision: does a staged copy hold the item's original bytes?
 *
 * [requireOriginal] is true when the staging asked for the unredacted
 * original (`MediaStore.setRequireOriginal`), and [originalRead] is true
 * only when that open actually succeeded. A refused original (the
 * permission was revoked between the check and the open) falls back to
 * the redacted bytes, so the copy is not the original.
 */
internal fun stagedUploadIsOriginal(requireOriginal: Boolean, originalRead: Boolean): Boolean =
    requireOriginal && originalRead

/**
 * Pure decision: the legacy (API < 29) DATA path. Nothing redacts the
 * location metadata before API 29, so the path holds the original bytes.
 */
internal fun legacyDataPath(filePath: String): UploadPath? =
    filePath.takeIf { it.isNotEmpty() }?.let { UploadPath(it, isOriginal = true) }

/**
 * Pure decision: the fallback to the DATA path used when staging failed
 * on API 30+ (FUSE makes the path readable there). Its location metadata
 * is redacted, so it never holds the original bytes.
 */
internal fun redactedDataPathFallback(sdkInt: Int, filePath: String): UploadPath? =
    if (sdkInt >= Build.VERSION_CODES.R && filePath.isNotEmpty()) {
        UploadPath(filePath, isOriginal = false)
    } else {
        null
    }

/**
 * Produces a file path the Go engine can `os.Open` for a MediaStore item.
 *
 * Since API 29 a camera-roll file read through its DATA path (or a plain
 * content URI) has its GPS EXIF redacted, so the archived bytes and hashes
 * would differ from the original. The engine opens a path, both at enqueue
 * (hash) and later in `syncBatch` (upload), possibly after a process
 * restart -- so a `/proc/self/fd` path would not survive. Instead the
 * original bytes are copied into `noBackupFilesDir/upload_staging` and
 * that path is enqueued; [cleanup] deletes each copy once the engine
 * reports its upload COMPLETED.
 *
 * A copy that is not the original (a redacted stage, a refused original,
 * the DATA-path fallback) is reported as such: the reclaim baseline of
 * such an item must be dropped, because the archived bytes are not the
 * original's and the original may never be reclaimed (#303).
 */
object UploadStaging {
    private const val TAG = "UploadStaging"
    private const val DIR_NAME = "upload_staging"
    private const val PART_SUFFIX = ".part"

    /** Suffix of the staged micro video of a motion photo. */
    private const val MICRO_VIDEO_SUFFIX = "_microvideo.mp4"

    /** An interrupted copy is abandoned after this long. */
    internal const val PART_GRACE_MS = 60L * 60L * 1000L

    /** Stop staging new auto-import copies once awaiting copies reach 2 GiB. */
    internal const val MAX_STAGING_BYTES = 2L * 1024L * 1024L * 1024L

    /** Stop staging new auto-import copies if free space would drop below 1 GiB. */
    internal const val MIN_FREE_SPACE_BYTES = 1L * 1024L * 1024L * 1024L

    /** Total bytes currently occupied by staged files awaiting upload. */
    internal fun stagedBytes(context: Context): Long =
        stagingDir(context).listFiles().orEmpty().sumOf { if (it.isFile) it.length() else 0L }

    /** Number of completed staged copies awaiting upload (excludes in-flight `.part` files). */
    internal fun stagedCopyCount(context: Context): Int =
        stagingDir(context).listFiles().orEmpty().count { it.isFile && !it.name.endsWith(PART_SUFFIX) }

    /** Total bytes of completed staged copies awaiting upload (excludes in-flight `.part` files). */
    internal fun stagedCopyBytes(context: Context): Long =
        stagingDir(context).listFiles().orEmpty().sumOf {
            if (it.isFile && !it.name.endsWith(PART_SUFFIX)) it.length() else 0L
        }

    /** Usable bytes on the filesystem hosting the staging directory. */
    internal fun usableStagingSpaceBytes(context: Context): Long {
        val dir = stagingDir(context)
        if (!dir.exists()) dir.mkdirs()
        return if (dir.exists()) dir.usableSpace else context.noBackupFilesDir.usableSpace
    }

    /**
     * Pure decision: whether another copy of [itemSizeBytes] can be staged
     * without exceeding [maxStagingBytes] (one larger item is allowed when
     * none wait) or dropping usable space below [minFreeSpaceBytes].
     */
    internal fun hasStagingBudget(
        itemSizeBytes: Long,
        currentStagedBytes: Long,
        usableSpaceBytes: Long,
        maxStagingBytes: Long = MAX_STAGING_BYTES,
        minFreeSpaceBytes: Long = MIN_FREE_SPACE_BYTES,
    ): Boolean {
        if (usableSpaceBytes - itemSizeBytes < minFreeSpaceBytes) return false
        if (currentStagedBytes == 0L) return true
        return currentStagedBytes < maxStagingBytes && currentStagedBytes + itemSizeBytes <= maxStagingBytes
    }

    internal fun hasStagingBudget(context: Context, itemSizeBytes: Long): Boolean {
        if (chooseUploadSource(Build.VERSION.SDK_INT, hasMediaLocationPermission(context)) == UploadSource.DATA_PATH) {
            return true
        }
        return hasStagingBudget(
            itemSizeBytes = itemSizeBytes,
            currentStagedBytes = stagedBytes(context),
            usableSpaceBytes = usableStagingSpaceBytes(context),
        )
    }

    /**
     * Per-pass staging budget tracker: reads [stagedBytes] and [usableStagingSpaceBytes]
     * once at the start of a scan pass and updates the totals locally as copies are staged.
     *
     * All operations are synchronized so concurrent staging tasks cannot oversubscribe
     * the budget. Use [tryReserve] before starting a copy and [releaseReservation] if
     * the copy or enqueue fails.
     */
    internal class PassBudget(
        private val context: Context,
        private val usesDataPath: Boolean,
        private var currentStagedBytes: Long,
        private var usableSpaceBytes: Long,
    ) {
        private val lock = Any()

        /**
         * Atomically checks whether [itemSizeBytes] fits in the staging budget
         * and reserves it before the copy starts. Returns true if reserved.
         */
        fun tryReserve(itemSizeBytes: Long): Boolean = synchronized(lock) {
            if (usesDataPath) return@synchronized true
            if (!hasStagingBudget(itemSizeBytes, currentStagedBytes, usableSpaceBytes)) {
                return@synchronized false
            }
            if (itemSizeBytes > 0L) {
                currentStagedBytes += itemSizeBytes
                usableSpaceBytes = (usableSpaceBytes - itemSizeBytes).coerceAtLeast(0L)
            }
            true
        }

        /** Releases bytes previously reserved by [tryReserve] when staging did not complete. */
        fun releaseReservation(itemSizeBytes: Long) = synchronized(lock) {
            if (usesDataPath || itemSizeBytes <= 0L) return@synchronized
            currentStagedBytes = (currentStagedBytes - itemSizeBytes).coerceAtLeast(0L)
            usableSpaceBytes += itemSizeBytes
        }

        fun refreshAndCheckRoom(itemSizeBytes: Long): Boolean = synchronized(lock) {
            if (usesDataPath) return@synchronized true
            currentStagedBytes = stagedBytes(context)
            usableSpaceBytes = usableStagingSpaceBytes(context)
            hasStagingBudget(itemSizeBytes, currentStagedBytes, usableSpaceBytes)
        }
    }

    internal fun newPassBudget(context: Context): PassBudget {
        val usesDataPath =
            chooseUploadSource(Build.VERSION.SDK_INT, hasMediaLocationPermission(context)) == UploadSource.DATA_PATH
        return if (usesDataPath) {
            PassBudget(context, usesDataPath = true, currentStagedBytes = 0L, usableSpaceBytes = 0L)
        } else {
            PassBudget(
                context,
                usesDataPath = false,
                currentStagedBytes = stagedBytes(context),
                usableSpaceBytes = usableStagingSpaceBytes(context),
            )
        }
    }

    /** A copy was refused because it would break the [MIN_FREE_SPACE_BYTES] floor. */
    internal class InsufficientSpaceException(message: String) : IOException(message)

    /** Pure decision: whether a copy of [itemSizeBytes] leaves [MIN_FREE_SPACE_BYTES] free. */
    internal fun fitsAboveFreeSpaceFloor(itemSizeBytes: Long, usableSpaceBytes: Long): Boolean =
        usableSpaceBytes - itemSizeBytes.coerceAtLeast(0L) >= MIN_FREE_SPACE_BYTES

    private val spaceLock = Any()

    /** Bytes the running copies have claimed and not yet written. Guarded by [spaceLock]. */
    private var unwrittenBytes = 0L

    /**
     * The free space one copy (a [stage] call or a card file) has claimed.
     * Concurrent copies would otherwise each pass the floor check and break
     * it together. The claim starts at the declared size, which a provider
     * may report as 0 or too small, so [reserve] checks the floor again
     * before every chunk; [written] hands bytes back once they are on disk,
     * where the usable space already accounts for them.
     */
    internal class SpaceClaim(private var remaining: Long, private val usableSpaceBytes: () -> Long) {
        /** Throws [InsufficientSpaceException] if writing [bytes] would break the floor. */
        fun reserve(bytes: Long) = synchronized(spaceLock) {
            val extra = (bytes - remaining).coerceAtLeast(0L)
            val usable = usableSpaceBytes() - unwrittenBytes
            if (!fitsAboveFreeSpaceFloor(extra, usable)) {
                throw InsufficientSpaceException("not enough free space to keep copying ($usable unclaimed)")
            }
            remaining += extra
            unwrittenBytes += extra
        }

        fun written(bytes: Long) = synchronized(spaceLock) {
            val counted = bytes.coerceAtMost(remaining)
            remaining -= counted
            unwrittenBytes -= counted
        }

        fun release() = written(Long.MAX_VALUE)
    }

    /**
     * Claims [itemSizeBytes] for a copy, or throws [InsufficientSpaceException].
     * The caller must [SpaceClaim.release] it when the copy ends.
     */
    internal fun claimSpace(itemSizeBytes: Long, usableSpaceBytes: () -> Long): SpaceClaim =
        synchronized(spaceLock) {
            val size = itemSizeBytes.coerceAtLeast(0L)
            val usable = usableSpaceBytes() - unwrittenBytes
            if (!fitsAboveFreeSpaceFloor(size, usable)) {
                throw InsufficientSpaceException("not enough free space to stage $size bytes ($usable usable)")
            }
            unwrittenBytes += size
            SpaceClaim(size, usableSpaceBytes)
        }

    /** Copies [input] to [output], keeping the floor for every chunk. Returns the bytes copied. */
    internal fun copyWithinFloor(input: InputStream, output: OutputStream, claim: SpaceClaim): Long {
        val buffer = ByteArray(COPY_BUFFER)
        var copied = 0L
        while (true) {
            val read = input.read(buffer)
            if (read < 0) return copied
            claim.reserve(read.toLong())
            output.write(buffer, 0, read)
            claim.written(read.toLong())
            copied += read
        }
    }

    internal fun isOutOfSpaceError(error: Throwable): Boolean {
        var current: Throwable? = error
        while (current != null) {
            if (current is InsufficientSpaceException) return true
            if ((current as? android.system.ErrnoException)?.errno == android.system.OsConstants.ENOSPC) {
                return true
            }
            val msg = current.message
            if (msg != null && (msg.contains("ENOSPC", ignoreCase = true) || msg.contains("No space left", ignoreCase = true))) {
                return true
            }
            current = current.cause
        }
        return false
    }

    /**
     * A staged copy no upload row references (the engine deduplicated it
     * against an earlier upload, or enqueue failed) is removed after this
     * long. The grace covers the gap between staging and enqueue.
     */
    internal const val ORPHAN_GRACE_MS = 24L * 60L * 60L * 1000L

    fun stagingDir(context: Context): File = File(context.noBackupFilesDir, DIR_NAME)

    fun hasMediaLocationPermission(context: Context): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
            ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_MEDIA_LOCATION) ==
            PackageManager.PERMISSION_GRANTED

    /**
     * Enqueues [item] for upload, reading its original bytes where the
     * platform allows. Returns the queue ID (> 0) or 0 on failure.
     *
     * The reclaim baseline is only recorded for an original upload: a
     * location-redacted copy proves nothing about the original's bytes,
     * so the item must never be reclaimed (#303).
     */
    internal fun enqueue(
        context: Context,
        item: MediaItem,
        resolvePath: (Context, MediaItem) -> UploadPath? = ::pathForUpload,
        enqueueMedia: UploadEnqueuer = EngineHolder::enqueueMedia,
    ): Long {
        // Read the reclaim baseline before the bytes are copied: a change
        // in between leaves it describing the older bytes, so the reclaim
        // sees a mismatch and keeps the item (fail-safe, #229).
        val baseline = queryLocalFileState(context, item.contentUri)
        val upload = resolvePath(context, item) ?: return 0L
        val recorded = if (upload.isOriginal) {
            baseline
        } else {
            Log.w(
                TAG,
                "uploading a location-redacted copy of ${item.contentUri}; " +
                    "the original was never archived, so the item cannot be reclaimed",
            )
            LocalFileState.UNKNOWN
        }
        val id = enqueueMedia(
            upload.path,
            item.displayName,
            item.captureUnix,
            item.contentUri,
            recorded,
        )
        if (id <= 0L) discardIfStaged(context, upload.path)
        return id
    }

    /**
     * The path to enqueue for [item], or null if it cannot be read at all.
     * Falls back to the DATA path on API 30+ when staging fails (for
     * example, not enough free space for a large video): FUSE makes it
     * readable there, at the cost of redacted location -- so the fallback
     * is reported as a non-original copy (#303).
     */
    fun pathForUpload(
        context: Context,
        item: MediaItem,
        usableSpaceProvider: (Context) -> Long = ::usableStagingSpaceBytes,
    ): UploadPath? {
        val source = chooseUploadSource(Build.VERSION.SDK_INT, hasMediaLocationPermission(context))
        if (source == UploadSource.DATA_PATH) return legacyDataPath(item.filePath)

        val requireOriginal = source == UploadSource.STAGE_ORIGINAL
        var stageFailure: Throwable? = null
        val staged = try {
            stage(context, item, requireOriginal = requireOriginal, usableSpaceProvider = usableSpaceProvider)
        } catch (e: Exception) {
            stageFailure = e
            Log.w(TAG, "staging ${item.contentUri} failed", e)
            null
        }
        if (staged != null) {
            return UploadPath(staged.file.absolutePath, isOriginal = staged.isOriginal)
        }
        if (stageFailure != null && (
                isOutOfSpaceError(stageFailure) ||
                    (item.sizeBytes > 0L && usableSpaceProvider(context) < item.sizeBytes)
                )
        ) {
            Log.w(TAG, "skipping redacted DATA fallback for ${item.contentUri}: insufficient space")
            return null
        }

        val fallback = redactedDataPathFallback(Build.VERSION.SDK_INT, item.filePath)
        if (fallback != null) {
            Log.w(TAG, "falling back to the redacted DATA path for ${item.contentUri}")
            return fallback
        }
        return null
    }

    /** Staged file name: unique per MediaStore row, keeps the extension. */
    internal fun stagedFileName(item: MediaItem): String {
        val safeName = item.displayName.replace(Regex("[^A-Za-z0-9._-]"), "_").take(120)
        return "${item.id}_$safeName"
    }

    /**
     * Where the micro video of the motion photo [item] is staged: in the
     * staging dir, so [cleanup] removes it once the engine reports the
     * upload COMPLETED/OFFLOADED (or after the orphan grace period), and
     * named after [stagedFileName], so two photos with the same display
     * name in different folders never overwrite each other's video.
     */
    fun microVideoFile(context: Context, item: MediaItem): File =
        File(stagingDir(context), stagedFileName(item) + MICRO_VIDEO_SUFFIX)

    /**
     * The `.part` file the micro video is written to before it is
     * renamed onto [microVideoFile], so a crash mid-extraction leaves
     * only a `.part` that [cleanup] already reaps.
     */
    fun microVideoPartFile(context: Context, item: MediaItem): File =
        partFileOf(microVideoFile(context, item))

    /** The `.part` sibling of [target]: a copy is written there first, then renamed onto [target]. */
    private fun partFileOf(target: File): File = File(target.parentFile, target.name + PART_SUFFIX)

    /** Unique `.part` file per staging call so concurrent callers (observer + backfill) never collide. */
    private fun uniquePartFileOf(target: File): File =
        File(target.parentFile, "${target.name}.${UUID.randomUUID()}$PART_SUFFIX")

    internal enum class MicroVideoResult {
        QUEUED,
        NO_EXTRACTABLE_VIDEO,
        RETRY,
    }

    internal fun enqueueMicroVideo(
        context: Context,
        item: MediaItem,
        skipIfAlreadyQueued: Boolean = false,
        enqueueMedia: UploadEnqueuer = EngineHolder::enqueueMedia,
        enqueueLineageEvent: LineageEnqueuer = EngineHolder::enqueueLineageEvent,
        statusProvider: (String) -> String = EngineHolder::getMediaStatus,
    ): MicroVideoResult {
        if (item.isVideo) return MicroVideoResult.NO_EXTRACTABLE_VIDEO
        val uri = Uri.parse(item.contentUri)
        return enqueueMicroVideoCore(
            parentLocalID = item.contentUri,
            childLocalID = "${item.contentUri}/microvideo",
            videoFile = microVideoFile(context, item),
            partFile = microVideoPartFile(context, item),
            videoFilename = item.displayName.substringBeforeLast('.') + MICRO_VIDEO_SUFFIX,
            capturedAtUnix = item.captureUnix,
            skipIfAlreadyQueued = skipIfAlreadyQueued,
            statusProvider = statusProvider,
            detectMotionPhoto = { MotionPhotoExtractor.detectMotionPhoto(context, uri).isMotionPhoto },
            extractMicroVideo = { partFile -> MotionPhotoExtractor.extractMicroVideo(context, uri, partFile) },
            discardUnreferencedVideoFile = { videoFile -> discardIfStaged(context, videoFile.absolutePath) },
            enqueueVideo = { localPath, filename, capturedAtUnix, localId ->
                enqueueMedia(localPath, filename, capturedAtUnix, localId, LocalFileState.UNKNOWN)
            },
            enqueueLineageEvent = enqueueLineageEvent,
        )
    }

    /**
     * Overload for already-staged files (such as verified OTG copies) that
     * extract their micro video next to [stagedFile] under `OtgStaging`.
     */
    internal fun enqueueMicroVideo(
        stagedFile: File,
        parentLocalID: String,
        childLocalID: String,
        displayName: String,
        capturedAtUnix: Long,
        enqueueMedia: (
            localPath: String,
            filename: String,
            capturedAtUnix: Long,
            localId: String,
        ) -> Long,
        enqueueLineageEvent: LineageEnqueuer = EngineHolder::enqueueLineageEvent,
        statusProvider: (String) -> String = EngineHolder::getMediaStatus,
    ): MicroVideoResult {
        val videoFile = OtgStaging.microVideoFile(stagedFile)
        return enqueueMicroVideoCore(
            parentLocalID = parentLocalID,
            childLocalID = childLocalID,
            videoFile = videoFile,
            partFile = OtgStaging.partFileFor(videoFile),
            videoFilename = displayName.substringBeforeLast('.') + OtgStaging.MICRO_VIDEO_SUFFIX,
            capturedAtUnix = capturedAtUnix,
            skipIfAlreadyQueued = false,
            statusProvider = statusProvider,
            detectMotionPhoto = { MotionPhotoExtractor.detectMotionPhoto(stagedFile).isMotionPhoto },
            extractMicroVideo = { partFile -> MotionPhotoExtractor.extractMicroVideo(stagedFile, partFile) },
            discardUnreferencedVideoFile = { file -> file.delete() },
            enqueueVideo = enqueueMedia,
            enqueueLineageEvent = enqueueLineageEvent,
        )
    }

    private fun enqueueMicroVideoCore(
        parentLocalID: String,
        childLocalID: String,
        videoFile: File,
        partFile: File,
        videoFilename: String,
        capturedAtUnix: Long,
        skipIfAlreadyQueued: Boolean,
        statusProvider: (String) -> String,
        detectMotionPhoto: () -> Boolean,
        extractMicroVideo: (File) -> Boolean,
        discardUnreferencedVideoFile: (File) -> Unit,
        enqueueVideo: (
            localPath: String,
            filename: String,
            capturedAtUnix: Long,
            localId: String,
        ) -> Long,
        enqueueLineageEvent: LineageEnqueuer,
    ): MicroVideoResult {
        if (!skipIfAlreadyQueued) {
            // A previous acceptance can have queued the video before its lineage failed.
            // Retry the edge even if the provider can no longer serve the video bytes.
            when (statusProvider(childLocalID)) {
                "PENDING", "IN_PROGRESS", "COMPLETED", "OFFLOADED" ->
                    return enqueueMicroVideoLineage(parentLocalID, childLocalID, enqueueLineageEvent)
            }
        }
        if (!detectMotionPhoto()) {
            return MicroVideoResult.NO_EXTRACTABLE_VIDEO
        }

        // The scan can see an item again after its confirmation row has been cleared.
        if (skipIfAlreadyQueued && statusProvider(childLocalID) != "NOT_ENQUEUED") {
            return MicroVideoResult.QUEUED
        }

        val alreadyStaged = videoFile.exists()
        if (!extractMicroVideo(partFile)) {
            partFile.delete()
            Log.w(TAG, "extracting micro video failed for $parentLocalID")
            return MicroVideoResult.NO_EXTRACTABLE_VIDEO
        }
        if (!partFile.renameTo(videoFile)) {
            partFile.delete()
            Log.w(TAG, "staging micro video failed for $parentLocalID")
            return MicroVideoResult.RETRY
        }

        val queueId = try {
            enqueueVideo(videoFile.absolutePath, videoFilename, capturedAtUnix, childLocalID)
        } catch (ce: CancellationException) {
            if (!alreadyStaged) discardUnreferencedVideoFile(videoFile)
            throw ce
        } catch (e: Exception) {
            Log.w(TAG, "micro video enqueue failed for $parentLocalID", e)
            0L
        }
        if (queueId <= 0L) {
            // A retry after a lineage failure may already have a row for this path.
            if (!alreadyStaged) discardUnreferencedVideoFile(videoFile)
            return MicroVideoResult.RETRY
        }
        return enqueueMicroVideoLineage(parentLocalID, childLocalID, enqueueLineageEvent)
    }

    private fun enqueueMicroVideoLineage(
        parentLocalID: String,
        childLocalID: String,
        enqueueLineageEvent: LineageEnqueuer,
    ): MicroVideoResult {
        val eventId = try {
            enqueueLineageEvent(
                parentLocalID, childLocalID, "MOTION_PHOTO_CONTAINS", "android_motion_photo_xmp", 1.00,
            )
        } catch (ce: CancellationException) {
            throw ce
        } catch (e: Exception) {
            Log.w(TAG, "motion photo lineage failed: $parentLocalID -> $childLocalID", e)
            ""
        }
        if (eventId.isEmpty()) {
            Log.w(TAG, "motion photo lineage not recorded: $parentLocalID -> $childLocalID")
            return MicroVideoResult.RETRY
        }
        return MicroVideoResult.QUEUED
    }

    internal sealed class BackfillStageOutcome {
        data class Ready(val path: String, val isStagedCopy: Boolean, val baseline: LocalFileState) : BackfillStageOutcome()
        data object OutOfSpace : BackfillStageOutcome()
        data object MissingMediaLocation : BackfillStageOutcome()
        data object Failed : BackfillStageOutcome()
    }

    // sdkInt is injectable for tests, so lint cannot follow this check.
    @SuppressLint("NewApi")
    private fun originalUri(uri: Uri, sdkInt: Int): Uri =
        if (sdkInt >= Build.VERSION_CODES.Q) MediaStore.setRequireOriginal(uri) else uri

    /**
     * Stages [item] for camera-roll backfill without ever falling back to a
     * location-redacted copy. On API 29+ requires `ACCESS_MEDIA_LOCATION` and
     * `MediaStore.setRequireOriginal`; on API < 29 uses the unredacted DATA path.
     */
    internal fun stageOriginalForBackfill(
        context: Context,
        item: MediaItem,
        sdkInt: Int = Build.VERSION.SDK_INT,
        hasMediaLocation: Boolean = hasMediaLocationPermission(context),
        usableSpaceProvider: (Context) -> Long = ::usableStagingSpaceBytes,
        openOriginal: (Uri) -> InputStream? = { uri ->
            context.contentResolver.openInputStream(originalUri(uri, sdkInt))
        },
    ): BackfillStageOutcome {
        val baseline = queryLocalFileState(context, item.contentUri)
        val source = chooseUploadSource(sdkInt, hasMediaLocation)
        if (source == UploadSource.DATA_PATH) {
            val legacy = legacyDataPath(item.filePath) ?: return BackfillStageOutcome.Failed
            return BackfillStageOutcome.Ready(legacy.path, isStagedCopy = false, baseline = baseline)
        }
        if (source == UploadSource.STAGE_REDACTED) {
            return BackfillStageOutcome.MissingMediaLocation
        }

        val staged = try {
            stage(
                context = context,
                item = item,
                requireOriginal = true,
                allowRedactedFallback = false,
                usableSpaceProvider = usableSpaceProvider,
                openOriginal = openOriginal,
            )
        } catch (e: Exception) {
            Log.w(TAG, "backfill staging ${item.contentUri} failed", e)
            if (isOutOfSpaceError(e) || (item.sizeBytes > 0L && usableSpaceProvider(context) < item.sizeBytes)) {
                return BackfillStageOutcome.OutOfSpace
            }
            if (!hasMediaLocationPermission(context)) {
                return BackfillStageOutcome.MissingMediaLocation
            }
            return BackfillStageOutcome.Failed
        }
        if (staged == null || !staged.isOriginal) {
            staged?.file?.delete()
            return BackfillStageOutcome.Failed
        }
        return BackfillStageOutcome.Ready(staged.file.absolutePath, isStagedCopy = true, baseline = baseline)
    }

    /**
     * Copies [item]'s bytes into the staging dir. Returns the staged file
     * and whether it holds the item's original bytes: only a successful
     * `setRequireOriginal` open does (#303).
     *
     * [openOriginal] opens the unredacted original and is a seam for the
     * tests; it throws when the platform refuses the original.
     *
     * Throws [InsufficientSpaceException] when the copy would leave less
     * than [MIN_FREE_SPACE_BYTES] free: before reading anything for the
     * declared size, or mid-copy when the item is larger than declared.
     */
    internal fun stage(
        context: Context,
        item: MediaItem,
        requireOriginal: Boolean,
        allowRedactedFallback: Boolean = true,
        usableSpaceProvider: (Context) -> Long = ::usableStagingSpaceBytes,
        openOriginal: (Uri) -> InputStream? = { uri ->
            val readUri = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                MediaStore.setRequireOriginal(uri)
            } else {
                uri
            }
            context.contentResolver.openInputStream(readUri)
        },
    ): StagedFile? {
        val dir = stagingDir(context)
        if (!dir.exists() && !dir.mkdirs()) throw IOException("cannot create $dir")
        val claim = claimSpace(item.sizeBytes) { usableSpaceProvider(context) }
        try {
            return copyToStage(context, item, dir, claim, requireOriginal, allowRedactedFallback, openOriginal)
        } finally {
            claim.release()
        }
    }

    private fun copyToStage(
        context: Context,
        item: MediaItem,
        dir: File,
        claim: SpaceClaim,
        requireOriginal: Boolean,
        allowRedactedFallback: Boolean,
        openOriginal: (Uri) -> InputStream?,
    ): StagedFile? {
        val target = File(dir, stagedFileName(item))
        val part = uniquePartFileOf(target)

        val uri = Uri.parse(item.contentUri)
        var originalRead = false
        val input = try {
            if (requireOriginal) {
                val stream = openOriginal(uri)
                // A provider that answers with no stream read no bytes:
                // the original was not read, so it cannot be reported as
                // the original.
                if (stream == null) return null
                originalRead = true
                stream
            } else {
                context.contentResolver.openInputStream(uri)
            }
        } catch (e: RuntimeException) {
            // MediaProvider refuses requireOriginal with a SecurityException
            // or UnsupportedOperationException when ACCESS_MEDIA_LOCATION was
            // revoked between the check and the open: take the redacted
            // bytes rather than nothing (unless allowRedactedFallback is false).
            if (!requireOriginal || !allowRedactedFallback || (e !is SecurityException && e !is UnsupportedOperationException)) throw e
            Log.w(TAG, "original bytes denied for ${item.contentUri}; staging redacted copy", e)
            originalRead = false
            context.contentResolver.openInputStream(uri)
        } ?: return null

        try {
            input.use { src ->
                FileOutputStream(part).use { out ->
                    copyWithinFloor(src, out, claim)
                    out.fd.sync()
                }
            }
            // Atomic replace: an upload still reading an earlier copy of
            // the same item keeps its open inode.
            if (!part.renameTo(target)) throw IOException("rename $part -> $target failed")
        } catch (e: Exception) {
            part.delete()
            throw e
        }
        return StagedFile(target, isOriginal = stagedUploadIsOriginal(requireOriginal, originalRead))
    }

    /** Deletes [path] if it is a staged copy (never a camera-roll file). */
    fun discardIfStaged(context: Context, path: String) {
        val file = File(path)
        if (file.parentFile?.absolutePath == stagingDir(context).absolutePath) {
            file.delete()
        }
    }

    /**
     * Pure decision for [cleanup]: [status] is the engine's status for the
     * staged path (null when no upload row references it).
     *
     * [engineAnswered] is false when the status map came back empty:
     * the engine is not initialised, the query threw, or the queue holds
     * no media rows. An unknown status then means "not asked", not "no
     * upload row": the copy may be the only one the phone holds of a
     * pending upload, so it is kept (same guard as
     * [OtgStaging.shouldDelete]).
     */
    internal fun shouldDeleteStaged(
        fileName: String,
        status: String?,
        lastModifiedMs: Long,
        nowMs: Long,
        engineAnswered: Boolean = true,
    ): Boolean {
        val age = nowMs - lastModifiedMs
        return when {
            fileName.endsWith(PART_SUFFIX) -> age > PART_GRACE_MS
            status == "COMPLETED" || status == "OFFLOADED" -> true
            status == null || status == "NOT_ENQUEUED" -> engineAnswered && age > ORPHAN_GRACE_MS
            // PENDING / IN_PROGRESS / FAILED: the bytes are still needed
            // for the upload or its retry.
            else -> false
        }
    }

    /**
     * Deletes staged copies whose upload has COMPLETED, plus abandoned
     * ones. Called after each sync batch. Also sweeps the OTG card
     * staging area (see [OtgStaging]) with the same status map. Returns
     * how many were removed.
     *
     * An empty [statuses] map means the status of every staged copy is
     * unknown (the engine is not initialised, the query threw, or the
     * queue holds no media rows). Nothing is reaped then: a copy whose
     * row is still PENDING may be the only copy of that upload.
     */
    fun cleanup(
        context: Context,
        statuses: Map<String, String> = EngineHolder.getAllMediaStatuses(),
        nowMs: Long = System.currentTimeMillis(),
    ): Int {
        val engineAnswered = statuses.isNotEmpty()
        var removed = 0
        for (file in stagingDir(context).listFiles().orEmpty()) {
            if (!file.isFile) continue
            val status = statuses[file.absolutePath]
            if (shouldDeleteStaged(file.name, status, file.lastModified(), nowMs, engineAnswered) && file.delete()) {
                removed++
            }
        }
        return removed + OtgStaging.cleanup(context, statuses, nowMs)
    }

    private const val COPY_BUFFER = 64 * 1024
}
