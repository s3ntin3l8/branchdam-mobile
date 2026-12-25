package com.branchdam.mobile

import org.robolectric.Shadows.shadowOf
import android.Manifest
import android.app.Application
import android.content.ContentProvider
import android.content.ContentResolver
import android.content.ContentValues
import android.content.Context
import android.content.ContextWrapper
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.net.Uri
import android.os.Bundle
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import androidx.test.core.app.ApplicationProvider
import androidx.work.Configuration
import androidx.work.ListenableWorker
import androidx.work.WorkManager
import androidx.work.testing.TestListenableWorkerBuilder
import androidx.work.testing.WorkManagerTestInitHelper
import com.branchdam.mobile.observer.MediaIntakeScanner
import com.branchdam.mobile.observer.MediaItem
import com.branchdam.mobile.observer.MediaScanner
import com.branchdam.mobile.observer.MediaStoreObserver
import com.branchdam.mobile.service.ImportConfirmationNotifier
import com.branchdam.mobile.service.SyncScheduler
import com.branchdam.mobile.service.SyncWorker
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.kotlin.any
import org.mockito.kotlin.argumentCaptor
import org.mockito.kotlin.isNull
import org.mockito.kotlin.mock
import org.mockito.kotlin.verify
import org.mockito.kotlin.whenever
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * Regression coverage for the MediaScanner changes in PR #130.
 *
 * The pre-PR shape of `queryMediaUri` interpolated the limit directly
 * into the `sortOrder` string (`... DESC LIMIT $limit`) and passed it
 * to the legacy `ContentResolver.query(uri, projection, selection,
 * selectionArgs, sortOrder)` overload. On Android 14+ that overload
 * is deprecated and the system rejects the unencoded token in the
 * sortOrder string with an `IllegalArgumentException` that surfaced
 * verbatim as the "invalid token limit" red error on Lineage Audit
 * and Gallery. The fix moved the limit into a `Bundle` via
 * `QUERY_ARG_LIMIT` and switched to the API 26+ `query(uri, projection,
 * bundle, cancellationSignal)` overload.
 *
 * Runs under `@RunWith(RobolectricTestRunner::class)` so `Bundle`,
 * `MediaStore.Images.Media.EXTERNAL_CONTENT_URI`, and the
 * `ContentResolver.QUERY_ARG_*` constants are real (not the
 * default-value stubs that the rest of the suite sees via
 * `testOptions.unitTests.isReturnDefaultValues = true`).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class MediaScannerTest {

    @Test
    fun testBuildQueryBundle_carriesAllQueryArgKeys() {
        val selection = "date_taken > ?"
        val selectionArgs = arrayOf("12345")
        val sortOrder = "date_taken DESC"
        val limit = 42

        val bundle = MediaScanner.buildQueryBundle(selection, selectionArgs, sortOrder, limit)

        assertEquals(
            "selection must be passed via QUERY_ARG_SQL_SELECTION",
            selection,
            bundle.getString(ContentResolver.QUERY_ARG_SQL_SELECTION),
        )
        assertArrayEquals(
            "selection args must be passed via QUERY_ARG_SQL_SELECTION_ARGS",
            selectionArgs,
            bundle.getStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS),
        )
        assertEquals(
            "sort order must NOT include the limit clause; the limit lives " +
                "in its own QUERY_ARG_LIMIT key",
            "date_taken DESC",
            bundle.getString(ContentResolver.QUERY_ARG_SQL_SORT_ORDER),
        )
        assertEquals(
            "limit must be passed via QUERY_ARG_LIMIT, not interpolated " +
                "into the sortOrder string",
            limit,
            bundle.getInt(ContentResolver.QUERY_ARG_LIMIT),
        )
    }

    @Test
    fun testBuildQueryBundle_sortOrderHasNoLimitClause() {
        val bundle = MediaScanner.buildQueryBundle(
            selection = "date_taken > ?",
            selectionArgs = arrayOf("0"),
            sortOrder = "date_taken DESC",
            limit = 100,
        )

        val sortOrder = bundle.getString(ContentResolver.QUERY_ARG_SQL_SORT_ORDER)
        assertNotNull("sort order key must be set", sortOrder)
        assertTrue(
            "sort order must not contain a LIMIT clause; the limit is " +
                "carried in QUERY_ARG_LIMIT. Got: $sortOrder",
            !sortOrder!!.contains("LIMIT", ignoreCase = true),
        )
    }

    @Test
    fun testQueryRecentImages_usesBundleOverload() {
        val resolver: ContentResolver = mock()
        val ctx: Context = mock()
        whenever(ctx.contentResolver).thenReturn(resolver)
        whenever(resolver.query(any<Uri>(), any(), any<Bundle>(), isNull())).thenReturn(null)

        MediaScanner.queryRecentImages(ctx, minDateTakenUnix = 100L, limit = 7)

        val captor = argumentCaptor<Bundle>()
        verify(resolver).query(any<Uri>(), any(), captor.capture(), isNull())
        val bundle = captor.firstValue
        assertEquals(
            "queryRecentImages must request exactly 7 rows",
            7,
            bundle.getInt(ContentResolver.QUERY_ARG_LIMIT),
        )
        assertEquals(
            "queryRecentImages must filter by the 100 lower bound",
            "100",
            bundle.getStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS)?.get(0),
        )
        assertTrue(
            "undated rows must not be excluded by a DATE_TAKEN > ? clause",
            bundle.getString(ContentResolver.QUERY_ARG_SQL_SELECTION)!!.contains("COALESCE(NULLIF"),
        )
        assertTrue(
            "must sort by DATE_TAKEN, falling back to DATE_ADDED",
            bundle.getString(ContentResolver.QUERY_ARG_SQL_SORT_ORDER)!!.startsWith("COALESCE(NULLIF"),
        )
    }

    private fun capturedProjection(query: (Context) -> Unit): List<String> {
        val resolver: ContentResolver = mock()
        val ctx: Context = mock()
        whenever(ctx.contentResolver).thenReturn(resolver)
        whenever(resolver.query(any<Uri>(), any(), any<Bundle>(), isNull())).thenReturn(null)
        query(ctx)
        val captor = argumentCaptor<Array<String>>()
        verify(resolver).query(any<Uri>(), captor.capture(), any<Bundle>(), isNull())
        return captor.firstValue.toList()
    }

    @Test
    fun testRecentQueriesProjectIsFavoriteOnSdk30Plus() {
        assertTrue(
            capturedProjection { MediaScanner.queryRecentImages(it) }
                .contains(MediaStore.MediaColumns.IS_FAVORITE),
        )
        assertTrue(
            capturedProjection { MediaScanner.queryRecentVideos(it) }
                .contains(MediaStore.MediaColumns.IS_FAVORITE),
        )
    }

    @Test
    @Config(sdk = [29])
    fun testRecentQueriesDoNotProjectIsFavoriteBelowSdk30() {
        assertFalse(
            capturedProjection { MediaScanner.queryRecentImages(it) }
                .contains(MediaStore.MediaColumns.IS_FAVORITE),
        )
        assertFalse(
            capturedProjection { MediaScanner.queryRecentVideos(it) }
                .contains(MediaStore.MediaColumns.IS_FAVORITE),
        )
    }

    @Test
    fun testQueryRecentVideos_usesBundleOverload() {
        val resolver: ContentResolver = mock()
        val ctx: Context = mock()
        whenever(ctx.contentResolver).thenReturn(resolver)
        whenever(resolver.query(any<Uri>(), any(), any<Bundle>(), isNull())).thenReturn(null)

        MediaScanner.queryRecentVideos(ctx, minDateTakenUnix = 0L, limit = 25)

        val captor = argumentCaptor<Bundle>()
        verify(resolver).query(any<Uri>(), any(), captor.capture(), isNull())
        val bundle = captor.firstValue
        assertEquals(
            "queryRecentVideos must request exactly 25 rows",
            25,
            bundle.getInt(ContentResolver.QUERY_ARG_LIMIT),
        )
    }

    @Test
    fun testQueryRecentImages_returnsEmptyListOnSecurityException() {
        // Cold-launch race: the ViewModel's `init` fires the query
        // before the user has tapped "Allow" on the permission dialog.
        // The pre-PR shape surfaced this as a red "Failed to load media"
        // error. The fix catches SecurityException and returns an empty
        // list so the UI shows the empty-state affordance and the user
        // can refresh once the permission is granted.
        val resolver: ContentResolver = mock()
        val ctx: Context = mock()
        whenever(ctx.contentResolver).thenReturn(resolver)
        whenever(resolver.query(any<Uri>(), any(), any<Bundle>(), isNull()))
            .thenThrow(SecurityException("READ_MEDIA_IMAGES denied"))

        val items = MediaScanner.queryRecentImages(ctx)
        assertEquals(
            "SecurityException must be swallowed and an empty list returned",
            emptyList<MediaItem>(),
            items,
        )
    }

    @Test
    fun testQueryRecentVideos_returnsEmptyListOnSecurityException() {
        val resolver: ContentResolver = mock()
        val ctx: Context = mock()
        whenever(ctx.contentResolver).thenReturn(resolver)
        whenever(resolver.query(any<Uri>(), any(), any<Bundle>(), isNull()))
            .thenThrow(SecurityException("READ_MEDIA_VIDEO denied"))

        val items = MediaScanner.queryRecentVideos(ctx)
        assertEquals(
            "SecurityException must be swallowed and an empty list returned",
            emptyList<MediaItem>(),
            items,
        )
    }
}

/**
 * In-memory SQLite-backed fake MediaStore ContentProvider so [MediaScanner]
 * queries execute real SQL selection, selectionArgs, sortOrder, and limit
 * against [MediaIntakeScanner].
 */
class FakeMediaStoreProvider : ContentProvider() {
    private lateinit var db: SQLiteDatabase

    override fun onCreate(): Boolean {
        db = SQLiteDatabase.create(null)
        db.execSQL(
            """
            CREATE TABLE media (
                _id INTEGER PRIMARY KEY,
                _display_name TEXT,
                _data TEXT,
                mime_type TEXT,
                _size INTEGER,
                datetaken INTEGER,
                date_added INTEGER,
                date_modified INTEGER,
                bucket_display_name TEXT,
                orientation INTEGER,
                is_favorite INTEGER NOT NULL DEFAULT 0,
                duration INTEGER NOT NULL DEFAULT 0,
                is_video INTEGER NOT NULL DEFAULT 0
            )
            """.trimIndent(),
        )
        return true
    }

    fun insertImage(
        id: Long,
        displayName: String = "IMG_$id.jpg",
        filePath: String = "/storage/emulated/0/DCIM/Camera/$displayName",
        mimeType: String = "image/jpeg",
        sizeBytes: Long = 1_024L,
        dateTakenMillis: Long? = 0L,
        dateAddedUnix: Long = 0L,
        bucket: String = "Camera",
        orientation: Int = 0,
        isFavorite: Boolean = false,
    ) {
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns._ID, id)
            put(MediaStore.MediaColumns.DISPLAY_NAME, displayName)
            put(MediaStore.MediaColumns.DATA, filePath)
            put(MediaStore.MediaColumns.MIME_TYPE, mimeType)
            put(MediaStore.MediaColumns.SIZE, sizeBytes)
            if (dateTakenMillis == null) putNull(MediaStore.MediaColumns.DATE_TAKEN)
            else put(MediaStore.MediaColumns.DATE_TAKEN, dateTakenMillis)
            put(MediaStore.MediaColumns.DATE_ADDED, dateAddedUnix)
            put(MediaStore.MediaColumns.BUCKET_DISPLAY_NAME, bucket)
            put(MediaStore.Images.Media.ORIENTATION, orientation)
            put(MediaStore.MediaColumns.IS_FAVORITE, if (isFavorite) 1 else 0)
            put("is_video", 0)
        }
        db.insertOrThrow("media", null, values)
    }

    fun insertVideo(
        id: Long,
        displayName: String = "VID_$id.mp4",
        filePath: String = "/storage/emulated/0/DCIM/Camera/$displayName",
        mimeType: String = "video/mp4",
        sizeBytes: Long = 2_048L,
        dateTakenMillis: Long = 0L,
        dateAddedUnix: Long = 0L,
        bucket: String = "Camera",
    ) {
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns._ID, id)
            put(MediaStore.MediaColumns.DISPLAY_NAME, displayName)
            put(MediaStore.MediaColumns.DATA, filePath)
            put(MediaStore.MediaColumns.MIME_TYPE, mimeType)
            put(MediaStore.MediaColumns.SIZE, sizeBytes)
            put(MediaStore.MediaColumns.DATE_TAKEN, dateTakenMillis)
            put(MediaStore.MediaColumns.DATE_ADDED, dateAddedUnix)
            put(MediaStore.MediaColumns.BUCKET_DISPLAY_NAME, bucket)
            put("is_video", 1)
        }
        db.insertOrThrow("media", null, values)
    }

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        queryArgs: Bundle?,
        cancellationSignal: CancellationSignal?,
    ): Cursor {
        val isVideo = if (uri.toString().contains("/video/")) 1 else 0
        val rawSelection = queryArgs?.getString(ContentResolver.QUERY_ARG_SQL_SELECTION)
        val selectionArgs = queryArgs?.getStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS)
        val sortOrder = queryArgs?.getString(ContentResolver.QUERY_ARG_SQL_SORT_ORDER)
        val limit = queryArgs?.getInt(ContentResolver.QUERY_ARG_LIMIT, 0)?.takeIf { it > 0 }?.toString()
        val combinedSelection = if (rawSelection.isNullOrBlank()) {
            "is_video = $isVideo"
        } else {
            "is_video = $isVideo AND ($rawSelection)"
        }
        return db.query("media", projection, combinedSelection, selectionArgs, null, null, sortOrder, limit)
    }

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?,
    ): Cursor = db.query("media", projection, selection, selectionArgs, null, null, sortOrder)

    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = 0

    override fun shutdown() {
        if (::db.isInitialized && db.isOpen) db.close()
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class MediaScannerRecentQueryTest {

    private lateinit var provider: FakeMediaStoreProvider

    @Before
    fun setUp() {
        provider = Robolectric.setupContentProvider(FakeMediaStoreProvider::class.java, MediaStore.AUTHORITY)
    }

    @After
    fun tearDown() {
        provider.shutdown()
    }

    @Test
    fun undatedImagesAreReturnedAndOrderedByDateAddedAmongDatedRows() {
        // Effective dates (ms): 1 = 5_000_000, 2 = 9_000_000 (undated, NULL),
        // 3 = 7_000_000 (undated, 0), 4 = 1_000_000.
        provider.insertImage(id = 1L, dateTakenMillis = 5_000_000L, dateAddedUnix = 9_999L)
        provider.insertImage(id = 2L, dateTakenMillis = null, dateAddedUnix = 9_000L)
        provider.insertImage(id = 3L, dateTakenMillis = 0L, dateAddedUnix = 7_000L)
        provider.insertImage(id = 4L, dateTakenMillis = 1_000_000L, dateAddedUnix = 100L)

        val items = MediaScanner.queryRecentImages(ApplicationProvider.getApplicationContext(), limit = 0)

        assertEquals(listOf(2L, 3L, 1L, 4L), items.map { it.id })
        val byId = items.associateBy { it.id }
        assertEquals(9_000L, byId.getValue(2L).dateAddedUnix)
        assertEquals(9_000_000L, byId.getValue(2L).sortDateMillis)
        assertEquals(0L, byId.getValue(3L).dateTakenMillis)
        assertEquals(5_000_000L, byId.getValue(1L).sortDateMillis)
    }

    @Test
    fun undatedVideosAreReturned() {
        provider.insertVideo(id = 10L, dateTakenMillis = 0L, dateAddedUnix = 50L)
        provider.insertVideo(id = 11L, dateTakenMillis = 80_000L, dateAddedUnix = 1L)

        val items = MediaScanner.queryRecentVideos(ApplicationProvider.getApplicationContext(), limit = 0)

        assertEquals(listOf(11L, 10L), items.map { it.id })
        assertEquals(50L, items.last().dateAddedUnix)
    }

    @Test
    fun minDateTakenStillFiltersAndLimitStillCaps() {
        provider.insertImage(id = 1L, dateTakenMillis = 500L, dateAddedUnix = 1L)
        provider.insertImage(id = 2L, dateTakenMillis = 5_000L, dateAddedUnix = 1L)
        provider.insertImage(id = 3L, dateTakenMillis = 6_000L, dateAddedUnix = 1L)
        val ctx = ApplicationProvider.getApplicationContext<Context>()

        assertEquals(listOf(3L, 2L), MediaScanner.queryRecentImages(ctx, minDateTakenUnix = 1_000L).map { it.id })
        assertEquals(listOf(3L), MediaScanner.queryRecentImages(ctx, limit = 1).map { it.id })
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class MediaIntakeCatchUpTest {

    private lateinit var app: Application
    private lateinit var context: Context
    private lateinit var provider: FakeMediaStoreProvider
    private val enqueuedIds = mutableListOf<Long>()
    private val originalSyncBatchFn = SyncWorker.syncBatchFn
    private val originalPendingCountFn = SyncWorker.pendingCountFn
    private val originalPeriodicScanFn = SyncWorker.periodicCatchUpScanFn
    private val originalClockFn = MediaIntakeScanner.clockSecondsFn

    @Before
    fun setUp() {
        app = ApplicationProvider.getApplicationContext()
        WorkManagerTestInitHelper.initializeTestWorkManager(app, Configuration.Builder().build())
        EngineHolder.mockMediaStatusMap.clear()
        EngineHolder.mockPendingImports.clear()
        enqueuedIds.clear()

        provider = Robolectric.setupContentProvider(FakeMediaStoreProvider::class.java, MediaStore.AUTHORITY)
        context = object : ContextWrapper(app) {
            override fun getSharedPreferences(name: String, mode: Int) =
                super.getSharedPreferences("catchup-test-$name", mode)
        }
        context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE).edit().clear().commit()
        ImportConfirmationNotifier.setAutoImportEnabled(context, true)
        MediaIntakeScanner.clockSecondsFn = { 1_000_000L }
        shadowOf(app).grantPermissions(Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VIDEO)
    }

    @After
    fun tearDown() {
        provider.shutdown()
        EngineHolder.mockMediaStatusMap.clear()
        EngineHolder.mockPendingImports.clear()
        SyncWorker.syncBatchFn = originalSyncBatchFn
        SyncWorker.pendingCountFn = originalPendingCountFn
        SyncWorker.periodicCatchUpScanFn = originalPeriodicScanFn
        MediaIntakeScanner.clockSecondsFn = originalClockFn
    }

    private fun recordEnqueue(item: MediaItem): Long {
        enqueuedIds += item.id
        EngineHolder.mockMediaStatusMap[item.contentUri] = "PENDING"
        return item.id
    }

    @Test
    fun undatedItemIsPickedUp() = runBlocking {
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, 1_000_000L).commit()

        provider.insertImage(id = 1L, dateTakenMillis = 0L, dateAddedUnix = 1_000_010L)

        MediaIntakeScanner.scanCatchUp(context, triggerSync = false, enqueue = ::recordEnqueue)

        assertEquals(listOf(1L), enqueuedIds)
        assertEquals(1_000_010L, prefs.getLong(BranchDamKeys.OBSERVER_IMAGES_ADDED_CURSOR, 0L))
    }

    @Test
    fun restoredOldPhotoIsPickedUpWithOriginalCaptureTime() = runBlocking {
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, 1_000_000L).commit()

        provider.insertImage(id = 2L, dateTakenMillis = 50_000L * 1000L, dateAddedUnix = 1_000_020L)

        val capturedTimes = mutableListOf<Long>()
        MediaIntakeScanner.scanCatchUp(
            context,
            triggerSync = false,
            enqueue = { item ->
                capturedTimes += item.dateTakenUnix
                recordEnqueue(item)
            },
        )

        assertEquals(listOf(2L), enqueuedIds)
        assertEquals(listOf(50_000L), capturedTimes)
    }

    @Test
    fun undatedItemInUnselectedFolderIsNotPickedUp() = runBlocking {
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, 1_000_000L).commit()

        provider.insertImage(id = 3L, dateTakenMillis = 0L, dateAddedUnix = 1_000_030L, bucket = "Download")

        MediaIntakeScanner.scanCatchUp(context, triggerSync = false, enqueue = ::recordEnqueue)

        assertTrue(enqueuedIds.isEmpty())
        assertTrue(ImportConfirmationNotifier.getPendingItems().isEmpty())
        assertFalse(EngineHolder.isImportSuppressed("content://media/external/images/media/3"))
    }

    @Test
    fun missedPhotoIsPickedUpByAppStartAndPeriodicSyncWorker() = runBlocking {
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, 1_000_000L).commit()
        ImportConfirmationNotifier.setAutoImportEnabled(context, false)

        // 1. Photo added while no observer existed -> picked up on register() (app start).
        provider.insertImage(id = 4L, dateTakenMillis = 0L, dateAddedUnix = 1_000_010L)
        val observer = MediaStoreObserver(context, Handler(Looper.getMainLooper()))
        observer.register()
        try {
            val deadline = System.currentTimeMillis() + 5_000L
            while (ImportConfirmationNotifier.getPendingItems().isEmpty() && System.currentTimeMillis() < deadline) {
                Thread.sleep(25)
            }
            assertEquals(
                listOf("content://media/external/images/media/4"),
                ImportConfirmationNotifier.getPendingItems().map { it.localId },
            )
        } finally {
            observer.unregister()
        }

        // 2. Another photo added while no observer exists -> picked up by periodic SyncWorker before upload.
        provider.insertImage(id = 5L, dateTakenMillis = 0L, dateAddedUnix = 1_000_020L)
        val events = mutableListOf<String>()
        SyncWorker.periodicCatchUpScanFn = {
            events += "scan"
            MediaIntakeScanner.scanOnePass(context, triggerSync = false)
        }
        SyncWorker.syncBatchFn = { _, _ ->
            events += "upload"
            com.branchdam.mobile.SyncBatchOutcome.Success(0, 0)
        }
        SyncWorker.pendingCountFn = { 0L }

        val worker = TestListenableWorkerBuilder<SyncWorker>(app)
            .setTags(listOf(SyncScheduler.PERIODIC_WORK_TAG))
            .setForegroundUpdater { _, _, _ ->
                androidx.concurrent.futures.CallbackToFutureAdapter.getFuture { it.set(null) }
            }
            .build()
        val workerResult = worker.doWork()
        assertEquals(ListenableWorker.Result.success(), workerResult)
        assertEquals(listOf("scan", "upload"), events)
        assertEquals(
            listOf(
                "content://media/external/images/media/4",
                "content://media/external/images/media/5",
            ),
            ImportConfirmationNotifier.getPendingItems().map { it.localId },
        )
        val immediateWork = WorkManager.getInstance(app).getWorkInfosForUniqueWork(SyncScheduler.IMMEDIATE_WORK_TAG).get()
        assertTrue("periodic SyncWorker scan must not call triggerImmediateSync", immediateWork.isEmpty())
    }

    @Test
    fun periodicSyncWorkerContinuesUploadWhenScanThrows() = runBlocking {
        SyncWorker.periodicCatchUpScanFn = { throw IllegalStateException("scan boom") }
        var batchCalls = 0
        SyncWorker.syncBatchFn = { _, _ ->
            if (batchCalls++ == 0) com.branchdam.mobile.SyncBatchOutcome.Success(1, 0)
            else com.branchdam.mobile.SyncBatchOutcome.Success(0, 0)
        }
        SyncWorker.pendingCountFn = { 0L }

        val worker = TestListenableWorkerBuilder<SyncWorker>(app)
            .setTags(listOf(SyncScheduler.PERIODIC_WORK_TAG))
            .setForegroundUpdater { _, _, _ ->
                androidx.concurrent.futures.CallbackToFutureAdapter.getFuture { it.set(null) }
            }
            .build()
        val result = worker.doWork()
        assertEquals(ListenableWorker.Result.success(), result)
    }

    @Test
    fun latePublishedItemInside24hIsPickedUpAndSecondPassRecordsNothingNew() = runBlocking {
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, 1_000_000L).commit()
        ImportConfirmationNotifier.setAutoImportEnabled(context, false)

        provider.insertVideo(id = 6L, dateTakenMillis = 0L, dateAddedUnix = 990_000L)

        val firstPass = MediaIntakeScanner.scanCatchUp(context, triggerSync = false)
        assertEquals(1, firstPass.stagedCount)
        assertEquals(1, ImportConfirmationNotifier.getPendingItems().size)

        val secondPass = MediaIntakeScanner.scanCatchUp(context, triggerSync = false)
        assertEquals(0, secondPass.stagedCount)
        assertEquals(0, secondPass.enqueuedCount)
        assertEquals(1, ImportConfirmationNotifier.getPendingItems().size)
    }

    @Test
    fun upgradeFromOldCursorClampsToNowAndRestagesNothingAlreadyQueued() = runBlocking {
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        // Old cursor ahead of clock (bad EXIF DATE_TAKEN)
        prefs.edit().putLong(BranchDamKeys.OBSERVER_LAST_SCANNED_TIMESTAMP, 1_500_000L).commit()

        val alreadyQueuedUri = "content://media/external/images/media/7"
        EngineHolder.mockMediaStatusMap[alreadyQueuedUri] = "PENDING"
        provider.insertImage(id = 7L, dateTakenMillis = 999_000L * 1000L, dateAddedUnix = 999_000L)
        provider.insertImage(id = 8L, dateTakenMillis = 0L, dateAddedUnix = 1_000_010L)

        MediaIntakeScanner.scanCatchUp(context, triggerSync = false, enqueue = ::recordEnqueue)

        assertEquals(listOf(8L), enqueuedIds)
        assertEquals(1_000_010L, prefs.getLong(BranchDamKeys.OBSERVER_IMAGES_ADDED_CURSOR, 0L))
    }

    @Test
    fun savedServerAssetCopyIsKnownToTheIntakeAndStagesNothing() = runBlocking {
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, 1_000_000L).commit()

        // The row "Save to phone" published; the core reports it COMPLETED once
        // BindingRecordDownloadedMedia ran, so the intake must treat it as known.
        val savedUri = "content://media/external/images/media/20"
        EngineHolder.mockMediaStatusMap[savedUri] = "COMPLETED"
        provider.insertImage(
            id = 20L,
            dateTakenMillis = 0L,
            dateAddedUnix = 1_000_010L,
        )
        // Control: an unknown row in the same pass is still picked up.
        provider.insertImage(id = 21L, dateTakenMillis = 0L, dateAddedUnix = 1_000_020L)

        val result = MediaIntakeScanner.scanCatchUp(context, triggerSync = false, enqueue = ::recordEnqueue)

        assertEquals(listOf(21L), enqueuedIds)
        assertEquals(0, result.stagedCount)
        assertTrue(ImportConfirmationNotifier.getPendingItems().isEmpty())
    }

    @Test
    fun catchUpLargerThanOnePassCompletesOverSeveralPassesWithoutSkipping() = runBlocking {
        MediaIntakeScanner.clockSecondsFn = { 2_000_000L }
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, 1_000_000L).commit()

        for (i in 1L..250L) {
            provider.insertImage(id = i, dateTakenMillis = 0L, dateAddedUnix = 1_000_000L + i)
        }

        MediaIntakeScanner.scanCatchUp(context, triggerSync = false, enqueue = ::recordEnqueue)

        assertEquals((1L..250L).toList(), enqueuedIds)
        assertEquals(1_000_250L, prefs.getLong(BranchDamKeys.OBSERVER_IMAGES_ADDED_CURSOR, 0L))
    }

    @Test
    fun catchUpExceedingQueryPageLimitInOne24hWindowCompletesWithoutStalling() = runBlocking {
        MediaIntakeScanner.clockSecondsFn = { 2_000_000L }
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, 1_000_000L).commit()

        val total = MediaIntakeScanner.DEFAULT_QUERY_LIMIT + 250
        for (i in 1L..total.toLong()) {
            provider.insertImage(id = i, dateTakenMillis = 0L, dateAddedUnix = 1_000_000L + i)
        }

        MediaIntakeScanner.scanCatchUp(context, triggerSync = false, enqueue = ::recordEnqueue)

        assertEquals((1L..total.toLong()).toList(), enqueuedIds)
        assertEquals(1_000_000L + total, prefs.getLong(BranchDamKeys.OBSERVER_IMAGES_ADDED_CURSOR, 0L))
    }

    @Test
    fun explicitlyEnabledFolderAdmitsUndatedAndOldDateTakenMedia() = runBlocking {
        MediaIntakeScanner.clockSecondsFn = { 2_000_000L }
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        val enabledAtMillis = 1_000_000_000L
        prefs.edit()
            .putString(BranchDamKeys.BACKUP_FOLDERS, """{"Download":$enabledAtMillis}""")
            .putLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, 1_000_000L)
            .commit()

        provider.insertImage(
            id = 10L,
            dateTakenMillis = 0L,
            dateAddedUnix = 1_000_010L,
            bucket = "Download",
        )
        provider.insertImage(
            id = 11L,
            dateTakenMillis = 500_000_000L,
            dateAddedUnix = 1_000_020L,
            bucket = "Download",
        )
        provider.insertImage(
            id = 12L,
            dateTakenMillis = 0L,
            dateAddedUnix = 1_000_030L,
            bucket = "Pictures",
        )

        MediaIntakeScanner.scanCatchUp(context, triggerSync = false, enqueue = ::recordEnqueue)

        assertEquals(listOf(10L, 11L), enqueuedIds)
        assertEquals(1_000_030L, prefs.getLong(BranchDamKeys.OBSERVER_IMAGES_ADDED_CURSOR, 0L))
    }

    @Test
    fun readCursorClampsStoredAddedCursorToNow() {
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, 5_000_000L).commit()

        assertEquals(1_000_000L, MediaIntakeScanner.readCursor(prefs, BranchDamKeys.OBSERVER_IMAGES_ADDED_CURSOR, nowSeconds = 1_000_000L))
    }
}
