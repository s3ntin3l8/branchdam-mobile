package com.branchdam.mobile.observer

import android.Manifest
import android.content.Context
import android.content.SharedPreferences
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.content.ContextCompat
import com.branchdam.mobile.BranchDamKeys
import com.branchdam.mobile.CollectionAccess
import com.branchdam.mobile.collectionAccess
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.lineage.EditCorrelator
import com.branchdam.mobile.lineage.PairDetector
import com.branchdam.mobile.service.ImportConfirmationNotifier
import com.branchdam.mobile.service.PendingImportAnnouncer
import com.branchdam.mobile.service.SyncScheduler
import kotlin.coroutines.coroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * Process-wide, serialized MediaStore catch-up scanner.
 *
 * All scan triggers (the debounced [MediaStoreObserver], app startup after
 * [EngineHolder.awaitInitialized], and periodic [com.branchdam.mobile.service.SyncWorker]
 * runs) share [scanMutex] so they never query or stage the same item
 * concurrently. Each pass reads one `DATE_ADDED` cursor per collection
 * (images, videos) from preferences, queries from `cursor - 24 h` ascending
 * (from 0 under "Select photos"), drops already-known items before
 * staging/notifying/lineage, and processes at most 200 unknown items. A
 * cursor only moves while its collection is fully readable, so items hidden
 * by partial access are still offered once access returns.
 */
internal object MediaIntakeScanner {

    internal const val OVERLAP_SECONDS = 86_400L
    internal const val DEFAULT_QUERY_LIMIT = 5_000

    private val scanMutex = Mutex()

    internal var clockSecondsFn: () -> Long = { System.currentTimeMillis() / 1000L }

    data class ScanPassResult(
        val enqueuedCount: Int,
        val stagedCount: Int,
        val cursor: Long,
        val hasMore: Boolean,
        val stoppedForBudget: Boolean,
    )

    private var lastAnnouncerContext: Context? = null
    private val importAnnouncer = PendingImportAnnouncer(
        post = { rows ->
            val ctx = lastAnnouncerContext ?: return@PendingImportAnnouncer
            ImportConfirmationNotifier.recordAnnounced(ctx, rows.map { it.localId })
            ImportConfirmationNotifier.showImportConfirmation(ctx, rows.size, rows.maxOf { it.createdAtUnix })
        },
    )

    /**
     * Reads the `DATE_ADDED` cursor stored under [key] from [prefs].
     *
     * Migration: when [key] is absent, seeds from the former single cursor
     * [BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR]; when that is absent too,
     * seeds from [BranchDamKeys.OBSERVER_LAST_SCANNED_TIMESTAMP] (clamped to
     * [nowSeconds], because the legacy value was a capture date that could lie
     * ahead of the clock), or `[nowSeconds] - 24 h` when neither key exists.
     */
    internal fun readCursor(
        prefs: SharedPreferences,
        key: String,
        nowSeconds: Long = clockSecondsFn(),
    ): Long {
        if (prefs.contains(key)) {
            return prefs.getLong(key, nowSeconds - OVERLAP_SECONDS).coerceIn(0L, nowSeconds)
        }
        if (prefs.contains(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR)) {
            return prefs.getLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, nowSeconds - OVERLAP_SECONDS)
                .coerceIn(0L, nowSeconds)
        }
        if (prefs.contains(BranchDamKeys.OBSERVER_LAST_SCANNED_TIMESTAMP)) {
            val legacy = prefs.getLong(BranchDamKeys.OBSERVER_LAST_SCANNED_TIMESTAMP, nowSeconds - OVERLAP_SECONDS)
            return legacy.coerceIn(0L, nowSeconds)
        }
        return (nowSeconds - OVERLAP_SECONDS).coerceAtLeast(0L)
    }

    private class CollectionCursor(val key: String, val cursor: Long, val access: CollectionAccess) {
        /**
         * "Select photos" shows only what the user picked, which may be far
         * older than the cursor, so there is no date floor then.
         */
        val queryFloor: Long =
            if (access == CollectionAccess.SELECTED) 0L else (cursor - OVERLAP_SECONDS).coerceAtLeast(0L)
    }

    /**
     * Reads the cursor and current access of one collection, and stores the
     * seeded value at once so a collection that cannot advance does not drift
     * with the clock. Call before querying: access widened in between then
     * only leaves the cursor where it was.
     */
    private fun collectionCursor(
        context: Context,
        prefs: SharedPreferences,
        key: String,
        readPermission: String,
    ): CollectionCursor {
        val cursor = readCursor(prefs, key)
        if (!prefs.contains(key)) prefs.edit().putLong(key, cursor).apply()
        val access = collectionAccess(Build.VERSION.SDK_INT, readPermission) {
            ContextCompat.checkSelfPermission(context, it) == PackageManager.PERMISSION_GRANTED
        }
        return CollectionCursor(key, cursor, access)
    }

    /**
     * Runs catch-up passes until no unknown items remain or the staging
     * budget is reached (so we do not loop until uploads free room).
     * Used by [MediaStoreObserver] on startup and `onChange`.
     */
    suspend fun scanCatchUp(
        context: Context,
        triggerSync: Boolean = true,
        enqueue: (MediaItem) -> Long = { UploadStaging.enqueue(context, it) },
        hasStagingBudget: ((MediaItem) -> Boolean)? = null,
    ): ScanPassResult = scanMutex.withLock {
        var last = ScanPassResult(0, 0, 0L, hasMore = false, stoppedForBudget = false)
        val proposedLineagePairs = mutableSetOf<Pair<String, String>>()
        while (coroutineContext.isActive) {
            val pass = runOnePassLocked(
                context = context,
                triggerSync = triggerSync,
                enqueue = enqueue,
                hasStagingBudget = hasStagingBudget,
                proposedLineagePairs = proposedLineagePairs,
            )
            last = pass
            if (!pass.hasMore || pass.stoppedForBudget) break
        }
        last
    }

    /**
     * Runs a single scan pass (at most 200 unknown items).
     * Used by periodic [com.branchdam.mobile.service.SyncWorker] runs
     * (`triggerSync = false`) and tests.
     */
    suspend fun scanOnePass(
        context: Context,
        triggerSync: Boolean = true,
        enqueue: (MediaItem) -> Long = { UploadStaging.enqueue(context, it) },
        hasStagingBudget: ((MediaItem) -> Boolean)? = null,
    ): ScanPassResult = scanMutex.withLock {
        runOnePassLocked(
            context = context,
            triggerSync = triggerSync,
            enqueue = enqueue,
            hasStagingBudget = hasStagingBudget,
            proposedLineagePairs = mutableSetOf(),
        )
    }

    /**
     * Announces persisted pending imports on startup (before or alongside
     * the startup catch-up scan).
     */
    suspend fun refreshPendingAnnouncements(context: Context): Boolean = scanMutex.withLock {
        lastAnnouncerContext = context
        try {
            importAnnouncer.refresh()
        } finally {
            lastAnnouncerContext = null
        }
    }

    private fun runOnePassLocked(
        context: Context,
        triggerSync: Boolean,
        enqueue: (MediaItem) -> Long,
        hasStagingBudget: ((MediaItem) -> Boolean)?,
        proposedLineagePairs: MutableSet<Pair<String, String>>,
    ): ScanPassResult {
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        @Suppress("InlinedApi")
        val images = collectionCursor(
            context, prefs, BranchDamKeys.OBSERVER_IMAGES_ADDED_CURSOR, Manifest.permission.READ_MEDIA_IMAGES,
        )
        @Suppress("InlinedApi")
        val videos = collectionCursor(
            context, prefs, BranchDamKeys.OBSERVER_VIDEOS_ADDED_CURSOR, Manifest.permission.READ_MEDIA_VIDEO,
        )
        val advancing = listOf(images, videos).filter { it.access == CollectionAccess.FULL }
        val startCursor = advancing.ifEmpty { listOf(images, videos) }.minOf { it.cursor }

        val pendingIds = EngineHolder.listPendingImports()?.mapTo(mutableSetOf()) { it.localId }
            ?: return ScanPassResult(0, 0, startCursor, hasMore = false, stoppedForBudget = false)
        val statuses = EngineHolder.getAllMediaStatusesOrNull()
            ?: return ScanPassResult(0, 0, startCursor, hasMore = false, stoppedForBudget = false)

        val backupFolders = BackupFolderPrefs.read(prefs)
        val autoImport = ImportConfirmationNotifier.getAutoImportEnabled(context)
        val passBudget = if (autoImport && hasStagingBudget == null) UploadStaging.newPassBudget(context) else null

        val result = NewMediaIntake.commit(
            startCursor = startCursor,
            orderedScanned = scanAddedMediaSequence(context, images.queryFloor, videos.queryFloor, DEFAULT_QUERY_LIMIT),
            isEligible = { BackupFolderPrefs.includes(backupFolders.keys, it) },
            isKnown = { item ->
                (statuses[item.contentUri] ?: "NOT_ENQUEUED") != "NOT_ENQUEUED" ||
                    item.contentUri in pendingIds ||
                    ImportConfirmationNotifier.isItemSuppressed(item.contentUri)
            },
            persist = { item ->
                persistIntent(
                    item = item,
                    autoImport = autoImport,
                    enqueue = enqueue,
                    hasStagingBudget = hasStagingBudget,
                    passBudget = passBudget,
                )
            },
            saveCursor = { cursor ->
                val editor = prefs.edit()
                advancing.forEach { editor.putLong(it.key, maxOf(it.cursor, cursor)) }
                editor.apply()
            },
        )

        if (result.enqueued.isNotEmpty()) {
            for (item in result.enqueued) {
                UploadStaging.enqueueMicroVideo(
                    context,
                    item,
                    skipIfAlreadyQueued = true,
                    statusProvider = { uri -> statuses[uri] ?: EngineHolder.getMediaStatus(uri) },
                )
            }
            if (triggerSync) {
                SyncScheduler.triggerImmediateSync(context)
            }
        }

        lastAnnouncerContext = context
        try {
            importAnnouncer.refresh(stagedThisPass = result.staged.size)
        } finally {
            lastAnnouncerContext = null
        }

        val newItems = result.enqueued + result.staged
        if (newItems.isNotEmpty()) {
            runLineageDetection(context, newItems, backupFolders.keys, proposedLineagePairs)
        }

        return ScanPassResult(
            enqueuedCount = result.enqueued.size,
            stagedCount = result.staged.size,
            cursor = result.cursor,
            hasMore = result.hasMore,
            stoppedForBudget = result.stoppedForBudget,
        )
    }

    private fun scanAddedMediaSequence(
        context: Context,
        minImageDateAddedUnix: Long,
        minVideoDateAddedUnix: Long,
        pageSize: Int,
    ): Sequence<MediaItem> = sequence {
        var imagePage = MediaScanner.queryImagesAddedSince(
            context,
            minDateAddedUnix = minImageDateAddedUnix,
            limit = pageSize,
        )
        var imageHasMore = imagePage.size >= pageSize
        var imageIndex = 0

        var videoPage = MediaScanner.queryVideosAddedSince(
            context,
            minDateAddedUnix = minVideoDateAddedUnix,
            limit = pageSize,
        )
        var videoHasMore = videoPage.size >= pageSize
        var videoIndex = 0

        while (true) {
            if (imageIndex >= imagePage.size && imageHasMore) {
                val last = imagePage.last()
                imagePage = MediaScanner.queryImagesAddedSince(
                    context,
                    minDateAddedUnix = minImageDateAddedUnix,
                    limit = pageSize,
                    afterDateAddedUnix = last.dateAddedUnix,
                    afterId = last.id,
                )
                imageHasMore = imagePage.size >= pageSize
                imageIndex = 0
            }
            if (videoIndex >= videoPage.size && videoHasMore) {
                val last = videoPage.last()
                videoPage = MediaScanner.queryVideosAddedSince(
                    context,
                    minDateAddedUnix = minVideoDateAddedUnix,
                    limit = pageSize,
                    afterDateAddedUnix = last.dateAddedUnix,
                    afterId = last.id,
                )
                videoHasMore = videoPage.size >= pageSize
                videoIndex = 0
            }

            val nextImage = imagePage.getOrNull(imageIndex)
            val nextVideo = videoPage.getOrNull(videoIndex)
            when {
                nextImage == null && nextVideo == null -> break
                nextVideo == null -> {
                    imageIndex++
                    yield(nextImage!!)
                }
                nextImage == null -> {
                    videoIndex++
                    yield(nextVideo)
                }
                nextImage.dateAddedUnix < nextVideo.dateAddedUnix ||
                    (nextImage.dateAddedUnix == nextVideo.dateAddedUnix && nextImage.id <= nextVideo.id) -> {
                    imageIndex++
                    yield(nextImage)
                }
                else -> {
                    videoIndex++
                    yield(nextVideo)
                }
            }
        }
    }

    private fun persistIntent(
        item: MediaItem,
        autoImport: Boolean,
        enqueue: (MediaItem) -> Long,
        hasStagingBudget: ((MediaItem) -> Boolean)?,
        passBudget: UploadStaging.PassBudget?,
    ): NewMediaIntake.Outcome {
        if (autoImport) {
            val reservedBytes = if (hasStagingBudget != null) {
                if (!hasStagingBudget(item)) {
                    return NewMediaIntake.Outcome.BUDGET_EXHAUSTED
                }
                null
            } else if (passBudget != null) {
                if (!passBudget.tryReserve(item.sizeBytes)) {
                    return NewMediaIntake.Outcome.BUDGET_EXHAUSTED
                }
                item.sizeBytes
            } else {
                null
            }
            val queueId = try {
                enqueue(item)
            } catch (e: Throwable) {
                if (reservedBytes != null) {
                    passBudget?.releaseReservation(reservedBytes)
                }
                throw e
            }
            if (queueId > 0L) {
                if (reservedBytes != null && reservedBytes <= 0L) {
                    // Some providers report SIZE=0; re-measure actual staged bytes so the cap holds.
                    passBudget?.refreshAndCheckRoom(0L)
                }
                return NewMediaIntake.Outcome.ENQUEUED
            }
            if (reservedBytes != null) {
                passBudget?.releaseReservation(reservedBytes)
            }
            val stillHasRoom = hasStagingBudget?.invoke(item)
                ?: passBudget?.refreshAndCheckRoom(item.sizeBytes)
                ?: true
            if (!stillHasRoom) {
                return NewMediaIntake.Outcome.BUDGET_EXHAUSTED
            }
        }
        return when (ImportConfirmationNotifier.stagePendingItem(item)) {
            EngineHolder.StageResult.STAGED -> NewMediaIntake.Outcome.STAGED
            EngineHolder.StageResult.SUPPRESSED -> NewMediaIntake.Outcome.ALREADY_DECIDED
            EngineHolder.StageResult.FAILED -> NewMediaIntake.Outcome.FAILED
        }
    }

    internal fun runLineageDetection(
        context: Context,
        newItems: List<MediaItem>,
        selectedFolders: Set<String>,
        proposedLineagePairs: MutableSet<Pair<String, String>>,
        extraCandidates: List<MediaItem> = emptyList(),
    ) {
        val recentImages = try {
            MediaScanner.queryRecentImages(context, minDateTakenUnix = 0, limit = 100)
                .filter { BackupFolderPrefs.includes(selectedFolders, it) }
        } catch (_: Throwable) {
            emptyList()
        }
        val candidateItems = (recentImages + extraCandidates + newItems).distinctBy { it.contentUri }
        val newItemUris = newItems.mapTo(mutableSetOf()) { it.contentUri }

        val pairs = PairDetector.findPairs(candidateItems).filter { pair ->
            (pair.masterRaw.contentUri in newItemUris || pair.derivativeJpeg.contentUri in newItemUris) &&
                (pair.masterRaw.contentUri to pair.derivativeJpeg.contentUri) !in proposedLineagePairs
        }
        if (pairs.isNotEmpty()) {
            PairDetector.registerPairLineage(pairs)
            for (pair in pairs) {
                if (com.branchdam.mobile.lineage.LineageReview.isAutomatic(pair.confidence)) {
                    proposedLineagePairs.add(pair.masterRaw.contentUri to pair.derivativeJpeg.contentUri)
                }
            }
        }

        val editDerivatives = newItems.filter { item ->
            item.filePath.contains("Edited", ignoreCase = true) ||
                item.filePath.contains("Restored", ignoreCase = true) ||
                item.filePath.contains("Luminar", ignoreCase = true)
        }
        if (editDerivatives.isNotEmpty()) {
            val edits = EditCorrelator.findInPhoneEdits(candidateItems, editDerivatives)
            EditCorrelator.registerEditLineage(edits)
        }
    }
}
