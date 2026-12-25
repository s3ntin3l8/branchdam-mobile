package com.branchdam.mobile

import android.Manifest
import android.content.ContentResolver
import android.content.Context
import android.content.ContextWrapper
import android.content.pm.PackageManager
import android.database.MatrixCursor
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import androidx.test.core.app.ApplicationProvider
import androidx.work.Configuration
import androidx.work.ListenableWorker
import androidx.work.NetworkType
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.testing.TestListenableWorkerBuilder
import androidx.work.testing.WorkManagerTestInitHelper
import com.branchdam.mobile.observer.BackupFolderPrefs
import com.branchdam.mobile.observer.MediaItem
import com.branchdam.mobile.observer.MediaScanner
import com.branchdam.mobile.observer.UploadStaging
import com.branchdam.mobile.service.BackfillState
import com.branchdam.mobile.service.BackfillWaitReason
import com.branchdam.mobile.service.CameraRollBackfillScheduler
import com.branchdam.mobile.service.CameraRollBackfillWorker
import com.branchdam.mobile.service.SyncScheduler
import com.branchdam.mobile.triage.LocalFileState
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.mockito.kotlin.any
import org.mockito.kotlin.anyOrNull
import org.mockito.kotlin.eq
import org.mockito.kotlin.mock
import org.mockito.kotlin.whenever
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.ByteArrayInputStream
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class CameraRollBackfillWorkerTest {

    companion object {
        // Read when the class loads, before any test replaces the seam.
        private val defaultCleanupStagedFn = CameraRollBackfillWorker.cleanupStagedFn
    }

    @get:Rule
    val tempFolder = TemporaryFolder()

    private lateinit var baseContext: Context
    private lateinit var testContext: Context

    @Before
    fun setUp() {
        baseContext = ApplicationProvider.getApplicationContext()
        WorkManagerTestInitHelper.initializeTestWorkManager(
            baseContext,
            Configuration.Builder().setMinimumLoggingLevel(android.util.Log.DEBUG).build(),
        )
        testContext = object : ContextWrapper(baseContext) {
            override fun getNoBackupFilesDir(): File = tempFolder.root
        }
        testContext.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE).edit().clear().commit()
        EngineHolder.mockPendingImports.clear()
        EngineHolder.mockMediaStatusMap.clear()
        resetWorkerSeams()
    }

    @After
    fun tearDown() {
        resetWorkerSeams()
        EngineHolder.mockPendingImports.clear()
        EngineHolder.mockMediaStatusMap.clear()
    }

    private fun resetWorkerSeams() {
        CameraRollBackfillWorker.sdkIntProvider = { Build.VERSION.SDK_INT }
        CameraRollBackfillWorker.hasMediaLocationProvider = { true }
        CameraRollBackfillWorker.engineInitializedProvider = { true }
        CameraRollBackfillWorker.maxImageIdProvider = { 0L }
        CameraRollBackfillWorker.maxVideoIdProvider = { 0L }
        CameraRollBackfillWorker.totalCountProvider = { _, imgMax, vidMax, _, _ -> (imgMax + vidMax).toInt() }
        CameraRollBackfillWorker.imagePageProvider = { _, _, _, _, _ -> emptyList() }
        CameraRollBackfillWorker.videoPageProvider = { _, _, _, _, _ -> emptyList() }
        CameraRollBackfillWorker.statusProvider = EngineHolder::getMediaStatus
        CameraRollBackfillWorker.allStatusesProvider = EngineHolder::getAllMediaStatuses
        // Matches the default enqueueMediaFn, which accepts every staged copy.
        CameraRollBackfillWorker.stagedStatusProvider = { "PENDING" }
        CameraRollBackfillWorker.pendingUploadsCountProvider = { 0L }
        CameraRollBackfillWorker.pendingImportsProvider = { EngineHolder.listPendingImports() }
        CameraRollBackfillWorker.deletePendingImportFn = EngineHolder::deletePendingImport
        CameraRollBackfillWorker.isSuppressedProvider = { EngineHolder.isImportSuppressed(it) }
        CameraRollBackfillWorker.stageItemFn = { ctx, item ->
            val file = File(UploadStaging.stagingDir(ctx).apply { mkdirs() }, "${item.id}_${item.displayName}")
            file.writeBytes(ByteArray(item.sizeBytes.toInt().coerceAtLeast(1)))
            UploadStaging.BackfillStageOutcome.Ready(file.absolutePath, isStagedCopy = true, baseline = LocalFileState.UNKNOWN)
        }
        CameraRollBackfillWorker.enqueueMediaFn = { _, _, _, _, _ -> 1L }
        CameraRollBackfillWorker.enqueueMicroVideoFn = { _, _ -> UploadStaging.MicroVideoResult.NO_EXTRACTABLE_VIDEO }
        CameraRollBackfillWorker.lineageDetectionFn = { _, _, _, _, _ -> }
        CameraRollBackfillWorker.triggerSyncFn = {}
        CameraRollBackfillWorker.usableSpaceProvider = { 10L * 1024L * 1024L * 1024L }
        CameraRollBackfillWorker.stagedCountProvider = UploadStaging::stagedCopyCount
        CameraRollBackfillWorker.stagedBytesProvider = UploadStaging::stagedCopyBytes
        CameraRollBackfillWorker.cleanupStagedFn = { 0 }
        CameraRollBackfillWorker.clockMsFn = { 1_000_000L }
        CameraRollBackfillWorker.enqueueContinuationFn = { _, _, _ -> }
    }

    private fun imageItem(id: Long, folder: String = "Camera", sizeBytes: Long = 100L) = MediaItem(
        id = id,
        contentUri = "content://media/external/images/media/$id",
        filePath = "/storage/emulated/0/DCIM/$folder/IMG_$id.JPG",
        displayName = "IMG_$id.JPG",
        mimeType = "image/jpeg",
        sizeBytes = sizeBytes,
        dateTakenUnix = 1_700_000_000L + id,
        isRaw = false,
        folderName = folder,
    )

    private fun videoItem(id: Long, folder: String = "Camera", sizeBytes: Long = 200L) = MediaItem(
        id = id,
        contentUri = "content://media/external/video/media/$id",
        filePath = "/storage/emulated/0/DCIM/$folder/VID_$id.MP4",
        displayName = "VID_$id.MP4",
        mimeType = "video/mp4",
        sizeBytes = sizeBytes,
        dateTakenUnix = 1_700_000_000L + id,
        isRaw = false,
        folderName = folder,
    )

    private fun prepareRunningPrefs(fromDateUnix: Long = 0L) {
        testContext.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE).edit()
            .putString(BranchDamKeys.BACKFILL_STATE, BackfillState.RUNNING.name)
            .putString(BranchDamKeys.BACKFILL_WAIT_REASON, "")
            .putLong(BranchDamKeys.BACKFILL_FROM_DATE_UNIX, fromDateUnix)
            .putLong(BranchDamKeys.BACKFILL_IMAGE_LAST_ID, 0L)
            .putLong(BranchDamKeys.BACKFILL_IMAGE_MAX_ID, -1L)
            .putLong(BranchDamKeys.BACKFILL_VIDEO_LAST_ID, 0L)
            .putLong(BranchDamKeys.BACKFILL_VIDEO_MAX_ID, -1L)
            .putInt(BranchDamKeys.BACKFILL_PROCESSED_COUNT, 0)
            .putInt(BranchDamKeys.BACKFILL_TOTAL_COUNT, 0)
            .putInt(BranchDamKeys.BACKFILL_FAILED_COUNT, 0)
            .commit()
    }

    private fun buildWorker(): CameraRollBackfillWorker =
        TestListenableWorkerBuilder<CameraRollBackfillWorker>(testContext).build()

    @Test
    fun libraryLargerThan5000ImagesAnd1000VideosIsFullyEnumerated() = runBlocking {
        val totalImages = 5250L
        val totalVideos = 1150L
        val enqueuedIds = mutableListOf<String>()
        prepareRunningPrefs()

        CameraRollBackfillWorker.maxImageIdProvider = { totalImages }
        CameraRollBackfillWorker.maxVideoIdProvider = { totalVideos }
        CameraRollBackfillWorker.imagePageProvider = { _, lastId, maxId, _, limit ->
            val start = lastId + 1
            val end = minOf(maxId, lastId + limit)
            if (start > end) emptyList() else (start..end).map { imageItem(it) }
        }
        CameraRollBackfillWorker.videoPageProvider = { _, lastId, maxId, _, limit ->
            val start = lastId + 1
            val end = minOf(maxId, lastId + limit)
            if (start > end) emptyList() else (start..end).map { videoItem(it) }
        }
        // Keep stagedCountProvider at 0 so this test exercises full enumeration across many pages.
        CameraRollBackfillWorker.stagedCountProvider = { 0 }
        CameraRollBackfillWorker.stagedBytesProvider = { 0L }
        CameraRollBackfillWorker.enqueueMediaFn = { _, _, _, localId, _ ->
            enqueuedIds += localId
            enqueuedIds.size.toLong()
        }

        val result = buildWorker().doWork()
        assertEquals(ListenableWorker.Result.success(), result)
        assertEquals((totalImages + totalVideos).toInt(), enqueuedIds.size)

        val prefs = testContext.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        assertEquals(BackfillState.COMPLETED.name, prefs.getString(BranchDamKeys.BACKFILL_STATE, null))
        assertEquals(totalImages, prefs.getLong(BranchDamKeys.BACKFILL_IMAGE_LAST_ID, -1L))
        assertEquals(totalVideos, prefs.getLong(BranchDamKeys.BACKFILL_VIDEO_LAST_ID, -1L))
    }

    @Test
    fun stoppingMidRunAndStartingNewWorkerResumesWithoutRestagingFinishedItems() = runBlocking {
        val stagedIds = mutableListOf<String>()
        var nowMs = 1_000L
        var continuationDelay: Long? = null
        prepareRunningPrefs()

        CameraRollBackfillWorker.maxImageIdProvider = { 5L }
        CameraRollBackfillWorker.maxVideoIdProvider = { 0L }
        CameraRollBackfillWorker.imagePageProvider = { _, lastId, maxId, _, _ ->
            ((lastId + 1)..maxId).map { imageItem(it) }
        }
        CameraRollBackfillWorker.clockMsFn = { nowMs }
        CameraRollBackfillWorker.stageItemFn = { ctx, item ->
            stagedIds += item.contentUri
            if (item.id == 3L && nowMs == 1_000L) {
                // Simulate hitting the time budget right after item 2 was persisted.
                nowMs += CameraRollBackfillWorker.BACKGROUND_BUDGET_MS + 1L
            }
            val file = File(UploadStaging.stagingDir(ctx).apply { mkdirs() }, "${item.id}_${item.displayName}")
            file.writeBytes(byteArrayOf(1))
            UploadStaging.BackfillStageOutcome.Ready(file.absolutePath, isStagedCopy = true, baseline = LocalFileState.UNKNOWN)
        }
        CameraRollBackfillWorker.enqueueContinuationFn = { _, delay, _ -> continuationDelay = delay }

        // First worker processes items 1, 2, 3, then hits budget before item 4.
        val firstResult = buildWorker().doWork()
        assertEquals(ListenableWorker.Result.success(), firstResult)
        assertEquals(0L, continuationDelay)
        assertEquals(listOf(1L, 2L, 3L).map { imageItem(it).contentUri }, stagedIds)

        // Second worker resumes from lastId=3 and processes only items 4 and 5.
        val secondResult = buildWorker().doWork()
        assertEquals(ListenableWorker.Result.success(), secondResult)
        assertEquals(listOf(1L, 2L, 3L, 4L, 5L).map { imageItem(it).contentUri }, stagedIds)
    }

    @Test
    fun runningTwiceEnqueuesNothingSecondTimeAndDeduplicatedCopyIsRemoved() = runBlocking {
        val item1 = imageItem(1)
        val item2 = imageItem(2)
        val stagedFiles = mutableMapOf<String, File>()
        val statusMap = mutableMapOf<String, String>()
        val uriStatusMap = mutableMapOf<String, String>()
        var nextQueueId = 1L

        prepareRunningPrefs()
        CameraRollBackfillWorker.maxImageIdProvider = { 2L }
        CameraRollBackfillWorker.imagePageProvider = { _, lastId, maxId, _, _ ->
            listOf(item1, item2).filter { it.id in (lastId + 1)..maxId }
        }
        CameraRollBackfillWorker.statusProvider = { uri -> uriStatusMap[uri] ?: "NOT_ENQUEUED" }
        CameraRollBackfillWorker.stagedStatusProvider = { path -> statusMap[path] ?: "NOT_ENQUEUED" }
        CameraRollBackfillWorker.stageItemFn = { ctx, item ->
            val file = File(UploadStaging.stagingDir(ctx).apply { mkdirs() }, "${item.id}_${item.displayName}")
            file.writeBytes(byteArrayOf(1, 2, 3))
            stagedFiles[item.contentUri] = file
            UploadStaging.BackfillStageOutcome.Ready(file.absolutePath, isStagedCopy = true, baseline = LocalFileState.UNKNOWN)
        }
        CameraRollBackfillWorker.enqueueMediaFn = { path, _, _, localId, _ ->
            if (localId == item1.contentUri) {
                // Normal enqueue: upload row references `path`.
                statusMap[path] = "PENDING"
                uriStatusMap[localId] = "PENDING"
                nextQueueId++
            } else {
                // Content-deduplicated: core returns existing row ID, but `statusMap` has an existing
                // row under another path and NO row for `path`.
                statusMap["/other/existing/path.jpg"] = "COMPLETED"
                uriStatusMap[localId] = "COMPLETED"
                99L
            }
        }

        buildWorker().doWork()

        assertTrue("referenced staged copy must be kept", stagedFiles[item1.contentUri]!!.exists())
        assertFalse("content-deduplicated staged copy must be removed", stagedFiles[item2.contentUri]!!.exists())

        // Second run: both items now have non-NOT_ENQUEUED status, so nothing is staged or enqueued.
        var stagedOnSecondRun = 0
        CameraRollBackfillWorker.stageItemFn = { _, _ ->
            stagedOnSecondRun++
            UploadStaging.BackfillStageOutcome.Failed
        }
        prepareRunningPrefs()
        buildWorker().doWork()
        assertEquals(0, stagedOnSecondRun)
    }

    @Test
    fun fullStatusMapIsReadOncePerRunAndNeverPerStagedItem() = runBlocking {
        // More than two pages, so a full read per page would show.
        val itemCount = CameraRollBackfillWorker.PAGE_SIZE * 2 + 1
        var pages = 0
        var fullReads = 0
        val singleReads = mutableListOf<String>()
        prepareRunningPrefs()
        CameraRollBackfillWorker.maxImageIdProvider = { itemCount.toLong() }
        CameraRollBackfillWorker.imagePageProvider = { _, lastId, maxId, _, limit ->
            pages++
            ((lastId + 1)..minOf(maxId, lastId + limit)).map { imageItem(it) }
        }
        // Keeps the staging cap from pausing the run before the last page.
        CameraRollBackfillWorker.stagedCountProvider = { 0 }
        CameraRollBackfillWorker.stagedBytesProvider = { 0L }
        CameraRollBackfillWorker.cleanupStagedFn = defaultCleanupStagedFn
        CameraRollBackfillWorker.allStatusesProvider = {
            fullReads++
            emptyMap()
        }
        CameraRollBackfillWorker.stagedStatusProvider = { path ->
            singleReads += path
            "PENDING"
        }

        buildWorker().doWork()

        assertEquals(3, pages)
        assertEquals("only the cleanup at the start of the run", 1, fullReads)
        assertEquals(itemCount, singleReads.size)
        assertEquals(itemCount, UploadStaging.stagedCopyCount(testContext))
    }

    @Test
    fun stagedCopyIsKeptWhenItsStatusCannotBeRead() = runBlocking {
        prepareRunningPrefs()
        CameraRollBackfillWorker.maxImageIdProvider = { 1L }
        CameraRollBackfillWorker.imagePageProvider = { _, lastId, maxId, _, _ ->
            ((lastId + 1)..maxId).map { imageItem(it) }
        }
        CameraRollBackfillWorker.stagedStatusProvider = { null }

        buildWorker().doWork()

        assertEquals(1, UploadStaging.stagedCopyCount(testContext))
    }

    @Test
    fun waitingForUploadBacksOffUntilProgressResumes() = runBlocking {
        val continuations = mutableListOf<Pair<Long, Boolean>>()
        var stagedCount = CameraRollBackfillWorker.MAX_STAGED_ITEMS
        prepareRunningPrefs()
        CameraRollBackfillWorker.maxImageIdProvider = { 2L }
        CameraRollBackfillWorker.imagePageProvider = { _, lastId, maxId, _, _ ->
            ((lastId + 1)..maxId).map { imageItem(it) }
        }
        CameraRollBackfillWorker.stagedCountProvider = { stagedCount }
        CameraRollBackfillWorker.enqueueContinuationFn = { _, delay, waiting -> continuations += delay to waiting }

        repeat(3) { buildWorker().doWork() }
        // One item gets through before the cap is hit again: the delay starts over.
        stagedCount = CameraRollBackfillWorker.MAX_STAGED_ITEMS - 1
        CameraRollBackfillWorker.enqueueMediaFn = { _, _, _, _, _ ->
            stagedCount = CameraRollBackfillWorker.MAX_STAGED_ITEMS
            1L
        }
        buildWorker().doWork()

        assertEquals(listOf(30L to true, 60L to true, 120L to true, 30L to true), continuations)
        assertEquals(
            CameraRollBackfillWorker.MAX_WAIT_DELAY_SECONDS,
            CameraRollBackfillWorker.waitDelaySeconds(Int.MAX_VALUE),
        )
    }

    @Test
    fun waitingContinuationNeedsTheSyncNetworkAndFollowsTheMobileDataSetting() {
        fun pending() = WorkManager.getInstance(testContext)
            .getWorkInfosForUniqueWork(CameraRollBackfillScheduler.UNIQUE_WORK_NAME)
            .get()
            .single { !it.state.isFinished }

        SyncScheduler.setSyncOnMobileData(testContext, false)
        CameraRollBackfillScheduler.enqueueContinuation(testContext, 60L, waitingForUpload = true)
        assertEquals(NetworkType.UNMETERED, pending().constraints.requiredNetworkType)
        assertTrue(pending().constraints.requiresBatteryNotLow())
        assertTrue(pending().constraints.requiresStorageNotLow())

        testContext.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE).edit()
            .putString(BranchDamKeys.BACKFILL_STATE, BackfillState.WAITING.name)
            .putString(BranchDamKeys.BACKFILL_WAIT_REASON, BackfillWaitReason.STAGING_CAP.name)
            .commit()
        SyncScheduler.setSyncOnMobileData(testContext, true)
        CameraRollBackfillScheduler.applyNetworkSetting(testContext)
        assertEquals(NetworkType.CONNECTED, pending().constraints.requiredNetworkType)
        SyncScheduler.setSyncOnMobileData(testContext, false)
    }

    @Test
    fun stagingStopsAtBackpressureLimitAndContinuesAfterCopiesAreReaped() = runBlocking {
        val total = 25L
        val enqueuedIds = mutableListOf<Long>()
        var continuationDelay: Long? = null

        prepareRunningPrefs()
        CameraRollBackfillWorker.maxImageIdProvider = { total }
        CameraRollBackfillWorker.imagePageProvider = { _, lastId, maxId, _, _ ->
            ((lastId + 1)..maxId).map { imageItem(it) }
        }
        CameraRollBackfillWorker.enqueueMediaFn = { _, _, _, localId, _ ->
            val id = localId.substringAfterLast('/').toLong()
            enqueuedIds += id
            id
        }
        CameraRollBackfillWorker.enqueueContinuationFn = { _, delay, _ -> continuationDelay = delay }

        // First run stops at MAX_STAGED_ITEMS (20).
        buildWorker().doWork()
        assertEquals(CameraRollBackfillWorker.MAX_STAGED_ITEMS, enqueuedIds.size)
        assertEquals(CameraRollBackfillWorker.WAIT_DELAY_SECONDS, continuationDelay)
        val prefs = testContext.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        assertEquals(BackfillState.WAITING.name, prefs.getString(BranchDamKeys.BACKFILL_STATE, null))
        assertEquals(
            BackfillWaitReason.STAGING_CAP.name,
            prefs.getString(BranchDamKeys.BACKFILL_WAIT_REASON, null),
        )

        // Reap staged copies and resume: remaining 5 items are staged and completed.
        UploadStaging.stagingDir(testContext).listFiles().orEmpty().forEach { it.delete() }
        buildWorker().doWork()
        assertEquals(total.toInt(), enqueuedIds.size)
        assertEquals(BackfillState.COMPLETED.name, prefs.getString(BranchDamKeys.BACKFILL_STATE, null))
    }

    @Test
    fun lowSpaceOrRefusedOriginalNeverEnqueuesRedactedCopy() = runBlocking {
        val item = imageItem(1)
        val resolver = mock<ContentResolver>()
        whenever(resolver.openInputStream(Uri.parse(item.contentUri))).thenReturn(ByteArrayInputStream(byteArrayOf(1, 2, 3)))
        val ctx = object : ContextWrapper(testContext) {
            override fun getContentResolver(): ContentResolver = resolver
            override fun checkPermission(permission: String, pid: Int, uid: Int): Int =
                if (permission == Manifest.permission.ACCESS_MEDIA_LOCATION) {
                    PackageManager.PERMISSION_GRANTED
                } else {
                    super.checkPermission(permission, pid, uid)
                }
        }

        // Refused original (SecurityException from setRequireOriginal) must return Failed, never fallback.
        val refusedOutcome = UploadStaging.stageOriginalForBackfill(
            context = ctx,
            item = item,
            sdkInt = Build.VERSION_CODES.Q,
            hasMediaLocation = true,
            openOriginal = { throw SecurityException("denied") },
        )
        assertEquals(UploadStaging.BackfillStageOutcome.Failed, refusedOutcome)

        // Missing ACCESS_MEDIA_LOCATION on API 29+ returns MissingMediaLocation, never STAGE_REDACTED.
        val missingPermOutcome = UploadStaging.stageOriginalForBackfill(
            context = ctx,
            item = item,
            sdkInt = Build.VERSION_CODES.Q,
            hasMediaLocation = false,
        )
        assertEquals(UploadStaging.BackfillStageOutcome.MissingMediaLocation, missingPermOutcome)

        // Out-of-space error returns OutOfSpace, never redacted DATA fallback.
        val lowSpaceOutcome = UploadStaging.stageOriginalForBackfill(
            context = ctx,
            item = item,
            sdkInt = Build.VERSION_CODES.R,
            hasMediaLocation = true,
            usableSpaceProvider = { 10L },
            openOriginal = { throw java.io.IOException("ENOSPC: No space left on device") },
        )
        assertEquals(UploadStaging.BackfillStageOutcome.OutOfSpace, lowSpaceOutcome)
    }

    @Test
    fun nonSelectedFoldersAreSkippedWithoutMarkingSuppressedAndLastIdAdvances() = runBlocking {
        val prefs = testContext.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        BackupFolderPrefs.setEnabled(prefs, "Camera", true)
        prepareRunningPrefs()

        val enqueued = mutableListOf<Long>()
        CameraRollBackfillWorker.maxImageIdProvider = { 2L }
        CameraRollBackfillWorker.imagePageProvider = { _, lastId, maxId, _, _ ->
            listOf(
                imageItem(1, folder = "Screenshots"),
                imageItem(2, folder = "Camera"),
            ).filter { it.id in (lastId + 1)..maxId }
        }
        CameraRollBackfillWorker.enqueueMediaFn = { _, _, _, localId, _ ->
            val id = localId.substringAfterLast('/').toLong()
            enqueued += id
            id
        }

        buildWorker().doWork()
        assertEquals(listOf(2L), enqueued)
        assertFalse(EngineHolder.isImportSuppressed(imageItem(1, folder = "Screenshots").contentUri))
        assertEquals(2L, prefs.getLong(BranchDamKeys.BACKFILL_IMAGE_LAST_ID, 0L))
    }

    @Test
    fun mediaScannerPagedQueryStopsAtLimitEvenIfProviderIgnoresLimit() {
        val resolver = mock<ContentResolver>()
        whenever(resolver.query(eq(MediaStore.Images.Media.EXTERNAL_CONTENT_URI), any(), anyOrNull(), anyOrNull()))
            .thenAnswer {
                MatrixCursor(it.getArgument<Array<String>>(1)).apply {
                    for (id in 1L..10L) {
                        addRow(
                            arrayOf<Any>(
                                id, "IMG_$id.JPG", "/DCIM/Camera/IMG_$id.JPG", "image/jpeg",
                                100L, 1_700_000_000_000L, 1_700_000_000L, "Camera", 0,
                            ),
                        )
                    }
                }
            }
        val ctx = object : ContextWrapper(testContext) {
            override fun getContentResolver(): ContentResolver = resolver
        }

        val page = MediaScanner.queryImagesPage(ctx, lastId = 0L, maxId = 10L, fromDateUnixSeconds = 0L, limit = 3)
        assertEquals(listOf(1L, 2L, 3L), page?.map { it.id })
    }

    @Test
    fun pageFetchFailureDoesNotAdvanceLastIdOrCompleteRun() = runBlocking {
        prepareRunningPrefs()
        CameraRollBackfillWorker.maxImageIdProvider = { 5L }
        CameraRollBackfillWorker.maxVideoIdProvider = { 0L }
        CameraRollBackfillWorker.imagePageProvider = { _, _, _, _, _ -> null }

        val result = buildWorker().doWork()
        assertEquals(ListenableWorker.Result.retry(), result)

        val prefs = testContext.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        assertEquals(0L, prefs.getLong(BranchDamKeys.BACKFILL_IMAGE_LAST_ID, -1L))
        assertEquals(BackfillState.WAITING.name, prefs.getString(BranchDamKeys.BACKFILL_STATE, null))
        assertEquals(
            BackfillWaitReason.MEDIA_READ_FAILED.name,
            prefs.getString(BranchDamKeys.BACKFILL_WAIT_REASON, null),
        )
    }

    @Test
    fun maxIdFetchFailureDoesNotPersistZeroSnapshot() = runBlocking {
        prepareRunningPrefs()
        CameraRollBackfillWorker.maxImageIdProvider = { null }
        CameraRollBackfillWorker.maxVideoIdProvider = { 3L }

        val result = buildWorker().doWork()
        assertEquals(ListenableWorker.Result.retry(), result)

        val prefs = testContext.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        assertEquals(-1L, prefs.getLong(BranchDamKeys.BACKFILL_IMAGE_MAX_ID, -99L))
        assertEquals(-1L, prefs.getLong(BranchDamKeys.BACKFILL_VIDEO_MAX_ID, -99L))
        assertEquals(BackfillState.WAITING.name, prefs.getString(BranchDamKeys.BACKFILL_STATE, null))
        assertEquals(
            BackfillWaitReason.MEDIA_READ_FAILED.name,
            prefs.getString(BranchDamKeys.BACKFILL_WAIT_REASON, null),
        )
    }

    @Test
    fun totalCountFailureDoesNotPersistSnapshot() = runBlocking {
        prepareRunningPrefs()
        CameraRollBackfillWorker.maxImageIdProvider = { 5L }
        CameraRollBackfillWorker.maxVideoIdProvider = { 3L }
        CameraRollBackfillWorker.totalCountProvider = { _, _, _, _, _ -> null }

        val result = buildWorker().doWork()
        assertEquals(ListenableWorker.Result.retry(), result)

        val prefs = testContext.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        assertEquals(-1L, prefs.getLong(BranchDamKeys.BACKFILL_IMAGE_MAX_ID, -99L))
        assertEquals(-1L, prefs.getLong(BranchDamKeys.BACKFILL_VIDEO_MAX_ID, -99L))
        assertEquals(0, prefs.getInt(BranchDamKeys.BACKFILL_TOTAL_COUNT, -1))
        assertEquals(BackfillState.WAITING.name, prefs.getString(BranchDamKeys.BACKFILL_STATE, null))
        assertEquals(
            BackfillWaitReason.MEDIA_READ_FAILED.name,
            prefs.getString(BranchDamKeys.BACKFILL_WAIT_REASON, null),
        )
    }

    @Test
    fun mediaScannerDistinguishesDeniedOrNullCursorFromEmptyCursor() {
        val deniedResolver = mock<ContentResolver>()
        whenever(deniedResolver.query(any(), any(), anyOrNull(), anyOrNull()))
            .thenThrow(SecurityException("revoked"))
        val deniedCtx = object : ContextWrapper(testContext) {
            override fun getContentResolver(): ContentResolver = deniedResolver
        }
        assertEquals(null, MediaScanner.queryMaxImageId(deniedCtx))
        assertEquals(null, MediaScanner.queryImagesPage(deniedCtx, lastId = 0L, maxId = 10L))

        val nullCursorResolver = mock<ContentResolver>()
        whenever(nullCursorResolver.query(any(), any(), anyOrNull(), anyOrNull())).thenReturn(null)
        val nullCtx = object : ContextWrapper(testContext) {
            override fun getContentResolver(): ContentResolver = nullCursorResolver
        }
        assertEquals(null, MediaScanner.queryMaxImageId(nullCtx))
        assertEquals(null, MediaScanner.queryImagesPage(nullCtx, lastId = 0L, maxId = 10L))

        val emptyResolver = mock<ContentResolver>()
        whenever(emptyResolver.query(any(), any(), anyOrNull(), anyOrNull()))
            .thenAnswer { MatrixCursor(it.getArgument<Array<String>>(1)) }
        val emptyCtx = object : ContextWrapper(testContext) {
            override fun getContentResolver(): ContentResolver = emptyResolver
        }
        assertEquals(0L, MediaScanner.queryMaxImageId(emptyCtx))
        assertEquals(emptyList<MediaItem>(), MediaScanner.queryImagesPage(emptyCtx, lastId = 0L, maxId = 10L))
    }

    @Test
    fun engineNotReadyRetriesUpToCapThenStopsWaiting() = runBlocking {
        prepareRunningPrefs()
        CameraRollBackfillWorker.engineInitializedProvider = { false }

        val underCapWorker = TestListenableWorkerBuilder<CameraRollBackfillWorker>(testContext)
            .setRunAttemptCount(CameraRollBackfillWorker.MAX_ENGINE_WAIT_ATTEMPTS - 1)
            .build()
        assertEquals(ListenableWorker.Result.retry(), underCapWorker.doWork())

        val atCapWorker = TestListenableWorkerBuilder<CameraRollBackfillWorker>(testContext)
            .setRunAttemptCount(CameraRollBackfillWorker.MAX_ENGINE_WAIT_ATTEMPTS)
            .build()
        assertEquals(ListenableWorker.Result.success(), atCapWorker.doWork())

        val prefs = testContext.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        assertEquals(BackfillState.WAITING.name, prefs.getString(BranchDamKeys.BACKFILL_STATE, null))
        assertEquals(
            BackfillWaitReason.ENGINE_NOT_READY.name,
            prefs.getString(BranchDamKeys.BACKFILL_WAIT_REASON, null),
        )
    }

    @Test
    fun budgetCoversSnapshotCountAndEnqueuesContinuation() = runBlocking {
        prepareRunningPrefs()
        var nowMs = 1_000L
        var continuationDelay: Long? = null
        CameraRollBackfillWorker.clockMsFn = { nowMs }
        CameraRollBackfillWorker.maxImageIdProvider = { 5L }
        CameraRollBackfillWorker.maxVideoIdProvider = { 0L }
        CameraRollBackfillWorker.totalCountProvider = { _, _, _, _, _ ->
            nowMs += CameraRollBackfillWorker.BACKGROUND_BUDGET_MS + 1L
            5
        }
        CameraRollBackfillWorker.enqueueContinuationFn = { _, delay, _ -> continuationDelay = delay }

        val result = buildWorker().doWork()
        assertEquals(ListenableWorker.Result.success(), result)
        assertEquals(0L, continuationDelay)
    }

    @Test
    fun schedulerEnqueuesUniqueWorkWithBatteryAndStorageConstraints() {
        // On Robolectric SDK 34, permission isn't granted by default unless shadowed; test via ShadowApplication.
        val app = ApplicationProvider.getApplicationContext<android.app.Application>()
        org.robolectric.Shadows.shadowOf(app).grantPermissions(Manifest.permission.ACCESS_MEDIA_LOCATION)

        val started = CameraRollBackfillScheduler.start(testContext, fromDateUnixSeconds = 1_700_000_000L)
        assertTrue(started)

        val infos = WorkManager.getInstance(testContext)
            .getWorkInfosForUniqueWork(CameraRollBackfillScheduler.UNIQUE_WORK_NAME)
            .get()
        assertEquals(1, infos.size)
        val info = infos.single()
        assertEquals(WorkInfo.State.ENQUEUED, info.state)
        assertTrue(info.constraints.requiresBatteryNotLow())
        assertTrue(info.constraints.requiresStorageNotLow())
    }

    @Test
    fun resumePreservesProgressAndEnqueuesContinuation() {
        val app = ApplicationProvider.getApplicationContext<android.app.Application>()
        org.robolectric.Shadows.shadowOf(app).grantPermissions(Manifest.permission.ACCESS_MEDIA_LOCATION)

        val prefs = testContext.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit()
            .putString(BranchDamKeys.BACKFILL_STATE, BackfillState.WAITING.name)
            .putString(BranchDamKeys.BACKFILL_WAIT_REASON, BackfillWaitReason.ENGINE_NOT_READY.name)
            .putLong(BranchDamKeys.BACKFILL_IMAGE_LAST_ID, 42L)
            .putLong(BranchDamKeys.BACKFILL_IMAGE_MAX_ID, 100L)
            .putLong(BranchDamKeys.BACKFILL_VIDEO_LAST_ID, 7L)
            .putLong(BranchDamKeys.BACKFILL_VIDEO_MAX_ID, 20L)
            .putInt(BranchDamKeys.BACKFILL_PROCESSED_COUNT, 49)
            .putInt(BranchDamKeys.BACKFILL_TOTAL_COUNT, 120)
            .commit()

        val resumed = CameraRollBackfillScheduler.resume(testContext)
        assertTrue(resumed)

        assertEquals(BackfillState.RUNNING.name, prefs.getString(BranchDamKeys.BACKFILL_STATE, null))
        assertEquals("", prefs.getString(BranchDamKeys.BACKFILL_WAIT_REASON, null))
        assertEquals(42L, prefs.getLong(BranchDamKeys.BACKFILL_IMAGE_LAST_ID, -1L))
        assertEquals(100L, prefs.getLong(BranchDamKeys.BACKFILL_IMAGE_MAX_ID, -1L))
        assertEquals(7L, prefs.getLong(BranchDamKeys.BACKFILL_VIDEO_LAST_ID, -1L))
        assertEquals(20L, prefs.getLong(BranchDamKeys.BACKFILL_VIDEO_MAX_ID, -1L))
        assertEquals(49, prefs.getInt(BranchDamKeys.BACKFILL_PROCESSED_COUNT, -1))

        val infos = WorkManager.getInstance(testContext)
            .getWorkInfosForUniqueWork(CameraRollBackfillScheduler.UNIQUE_WORK_NAME)
            .get()
        assertEquals(1, infos.size)
        assertEquals(WorkInfo.State.ENQUEUED, infos.single().state)
    }
}
