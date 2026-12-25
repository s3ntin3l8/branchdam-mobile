package com.branchdam.mobile.service

import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import android.util.Log
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import com.branchdam.mobile.BranchDamKeys
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.PendingImport
import com.branchdam.mobile.observer.BackupFolderPrefs
import com.branchdam.mobile.observer.MediaIntakeScanner
import com.branchdam.mobile.observer.MediaItem
import com.branchdam.mobile.observer.MediaScanner
import com.branchdam.mobile.observer.UploadEnqueuer
import com.branchdam.mobile.observer.UploadSource
import com.branchdam.mobile.observer.UploadStaging
import com.branchdam.mobile.observer.chooseUploadSource
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext
import java.util.concurrent.TimeUnit
import kotlin.coroutines.coroutineContext

enum class BackfillState {
    IDLE,
    RUNNING,
    WAITING,
    COMPLETED,
    CANCELLED,
}

enum class BackfillWaitReason {
    NONE,
    STAGING_CAP,
    LOW_SPACE,
    MISSING_MEDIA_LOCATION,
    ENGINE_NOT_READY,
    MEDIA_READ_FAILED,
}

object CameraRollBackfillScheduler {
    const val UNIQUE_WORK_NAME = "branchdam_camera_roll_backfill"

    private fun buildConstraints(networkType: NetworkType = NetworkType.NOT_REQUIRED): Constraints =
        Constraints.Builder()
            .setRequiresBatteryNotLow(true)
            .setRequiresStorageNotLow(true)
            .setRequiredNetworkType(networkType)
            .build()

    /**
     * Starts a fresh backfill run from [fromDateUnixSeconds] (0 = all time).
     * Returns false without starting if `ACCESS_MEDIA_LOCATION` is missing on API 29+.
     */
    fun start(context: Context, fromDateUnixSeconds: Long = 0L): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && !UploadStaging.hasMediaLocationPermission(context)) {
            return false
        }
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit()
            .putString(BranchDamKeys.BACKFILL_STATE, BackfillState.RUNNING.name)
            .putString(BranchDamKeys.BACKFILL_WAIT_REASON, "")
            .putLong(BranchDamKeys.BACKFILL_FROM_DATE_UNIX, fromDateUnixSeconds.coerceAtLeast(0L))
            .putLong(BranchDamKeys.BACKFILL_IMAGE_LAST_ID, 0L)
            .putLong(BranchDamKeys.BACKFILL_IMAGE_MAX_ID, -1L)
            .putLong(BranchDamKeys.BACKFILL_VIDEO_LAST_ID, 0L)
            .putLong(BranchDamKeys.BACKFILL_VIDEO_MAX_ID, -1L)
            .putInt(BranchDamKeys.BACKFILL_PROCESSED_COUNT, 0)
            .putInt(BranchDamKeys.BACKFILL_TOTAL_COUNT, 0)
            .putInt(BranchDamKeys.BACKFILL_FAILED_COUNT, 0)
            .putInt(BranchDamKeys.BACKFILL_WAIT_ATTEMPTS, 0)
            .commit()

        val request = OneTimeWorkRequestBuilder<CameraRollBackfillWorker>()
            .setConstraints(buildConstraints())
            .addTag(UNIQUE_WORK_NAME)
            .build()

        WorkManager.getInstance(context).enqueueUniqueWork(
            UNIQUE_WORK_NAME,
            ExistingWorkPolicy.REPLACE,
            request,
        )
        return true
    }

    /**
     * [waitingForUpload] adds the sync worker's network constraint: staged
     * copies only drain once a sync can run, so there is no point waking before.
     */
    internal fun enqueueContinuation(
        context: Context,
        delaySeconds: Long = 0L,
        waitingForUpload: Boolean = false,
    ) {
        enqueue(context, delaySeconds, waitingForUpload, ExistingWorkPolicy.APPEND_OR_REPLACE)
    }

    /**
     * Replaces a continuation that is waiting for upload, so a change of the
     * mobile-data setting applies to it at once.
     */
    fun applyNetworkSetting(context: Context) {
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        if (prefs.getString(BranchDamKeys.BACKFILL_STATE, null) != BackfillState.WAITING.name) return
        val reason = prefs.getString(BranchDamKeys.BACKFILL_WAIT_REASON, null)
        if (reason != BackfillWaitReason.STAGING_CAP.name && reason != BackfillWaitReason.LOW_SPACE.name) return
        enqueue(context, 0L, waitingForUpload = true, ExistingWorkPolicy.REPLACE)
    }

    private fun enqueue(
        context: Context,
        delaySeconds: Long,
        waitingForUpload: Boolean,
        policy: ExistingWorkPolicy,
    ) {
        val constraints = if (waitingForUpload) {
            val syncOnMobile = SyncScheduler.getSyncOnMobileData(context)
            buildConstraints(SyncScheduler.resolveImmediateNetworkType(syncOnMobile))
        } else {
            buildConstraints()
        }
        val request = OneTimeWorkRequestBuilder<CameraRollBackfillWorker>()
            .setConstraints(constraints)
            .addTag(UNIQUE_WORK_NAME)
            .apply {
                if (delaySeconds > 0L) {
                    setInitialDelay(delaySeconds, TimeUnit.SECONDS)
                }
            }
            .build()

        WorkManager.getInstance(context).enqueueUniqueWork(UNIQUE_WORK_NAME, policy, request)
    }

    /**
     * Resumes a paused/waiting backfill run without resetting its snapshot or cursor state.
     * Returns false without enqueuing if `ACCESS_MEDIA_LOCATION` is missing on API 29+ or if
     * WorkManager fails to enqueue the continuation.
     */
    fun resume(context: Context): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && !UploadStaging.hasMediaLocationPermission(context)) {
            return false
        }
        val enqueued = runCatching { enqueueContinuation(context, 0L) }.isSuccess
        if (!enqueued) {
            return false
        }
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit()
            .putString(BranchDamKeys.BACKFILL_STATE, BackfillState.RUNNING.name)
            .putString(BranchDamKeys.BACKFILL_WAIT_REASON, "")
            .commit()
        return true
    }

    fun cancel(context: Context) {
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit()
            .putString(BranchDamKeys.BACKFILL_STATE, BackfillState.CANCELLED.name)
            .putString(BranchDamKeys.BACKFILL_WAIT_REASON, "")
            .commit()
        WorkManager.getInstance(context).cancelUniqueWork(UNIQUE_WORK_NAME)
    }
}

class CameraRollBackfillWorker(
    appContext: Context,
    workerParams: WorkerParameters,
) : CoroutineWorker(appContext, workerParams) {

    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        val prefs = applicationContext.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        val currentState = readState(prefs)
        if (currentState != BackfillState.RUNNING && currentState != BackfillState.WAITING) {
            return@withContext Result.success()
        }

        val sdkInt = sdkIntProvider()
        val hasMediaLocation = hasMediaLocationProvider(applicationContext)
        if (sdkInt >= Build.VERSION_CODES.Q && !hasMediaLocation) {
            writeWaiting(prefs, BackfillWaitReason.MISSING_MEDIA_LOCATION)
            return@withContext Result.success()
        }

        if (!engineInitializedProvider()) {
            writeWaiting(prefs, BackfillWaitReason.ENGINE_NOT_READY)
            if (runAttemptCount < MAX_ENGINE_WAIT_ATTEMPTS) {
                return@withContext Result.retry()
            }
            return@withContext Result.success()
        }

        prefs.edit()
            .putString(BranchDamKeys.BACKFILL_STATE, BackfillState.RUNNING.name)
            .putString(BranchDamKeys.BACKFILL_WAIT_REASON, "")
            .apply()

        cleanupStagedFn(applicationContext)

        val deadlineMs = clockMsFn() + BACKGROUND_BUDGET_MS
        val selectedFolders = BackupFolderPrefs.read(prefs).keys
        val fromDateUnix = prefs.getLong(BranchDamKeys.BACKFILL_FROM_DATE_UNIX, 0L)

        var imageMaxId = prefs.getLong(BranchDamKeys.BACKFILL_IMAGE_MAX_ID, -1L)
        var videoMaxId = prefs.getLong(BranchDamKeys.BACKFILL_VIDEO_MAX_ID, -1L)
        if (imageMaxId < 0L || videoMaxId < 0L) {
            val queriedImageMaxId = maxImageIdProvider(applicationContext)
            val queriedVideoMaxId = maxVideoIdProvider(applicationContext)
            if (queriedImageMaxId == null || queriedVideoMaxId == null) {
                writeWaiting(prefs, BackfillWaitReason.MEDIA_READ_FAILED)
                return@withContext Result.retry()
            }
            val total = totalCountProvider(
                applicationContext,
                queriedImageMaxId,
                queriedVideoMaxId,
                fromDateUnix,
                selectedFolders,
            )
            if (total == null) {
                writeWaiting(prefs, BackfillWaitReason.MEDIA_READ_FAILED)
                return@withContext Result.retry()
            }
            imageMaxId = queriedImageMaxId
            videoMaxId = queriedVideoMaxId
            prefs.edit()
                .putLong(BranchDamKeys.BACKFILL_IMAGE_MAX_ID, imageMaxId)
                .putLong(BranchDamKeys.BACKFILL_VIDEO_MAX_ID, videoMaxId)
                .putInt(BranchDamKeys.BACKFILL_TOTAL_COUNT, total)
                .commit()
        }

        var imageLastId = prefs.getLong(BranchDamKeys.BACKFILL_IMAGE_LAST_ID, 0L)
        var videoLastId = prefs.getLong(BranchDamKeys.BACKFILL_VIDEO_LAST_ID, 0L)
        var processed = prefs.getInt(BranchDamKeys.BACKFILL_PROCESSED_COUNT, 0)
        var failed = prefs.getInt(BranchDamKeys.BACKFILL_FAILED_COUNT, 0)

        val pendingImportIds = pendingImportsProvider()?.mapTo(mutableSetOf()) { it.localId } ?: emptySet()
        val usesDataPath = chooseUploadSource(sdkInt, hasMediaLocation) == UploadSource.DATA_PATH
        val proposedLineagePairs = mutableSetOf<Pair<String, String>>()
        var carryOverCandidates = emptyList<MediaItem>()
        var stagedAny = false
        val processedAtStart = processed

        suspend fun processCollection(
            isVideo: Boolean,
            maxId: Long,
            initialLastId: Long,
            lastIdKey: String,
            fetchPage: (Context, Long, Long, Long, Int) -> List<MediaItem>?,
        ): CollectionOutcome {
            var lastId = initialLastId
            while (lastId < maxId) {
                if (!coroutineContext.isActive) {
                    throw CancellationException()
                }
                if (readState(prefs) == BackfillState.CANCELLED) {
                    return CollectionOutcome.CANCELLED
                }
                if (clockMsFn() >= deadlineMs) {
                    return CollectionOutcome.BUDGET_EXHAUSTED
                }

                val page = fetchPage(applicationContext, lastId, maxId, fromDateUnix, PAGE_SIZE)
                if (page == null) {
                    if (stagedAny) {
                        triggerSyncFn(applicationContext)
                    }
                    writeWaiting(prefs, BackfillWaitReason.MEDIA_READ_FAILED)
                    return CollectionOutcome.MEDIA_READ_FAILED
                }
                if (page.isEmpty()) {
                    lastId = maxId
                    prefs.edit().putLong(lastIdKey, lastId).apply()
                    break
                }

                val pageQueued = mutableListOf<MediaItem>()
                for (item in page) {
                    if (!coroutineContext.isActive) {
                        throw CancellationException()
                    }
                    if (readState(prefs) == BackfillState.CANCELLED) {
                        return CollectionOutcome.CANCELLED
                    }
                    if (clockMsFn() >= deadlineMs) {
                        if (pageQueued.isNotEmpty()) {
                            lineageDetectionFn(
                                applicationContext,
                                pageQueued,
                                selectedFolders,
                                proposedLineagePairs,
                                carryOverCandidates,
                            )
                            carryOverCandidates = pageQueued.takeLast(LINEAGE_CARRY_OVER_LIMIT)
                        }
                        return CollectionOutcome.BUDGET_EXHAUSTED
                    }

                    if (!BackupFolderPrefs.includes(selectedFolders, item)) {
                        lastId = item.id
                        prefs.edit().putLong(lastIdKey, lastId).apply()
                        continue
                    }

                    val status = statusProvider(item.contentUri)
                    if ((status != "NOT_ENQUEUED" && status != "FAILED") || isSuppressedProvider(item.contentUri)) {
                        lastId = item.id
                        processed++
                        prefs.edit()
                            .putLong(lastIdKey, lastId)
                            .putInt(BranchDamKeys.BACKFILL_PROCESSED_COUNT, processed)
                            .apply()
                        continue
                    }

                    val waitReason = checkBackpressure(
                        usesDataPath = usesDataPath,
                        itemSizeBytes = item.sizeBytes,
                        stagedItemCount = if (usesDataPath) 0 else stagedCountProvider(applicationContext),
                        stagedBytes = if (usesDataPath) 0L else stagedBytesProvider(applicationContext),
                        usableSpaceBytes = if (usesDataPath) Long.MAX_VALUE else usableSpaceProvider(applicationContext),
                        pendingUploadsCount = if (usesDataPath) pendingUploadsCountProvider() else 0L,
                    )
                    if (waitReason != null) {
                        if (pageQueued.isNotEmpty()) {
                            lineageDetectionFn(
                                applicationContext,
                                pageQueued,
                                selectedFolders,
                                proposedLineagePairs,
                                carryOverCandidates,
                            )
                        }
                        if (stagedAny) {
                            triggerSyncFn(applicationContext)
                        }
                        writeWaiting(prefs, waitReason)
                        return CollectionOutcome.WAITING
                    }

                    when (val staged = stageItemFn(applicationContext, item)) {
                        UploadStaging.BackfillStageOutcome.OutOfSpace -> {
                            if (pageQueued.isNotEmpty()) {
                                lineageDetectionFn(
                                    applicationContext,
                                    pageQueued,
                                    selectedFolders,
                                    proposedLineagePairs,
                                    carryOverCandidates,
                                )
                            }
                            if (stagedAny) {
                                triggerSyncFn(applicationContext)
                            }
                            writeWaiting(prefs, BackfillWaitReason.LOW_SPACE)
                            return CollectionOutcome.WAITING
                        }
                        UploadStaging.BackfillStageOutcome.MissingMediaLocation -> {
                            if (pageQueued.isNotEmpty()) {
                                lineageDetectionFn(
                                    applicationContext,
                                    pageQueued,
                                    selectedFolders,
                                    proposedLineagePairs,
                                    carryOverCandidates,
                                )
                            }
                            if (stagedAny) {
                                triggerSyncFn(applicationContext)
                            }
                            writeWaiting(prefs, BackfillWaitReason.MISSING_MEDIA_LOCATION)
                            return CollectionOutcome.MISSING_PERMISSION
                        }
                        UploadStaging.BackfillStageOutcome.Failed -> {
                            lastId = item.id
                            failed++
                            processed++
                            prefs.edit()
                                .putLong(lastIdKey, lastId)
                                .putInt(BranchDamKeys.BACKFILL_FAILED_COUNT, failed)
                                .putInt(BranchDamKeys.BACKFILL_PROCESSED_COUNT, processed)
                                .apply()
                        }
                        is UploadStaging.BackfillStageOutcome.Ready -> {
                            val queueId = enqueueMediaFn(
                                staged.path,
                                item.displayName,
                                item.captureUnix,
                                item.contentUri,
                                staged.baseline,
                            )
                            if (queueId <= 0L) {
                                if (staged.isStagedCopy) {
                                    UploadStaging.discardIfStaged(applicationContext, staged.path)
                                }
                                lastId = item.id
                                failed++
                                processed++
                                prefs.edit()
                                    .putLong(lastIdKey, lastId)
                                    .putInt(BranchDamKeys.BACKFILL_FAILED_COUNT, failed)
                                    .putInt(BranchDamKeys.BACKFILL_PROCESSED_COUNT, processed)
                                    .apply()
                                continue
                            }

                            stagedAny = true
                            // A content-deduplicated enqueue leaves no row for this path. A
                            // failed read (null) keeps the copy: it may be the only one queued.
                            if (staged.isStagedCopy && stagedStatusProvider(staged.path) == "NOT_ENQUEUED") {
                                UploadStaging.discardIfStaged(applicationContext, staged.path)
                            }

                            val microResult = enqueueMicroVideoFn(applicationContext, item)
                            if (item.contentUri in pendingImportIds &&
                                microResult != UploadStaging.MicroVideoResult.RETRY
                            ) {
                                deletePendingImportFn(item.contentUri)
                            }

                            pageQueued += item
                            lastId = item.id
                            processed++
                            prefs.edit()
                                .putLong(lastIdKey, lastId)
                                .putInt(BranchDamKeys.BACKFILL_PROCESSED_COUNT, processed)
                                .apply()
                        }
                    }
                }

                if (pageQueued.isNotEmpty()) {
                    lineageDetectionFn(
                        applicationContext,
                        pageQueued,
                        selectedFolders,
                        proposedLineagePairs,
                        carryOverCandidates,
                    )
                    carryOverCandidates = pageQueued.takeLast(LINEAGE_CARRY_OVER_LIMIT)
                    triggerSyncFn(applicationContext)
                }
            }
            if (!isVideo) imageLastId = lastId else videoLastId = lastId
            return CollectionOutcome.DONE
        }

        try {
            val imgOutcome = processCollection(
                isVideo = false,
                maxId = imageMaxId,
                initialLastId = imageLastId,
                lastIdKey = BranchDamKeys.BACKFILL_IMAGE_LAST_ID,
                fetchPage = imagePageProvider,
            )
            when (imgOutcome) {
                CollectionOutcome.CANCELLED -> return@withContext Result.success()
                CollectionOutcome.MISSING_PERMISSION -> return@withContext Result.success()
                CollectionOutcome.MEDIA_READ_FAILED -> return@withContext Result.retry()
                CollectionOutcome.WAITING -> {
                    continueAfterWait(prefs, madeProgress = processed > processedAtStart)
                    return@withContext Result.success()
                }
                CollectionOutcome.BUDGET_EXHAUSTED -> {
                    if (stagedAny) triggerSyncFn(applicationContext)
                    enqueueContinuationFn(applicationContext, 0L, false)
                    return@withContext Result.success()
                }
                CollectionOutcome.DONE -> Unit
            }

            val vidOutcome = processCollection(
                isVideo = true,
                maxId = videoMaxId,
                initialLastId = videoLastId,
                lastIdKey = BranchDamKeys.BACKFILL_VIDEO_LAST_ID,
                fetchPage = videoPageProvider,
            )
            when (vidOutcome) {
                CollectionOutcome.CANCELLED -> return@withContext Result.success()
                CollectionOutcome.MISSING_PERMISSION -> return@withContext Result.success()
                CollectionOutcome.MEDIA_READ_FAILED -> return@withContext Result.retry()
                CollectionOutcome.WAITING -> {
                    continueAfterWait(prefs, madeProgress = processed > processedAtStart)
                    return@withContext Result.success()
                }
                CollectionOutcome.BUDGET_EXHAUSTED -> {
                    if (stagedAny) triggerSyncFn(applicationContext)
                    enqueueContinuationFn(applicationContext, 0L, false)
                    return@withContext Result.success()
                }
                CollectionOutcome.DONE -> Unit
            }

            if (stagedAny) {
                triggerSyncFn(applicationContext)
            }
            prefs.edit()
                .putString(BranchDamKeys.BACKFILL_STATE, BackfillState.COMPLETED.name)
                .putString(BranchDamKeys.BACKFILL_WAIT_REASON, "")
                .commit()
            Log.i(TAG, "camera roll backfill complete: processed=$processed, failed=$failed")
            Result.success()
        } catch (ce: CancellationException) {
            throw ce
        } catch (e: Exception) {
            Log.w(TAG, "camera roll backfill failed unexpectedly", e)
            Result.retry()
        }
    }

    private enum class CollectionOutcome {
        DONE,
        WAITING,
        MISSING_PERMISSION,
        MEDIA_READ_FAILED,
        BUDGET_EXHAUSTED,
        CANCELLED,
    }

    private fun readState(prefs: SharedPreferences): BackfillState {
        val raw = prefs.getString(BranchDamKeys.BACKFILL_STATE, null) ?: return BackfillState.IDLE
        return runCatching { BackfillState.valueOf(raw) }.getOrDefault(BackfillState.IDLE)
    }

    /**
     * Schedules the next attempt while copies wait for upload, doubling the
     * delay for every run in a row that processed nothing.
     */
    private fun continueAfterWait(prefs: SharedPreferences, madeProgress: Boolean) {
        val attempts = if (madeProgress) 0 else prefs.getInt(BranchDamKeys.BACKFILL_WAIT_ATTEMPTS, 0)
        val delaySeconds = waitDelaySeconds(attempts)
        prefs.edit().putInt(BranchDamKeys.BACKFILL_WAIT_ATTEMPTS, attempts + 1).apply()
        enqueueContinuationFn(applicationContext, delaySeconds, true)
    }

    private fun writeWaiting(prefs: SharedPreferences, reason: BackfillWaitReason) {
        prefs.edit()
            .putString(BranchDamKeys.BACKFILL_STATE, BackfillState.WAITING.name)
            .putString(BranchDamKeys.BACKFILL_WAIT_REASON, reason.name)
            .commit()
    }

    companion object {
        private const val TAG = "CameraRollBackfillWorker"

        const val MAX_STAGED_ITEMS = 20
        const val MAX_STAGING_BYTES = UploadStaging.MAX_STAGING_BYTES
        const val MIN_FREE_SPACE_BYTES = UploadStaging.MIN_FREE_SPACE_BYTES
        const val MAX_PENDING_UPLOADS_API28 = 50L
        const val BACKGROUND_BUDGET_MS = 8L * 60L * 1000L
        const val WAIT_DELAY_SECONDS = 30L
        const val MAX_WAIT_DELAY_SECONDS = 30L * 60L
        const val MAX_ENGINE_WAIT_ATTEMPTS = 5
        const val PAGE_SIZE = MediaScanner.DEFAULT_BACKFILL_PAGE_SIZE
        private const val LINEAGE_CARRY_OVER_LIMIT = 100

        internal fun waitDelaySeconds(attempts: Int): Long =
            (WAIT_DELAY_SECONDS shl attempts.coerceIn(0, 16)).coerceAtMost(MAX_WAIT_DELAY_SECONDS)

        internal fun checkBackpressure(
            usesDataPath: Boolean,
            itemSizeBytes: Long,
            stagedItemCount: Int,
            stagedBytes: Long,
            usableSpaceBytes: Long,
            pendingUploadsCount: Long,
        ): BackfillWaitReason? {
            if (usesDataPath) {
                return if (pendingUploadsCount >= MAX_PENDING_UPLOADS_API28) {
                    BackfillWaitReason.STAGING_CAP
                } else {
                    null
                }
            }
            if (usableSpaceBytes - itemSizeBytes < MIN_FREE_SPACE_BYTES) {
                return BackfillWaitReason.LOW_SPACE
            }
            if (stagedItemCount == 0) {
                return null
            }
            if (stagedItemCount >= MAX_STAGED_ITEMS) {
                return BackfillWaitReason.STAGING_CAP
            }
            if (stagedBytes >= MAX_STAGING_BYTES || stagedBytes + itemSizeBytes > MAX_STAGING_BYTES) {
                return BackfillWaitReason.STAGING_CAP
            }
            return null
        }

        internal var sdkIntProvider: () -> Int = { Build.VERSION.SDK_INT }
        internal var hasMediaLocationProvider: (Context) -> Boolean = UploadStaging::hasMediaLocationPermission
        internal var engineInitializedProvider: () -> Boolean = { EngineHolder.awaitInitialized(5_000L) }
        internal var maxImageIdProvider: (Context) -> Long? = MediaScanner::queryMaxImageId
        internal var maxVideoIdProvider: (Context) -> Long? = MediaScanner::queryMaxVideoId
        internal var totalCountProvider: (Context, Long, Long, Long, Set<String>) -> Int? =
            { ctx, imgMax, vidMax, fromDate, folders ->
                MediaScanner.countBackfillItems(ctx, imgMax, vidMax, fromDate, folders)
            }
        internal var imagePageProvider: (Context, Long, Long, Long, Int) -> List<MediaItem>? =
            MediaScanner::queryImagesPage
        internal var videoPageProvider: (Context, Long, Long, Long, Int) -> List<MediaItem>? =
            MediaScanner::queryVideosPage
        internal var statusProvider: (String) -> String = EngineHolder::getMediaStatus
        internal var allStatusesProvider: () -> Map<String, String> = EngineHolder::getAllMediaStatuses
        internal var stagedStatusProvider: (String) -> String? = EngineHolder::getMediaStatusOrNull
        internal var pendingUploadsCountProvider: () -> Long = EngineHolder::countPendingUploads
        internal var pendingImportsProvider: () -> List<PendingImport>? = { EngineHolder.listPendingImports() }
        internal var deletePendingImportFn: (String) -> Boolean = EngineHolder::deletePendingImport
        internal var isSuppressedProvider: (String) -> Boolean = ImportConfirmationNotifier::isItemSuppressed
        internal var stageItemFn: (Context, MediaItem) -> UploadStaging.BackfillStageOutcome =
            { ctx, item -> UploadStaging.stageOriginalForBackfill(ctx, item) }
        internal var enqueueMediaFn: UploadEnqueuer = EngineHolder::enqueueMedia
        internal var enqueueMicroVideoFn: (Context, MediaItem) -> UploadStaging.MicroVideoResult =
            { ctx, item -> UploadStaging.enqueueMicroVideo(ctx, item, skipIfAlreadyQueued = true) }
        internal var lineageDetectionFn: (
            Context,
            List<MediaItem>,
            Set<String>,
            MutableSet<Pair<String, String>>,
            List<MediaItem>,
        ) -> Unit = { ctx, items, folders, proposed, extra ->
            MediaIntakeScanner.runLineageDetection(ctx, items, folders, proposed, extra)
        }
        internal var triggerSyncFn: (Context) -> Unit = SyncScheduler::triggerImmediateSync
        internal var usableSpaceProvider: (Context) -> Long = UploadStaging::usableStagingSpaceBytes
        internal var stagedCountProvider: (Context) -> Int = UploadStaging::stagedCopyCount
        internal var stagedBytesProvider: (Context) -> Long = UploadStaging::stagedCopyBytes
        internal var cleanupStagedFn: (Context) -> Int = { UploadStaging.cleanup(it, allStatusesProvider()) }
        internal var clockMsFn: () -> Long = { System.currentTimeMillis() }
        internal var enqueueContinuationFn: (Context, Long, Boolean) -> Unit =
            CameraRollBackfillScheduler::enqueueContinuation
    }
}
