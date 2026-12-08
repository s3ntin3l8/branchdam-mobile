package com.branchdam.mobile.observer

import android.content.Context
import android.content.SharedPreferences
import com.branchdam.mobile.BranchDamKeys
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
 * concurrently. Each pass reads the `DATE_ADDED` cursor from preferences,
 * queries from `cursor - 24 h` ascending, drops already-known items before
 * staging/notifying/lineage, and processes at most 200 unknown items.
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
     * Reads the current `DATE_ADDED` cursor from [prefs].
     *
     * Migration: when [BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR] is absent,
     * seeds from [BranchDamKeys.OBSERVER_LAST_SCANNED_TIMESTAMP] (clamped to
     * [nowSeconds], because the legacy value was a capture date that could lie
     * ahead of the clock), or `[nowSeconds] - 24 h` when neither key exists.
     */
    internal fun readCursor(
        prefs: SharedPreferences,
        nowSeconds: Long = clockSecondsFn(),
    ): Long {
        if (prefs.contains(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR)) {
            return prefs.getLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, nowSeconds - OVERLAP_SECONDS)
                .coerceAtLeast(0L)
        }
        if (prefs.contains(BranchDamKeys.OBSERVER_LAST_SCANNED_TIMESTAMP)) {
            val legacy = prefs.getLong(BranchDamKeys.OBSERVER_LAST_SCANNED_TIMESTAMP, nowSeconds - OVERLAP_SECONDS)
            return legacy.coerceIn(0L, nowSeconds)
        }
        return (nowSeconds - OVERLAP_SECONDS).coerceAtLeast(0L)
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
        hasStagingBudget: (MediaItem) -> Boolean = { UploadStaging.hasStagingBudget(context, it.sizeBytes) },
    ): ScanPassResult = scanMutex.withLock {
        var last = ScanPassResult(0, 0, 0L, hasMore = false, stoppedForBudget = false)
        while (coroutineContext.isActive) {
            val pass = runOnePassLocked(
                context = context,
                triggerSync = triggerSync,
                enqueue = enqueue,
                hasStagingBudget = hasStagingBudget,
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
        hasStagingBudget: (MediaItem) -> Boolean = { UploadStaging.hasStagingBudget(context, it.sizeBytes) },
    ): ScanPassResult = scanMutex.withLock {
        runOnePassLocked(
            context = context,
            triggerSync = triggerSync,
            enqueue = enqueue,
            hasStagingBudget = hasStagingBudget,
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
        hasStagingBudget: (MediaItem) -> Boolean,
    ): ScanPassResult {
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        val pendingIds = EngineHolder.listPendingImports()?.mapTo(mutableSetOf()) { it.localId }
            ?: return ScanPassResult(0, 0, readCursor(prefs), hasMore = false, stoppedForBudget = false)

        val startCursor = readCursor(prefs)
        val minDateAddedUnix = (startCursor - OVERLAP_SECONDS).coerceAtLeast(0L)
        val images = MediaScanner.queryImagesAddedSince(
            context,
            minDateAddedUnix = minDateAddedUnix,
            limit = DEFAULT_QUERY_LIMIT,
        )
        val videos = MediaScanner.queryVideosAddedSince(
            context,
            minDateAddedUnix = minDateAddedUnix,
            limit = DEFAULT_QUERY_LIMIT,
        )
        val backupFolders = BackupFolderPrefs.read(prefs)
        val autoImport = ImportConfirmationNotifier.getAutoImportEnabled(context)

        val result = NewMediaIntake.commit(
            startCursor = startCursor,
            scanned = images + videos,
            isEligible = { BackupFolderPrefs.admitsNewCapture(backupFolders, it) },
            isKnown = { item ->
                EngineHolder.getMediaStatus(item.contentUri) != "NOT_ENQUEUED" ||
                    item.contentUri in pendingIds ||
                    ImportConfirmationNotifier.isItemSuppressed(item.contentUri)
            },
            persist = { item ->
                persistIntent(
                    context = context,
                    item = item,
                    autoImport = autoImport,
                    enqueue = enqueue,
                    hasStagingBudget = hasStagingBudget,
                )
            },
            saveCursor = { cursor ->
                prefs.edit().putLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, cursor).apply()
            },
        )

        if (result.enqueued.isNotEmpty()) {
            for (item in result.enqueued) {
                UploadStaging.enqueueMicroVideo(
                    context,
                    item,
                    skipIfAlreadyQueued = true,
                    statusProvider = EngineHolder::getMediaStatus,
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
            runLineageDetection(context, newItems, backupFolders)
        }

        return ScanPassResult(
            enqueuedCount = result.enqueued.size,
            stagedCount = result.staged.size,
            cursor = result.cursor,
            hasMore = result.hasMore,
            stoppedForBudget = result.stoppedForBudget,
        )
    }

    private fun persistIntent(
        context: Context,
        item: MediaItem,
        autoImport: Boolean,
        enqueue: (MediaItem) -> Long,
        hasStagingBudget: (MediaItem) -> Boolean,
    ): NewMediaIntake.Outcome {
        if (autoImport) {
            if (!hasStagingBudget(item)) {
                return NewMediaIntake.Outcome.BUDGET_EXHAUSTED
            }
            val queueId = enqueue(item)
            if (queueId > 0L) return NewMediaIntake.Outcome.ENQUEUED
            if (!UploadStaging.hasStagingBudget(context, item.sizeBytes)) {
                return NewMediaIntake.Outcome.BUDGET_EXHAUSTED
            }
        }
        return when (ImportConfirmationNotifier.stagePendingItem(item)) {
            EngineHolder.StageResult.STAGED -> NewMediaIntake.Outcome.STAGED
            EngineHolder.StageResult.SUPPRESSED -> NewMediaIntake.Outcome.ALREADY_DECIDED
            EngineHolder.StageResult.FAILED -> NewMediaIntake.Outcome.FAILED
        }
    }

    private fun runLineageDetection(
        context: Context,
        newItems: List<MediaItem>,
        backupFolders: Map<String, Long>,
    ) {
        val recentImages = try {
            MediaScanner.queryRecentImages(context, minDateTakenUnix = 0, limit = 100)
                .filter { BackupFolderPrefs.admitsNewCapture(backupFolders, it) }
        } catch (_: Throwable) {
            emptyList()
        }
        val candidateItems = (recentImages + newItems).distinctBy { it.id }

        val pairs = PairDetector.findPairs(candidateItems)
        PairDetector.registerPairLineage(pairs)

        val editDerivatives = newItems.filter { item ->
            item.filePath.contains("Edited", ignoreCase = true) ||
                item.filePath.contains("Restored", ignoreCase = true) ||
                item.filePath.contains("Luminar", ignoreCase = true)
        }
        if (editDerivatives.isNotEmpty()) {
            val edits = EditCorrelator.findInPhoneEdits(newItems, editDerivatives)
            EditCorrelator.registerEditLineage(edits)
        }
    }
}
