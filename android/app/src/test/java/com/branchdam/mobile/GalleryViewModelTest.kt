import android.content.ContentResolver
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.IntentSender
import android.net.Uri
import androidx.arch.core.executor.testing.InstantTaskExecutorRule
import androidx.test.core.app.ApplicationProvider
import androidx.work.Configuration
import androidx.work.testing.WorkManagerTestInitHelper
import com.branchdam.mobile.BranchDamKeys
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.FakeMediaStoreProvider
import com.branchdam.mobile.observer.MediaItem
import com.branchdam.mobile.observer.UploadStaging
import com.branchdam.mobile.triage.MediaStoreDeleter
import com.branchdam.mobile.ui.gallery.CollectionsState
import com.branchdam.mobile.ui.gallery.GalleryBackupStatus
import com.branchdam.mobile.ui.gallery.SelectedCollection
import com.branchdam.mobile.ui.gallery.ServerCollection
import com.branchdam.mobile.ui.gallery.formatCollectionDates
import com.branchdam.mobile.ui.gallery.parseServerCollections
import com.branchdam.mobile.ui.gallery.GalleryDateRange
import com.branchdam.mobile.ui.gallery.formatDateRange
import com.branchdam.mobile.ui.gallery.GalleryItem
import com.branchdam.mobile.ui.gallery.GalleryMediaType
import com.branchdam.mobile.ui.gallery.GalleryViewModel
import com.branchdam.mobile.ui.gallery.formatDateTaken
import com.branchdam.mobile.ui.gallery.formatFileSize
import com.branchdam.mobile.service.SyncScheduler
import com.branchdam.mobile.ui.gallery.UploadBatchProgress
import com.branchdam.mobile.ui.settings.GalleryFolderPrefs
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.kotlin.anyOrNull
import org.mockito.kotlin.eq
import org.mockito.kotlin.mock
import org.mockito.kotlin.whenever
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class GalleryViewModelTest {

    @get:Rule
    val instantTaskExecutorRule = InstantTaskExecutorRule()

    private val testDispatcher = StandardTestDispatcher()

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
        GalleryViewModel.ioDispatcher = testDispatcher
        GalleryViewModel.defaultDispatcher = testDispatcher

        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        val config = Configuration.Builder()
            .setMinimumLoggingLevel(android.util.Log.DEBUG)
            .build()
        WorkManagerTestInitHelper.initializeTestWorkManager(context, config)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
        GalleryViewModel.ioDispatcher = Dispatchers.IO
        GalleryViewModel.defaultDispatcher = Dispatchers.Default
        GalleryViewModel.deleterFactory = { MediaStoreDeleter.forContext(it) }
        GalleryViewModel.enqueueMedia = EngineHolder::enqueueMedia
        GalleryViewModel.requestReupload = EngineHolder::requestReupload
        GalleryViewModel.enqueueLineageEvent = EngineHolder::enqueueLineageEvent
        GalleryViewModel.mediaStatusProvider = EngineHolder::getMediaStatus
        GalleryViewModel.isDownloadedCopy = EngineHolder::isDownloadedCopy
        GalleryViewModel.enqueueDeleteEvent = EngineHolder::enqueueDeleteEvent
        GalleryViewModel.forgetDownloadedMedia = EngineHolder::forgetDownloadedMedia
        GalleryViewModel.appScope = null
        GalleryViewModel.triggerImmediateSync = SyncScheduler::triggerImmediateSync
        GalleryViewModel.enqueueItemSuspending = null
        EngineHolder.mockMediaStatusMap.clear()
    }

    private fun galleryItem(id: Long) = GalleryItem(
        primaryMediaItem = MediaItem(
            id = id, contentUri = "content://images/$id",
            filePath = "/sdcard/DCIM/PXL_$id.jpg", displayName = "PXL_$id.jpg",
            mimeType = "image/jpeg", sizeBytes = 1000L,
            dateTakenUnix = 1000L, isRaw = false
        )
    )

    private fun contextDeleting(vararg ids: Long): Context {
        val resolver = mock<ContentResolver>()
        for (id in ids) {
            whenever(resolver.delete(eq(Uri.parse("content://images/$id")), anyOrNull(), anyOrNull())).thenReturn(1)
        }
        val ctx = mock<Context>()
        whenever(ctx.contentResolver).thenReturn(resolver)
        return ctx
    }

    @Test
    fun deletingASavedServerCopyQueuesNoNodeDelete() = runTest(testDispatcher) {
        GalleryViewModel.deleterFactory = { ctx -> MediaStoreDeleter.forContext(ctx, sdkInt = 28) }
        val saved = galleryItem(10L)
        val plain = galleryItem(20L)
        val unknown = galleryItem(30L)
        val queued = mutableListOf<String>()
        val forgotten = mutableListOf<String>()
        GalleryViewModel.forgetDownloadedMedia = { forgotten += it }
        GalleryViewModel.isDownloadedCopy = { uri ->
            when (uri) {
                "content://images/10" -> true
                "content://images/30" -> throw IllegalStateException("engine not initialized")
                else -> false
            }
        }
        GalleryViewModel.enqueueDeleteEvent = { uri, _ -> queued += uri; "event-id" }
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        var deleted: Boolean? = null
        for (item in listOf(saved, plain, unknown)) {
            viewModel.deleteItem(contextDeleting(10L, 20L, 30L), item, alsoOnServer = false) { deleted = it }
            advanceUntilIdle()
            assertEquals(true, deleted)
        }

        // The saved copy and the copy whose check could not answer keep
        // the server master; only the ordinary camera-roll item is queued.
        assertEquals(listOf("content://images/20"), queued)
        // The deleted saved copy's row is dropped; nothing else is.
        assertEquals(listOf("content://images/10"), forgotten)
    }

    @Test
    fun inAppDeleteSendsTheScopeOfTheChosenButton() = runTest(testDispatcher) {
        GalleryViewModel.deleterFactory = { ctx -> MediaStoreDeleter.forContext(ctx, sdkInt = 28) }
        GalleryViewModel.isDownloadedCopy = { false }
        val sent = mutableListOf<Pair<String, String>>()
        GalleryViewModel.enqueueDeleteEvent = { uri, scope -> sent += uri to scope; "event-id" }
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        // "Delete from phone only"
        viewModel.deleteItem(contextDeleting(10L, 20L), galleryItem(10L), alsoOnServer = false) {}
        advanceUntilIdle()
        // "Also move to server trash"
        viewModel.deleteItem(contextDeleting(10L, 20L), galleryItem(20L), alsoOnServer = true) {}
        advanceUntilIdle()

        assertEquals(
            listOf("content://images/10" to "here", "content://images/20" to "everywhere"),
            sent,
        )
    }

    @Test
    fun bannerActionsEnqueueTheChosenScopeAndClearThePendingList() = runTest(testDispatcher) {
        val app = ApplicationProvider.getApplicationContext<android.app.Application>()
        val store = com.branchdam.mobile.triage.PendingServerTrashStore(
            app.getSharedPreferences(com.branchdam.mobile.BranchDamKeys.PREFS_NAME, android.content.Context.MODE_PRIVATE),
        )
        store.removeAll(store.items().map { it.contentUri })
        store.addAll(
            listOf(
                com.branchdam.mobile.triage.PendingServerTrash("content://images/1", "1.jpg"),
                com.branchdam.mobile.triage.PendingServerTrash("content://images/2", "2.jpg"),
                com.branchdam.mobile.triage.PendingServerTrash("content://images/3", "3.jpg"),
            ),
        )
        val sent = mutableListOf<Pair<String, String>>()
        GalleryViewModel.enqueueDeleteEvent = { uri, scope -> sent += uri to scope; if (uri.endsWith("/3")) "" else "event-id" }
        val viewModel = GalleryViewModel(app)
        advanceUntilIdle()
        assertEquals(3, viewModel.pendingServerTrash.value.size)

        // Trash on server (item 1) and Keep on server (items 2 and 3).
        viewModel.answerPendingServerTrash(app, setOf("content://images/1"), alsoOnServer = true)
        advanceUntilIdle()
        viewModel.answerPendingServerTrash(app, setOf("content://images/2", "content://images/3"), alsoOnServer = false)
        advanceUntilIdle()

        assertEquals(
            listOf(
                "content://images/1" to "everywhere",
                "content://images/2" to "here",
                "content://images/3" to "here",
            ),
            sent,
        )
        // Item 3's event could not be recorded (engine not open): it stays pending.
        assertEquals(listOf("content://images/3"), viewModel.pendingServerTrash.value.map { it.contentUri })
        store.removeAll(store.items().map { it.contentUri })
    }

    @Test
    fun countSavedCopiesCountsACheckThatCannotAnswerAsSaved() = runTest(testDispatcher) {
        GalleryViewModel.isDownloadedCopy = { uri ->
            when (uri) {
                "content://images/10" -> true
                "content://images/30" -> throw IllegalStateException("engine not initialized")
                else -> false
            }
        }
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        assertEquals(0, viewModel.countSavedCopies(listOf(galleryItem(20L))))
        assertEquals(1, viewModel.countSavedCopies(listOf(galleryItem(10L), galleryItem(20L))))
        assertEquals(2, viewModel.countSavedCopies(listOf(galleryItem(10L), galleryItem(20L), galleryItem(30L))))
    }

    @Test
    fun testSelectionStateAndToggle() {
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())

        assertTrue("Initially selectedItemIds should be empty", viewModel.selectedItemIds.value.isEmpty())

        viewModel.toggleSelection(101L)
        assertTrue("Item 101 should be selected", viewModel.selectedItemIds.value.contains(101L))
        assertEquals(1, viewModel.selectedItemIds.value.size)

        viewModel.toggleSelection(102L)
        assertTrue("Item 102 should be selected", viewModel.selectedItemIds.value.contains(102L))
        assertEquals(2, viewModel.selectedItemIds.value.size)

        viewModel.toggleSelection(101L)
        assertFalse("Item 101 should be unselected", viewModel.selectedItemIds.value.contains(101L))
        assertEquals(1, viewModel.selectedItemIds.value.size)

        viewModel.clearSelection()
        assertTrue("Selection should be cleared", viewModel.selectedItemIds.value.isEmpty())
    }

    @Test
    fun toggleSectionCompletesOrClearsOnlyItsSelectableItems() {
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        val offloaded = galleryItem(3L).copy(isOffloaded = true)
        val section = listOf(galleryItem(1L), galleryItem(2L), offloaded)
        viewModel.toggleSelection(4L)

        viewModel.toggleSection(section)
        assertEquals(setOf(1L, 2L, 4L), viewModel.selectedItemIds.value)

        viewModel.toggleSection(section)
        assertEquals(setOf(4L), viewModel.selectedItemIds.value)

        viewModel.toggleSelection(2L)
        viewModel.toggleSection(section)
        assertEquals(setOf(1L, 2L, 4L), viewModel.selectedItemIds.value)

        viewModel.toggleSection(listOf(offloaded))
        assertEquals(setOf(1L, 2L, 4L), viewModel.selectedItemIds.value)
    }

    @Test
    fun testGetItemById() {
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        val localMedia = MediaItem(
            id = 50L, contentUri = "content://images/50",
            filePath = "/sdcard/DCIM/PXL_050.jpg", displayName = "PXL_050.jpg",
            mimeType = "image/jpeg", sizeBytes = 4_000_000L,
            dateTakenUnix = 1724000000L, isRaw = false,
        )
        val item = GalleryItem(primaryMediaItem = localMedia, lineageStatus = "Unpaired", isOffloaded = false)
        viewModel.setItemsForTesting(listOf(item))

        val result = viewModel.getItemById(50L)
        assertNotNull("Item 50 should be retrieved", result)
        assertEquals("PXL_050.jpg", result?.mediaItem?.displayName)

        assertNull("Lookup for non-existent ID should return null", viewModel.getItemById(999L))
    }

    @Test
    fun testSelectAll_excludesOffloadedItems() = runTest(testDispatcher) {
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        val localItem = GalleryItem(
            primaryMediaItem = MediaItem(
                id = 101L, contentUri = "content://images/101",
                filePath = "/sdcard/DCIM/PXL_101.jpg", displayName = "PXL_101.jpg",
                mimeType = "image/jpeg", sizeBytes = 1000L,
                dateTakenUnix = 1724000000L, isRaw = false
            ),
            lineageStatus = "Unpaired",
            isOffloaded = false
        )
        val offloadedItem = GalleryItem(
            primaryMediaItem = MediaItem(
                id = 102L, contentUri = "content://images/102",
                filePath = "/sdcard/DCIM/PXL_102.jpg", displayName = "PXL_102.jpg",
                mimeType = "image/jpeg", sizeBytes = 1000L,
                dateTakenUnix = 1724000000L, isRaw = false
            ),
            lineageStatus = "Unpaired",
            isOffloaded = true
        )

        viewModel.setItemsForTesting(listOf(localItem, offloadedItem))
        advanceUntilIdle()

        viewModel.selectAll()

        val selected = viewModel.selectedItemIds.value
        assertTrue("Local item 101 must be selected by selectAll()", selected.contains(101L))
        assertFalse("Offloaded item 102 must NOT be selected by selectAll()", selected.contains(102L))
        assertEquals("Only 1 non-offloaded item should be selected", 1, selected.size)
    }

    @Test
    fun testUploadSelectedItems_filtersOutOffloadedItems() = runTest(testDispatcher) {
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        val localItem = GalleryItem(
            primaryMediaItem = MediaItem(
                id = 201L, contentUri = "content://images/201",
                filePath = "/sdcard/DCIM/PXL_201.jpg", displayName = "PXL_201.jpg",
                mimeType = "image/jpeg", sizeBytes = 1000L,
                dateTakenUnix = 1724000000L, isRaw = false
            ),
            lineageStatus = "Unpaired",
            isOffloaded = false
        )
        val offloadedItem = GalleryItem(
            primaryMediaItem = MediaItem(
                id = 202L, contentUri = "content://images/202",
                filePath = "/sdcard/DCIM/PXL_202.jpg", displayName = "PXL_202.jpg",
                mimeType = "image/jpeg", sizeBytes = 1000L,
                dateTakenUnix = 1724000000L, isRaw = false
            ),
            lineageStatus = "Unpaired",
            isOffloaded = true
        )

        viewModel.setItemsForTesting(listOf(localItem, offloadedItem))
        viewModel.toggleSelection(201L)
        viewModel.toggleSelection(202L)
        assertEquals(2, viewModel.selectedItemIds.value.size)

        var enqueuedCount = -1
        viewModel.uploadSelectedItems(ApplicationProvider.getApplicationContext()) { count ->
            enqueuedCount = count
        }
        advanceUntilIdle()

        assertEquals("Only non-offloaded item should be enqueued for upload", 1, enqueuedCount)
        assertTrue("Selection should be cleared after upload", viewModel.selectedItemIds.value.isEmpty())
    }

    @Test
    fun testUploadSelectedItems_emptySelectionDoesNothing() = runTest(testDispatcher) {
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        var callbackCount = -1
        viewModel.uploadSelectedItems(ApplicationProvider.getApplicationContext()) { count ->
            callbackCount = count
        }
        advanceUntilIdle()

        assertEquals("Empty selection should return 0", 0, callbackCount)
        assertTrue("Selection should remain empty", viewModel.selectedItemIds.value.isEmpty())
    }

    @Test
    fun testGalleryItem_backupStatusProperties() {
        val notEnqueued = GalleryItem(
            primaryMediaItem = MediaItem(1L, "uri1", "path1", "name1", "image/jpeg", 100L, 1000L, false),
            lineageStatus = "Unpaired",
            backupStatus = "NOT_ENQUEUED"
        )
        assertFalse(notEnqueued.isBackedUp)
        assertFalse(notEnqueued.isPendingUpload)
        assertFalse(notEnqueued.isUploadFailed)

        val pending = notEnqueued.copy(backupStatus = "PENDING")
        assertFalse(pending.isBackedUp)
        assertTrue(pending.isPendingUpload)
        assertFalse(pending.isUploadFailed)

        val completed = notEnqueued.copy(backupStatus = "COMPLETED")
        assertTrue(completed.isBackedUp)
        assertFalse(completed.isPendingUpload)
        assertFalse(completed.isUploadFailed)

        val offloaded = notEnqueued.copy(isOffloaded = true, backupStatus = "OFFLOADED")
        assertTrue(offloaded.isBackedUp)
        assertFalse(offloaded.isPendingUpload)
        assertFalse(offloaded.isUploadFailed)

        val failed = notEnqueued.copy(backupStatus = "FAILED")
        assertFalse(failed.isBackedUp)
        assertFalse(failed.isPendingUpload)
        assertTrue(failed.isUploadFailed)
    }

    @Test
    fun testFormatFileSize() {
        assertEquals("0 B", formatFileSize(0L))
        assertEquals("0 B", formatFileSize(-10L))
        assertEquals("500.0 B", formatFileSize(500L))
        assertEquals("1.5 KB", formatFileSize(1536L))
        assertEquals("10.0 MB", formatFileSize(10_485_760L))
        assertEquals("2.5 GB", formatFileSize(2_684_354_560L))
    }

    @Test
    fun testFormatDateTaken() {
        assertEquals("Unknown", formatDateTaken(0L))
        assertEquals("Unknown", formatDateTaken(-1L))

        val formatted = formatDateTaken(1724000000L)
        assertNotNull(formatted)
        assertTrue("Date should start with 2024", formatted.startsWith("2024"))
    }

    @Test
    fun testFolderNamedAllFoldersIsAnOrdinaryFolder() = runTest(testDispatcher) {
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        fun item(id: Long, folder: String) = GalleryItem(
            primaryMediaItem = MediaItem(
                id = id, contentUri = "content://images/$id",
                filePath = "/sdcard/$folder/IMG_$id.jpg", displayName = "IMG_$id.jpg",
                mimeType = "image/jpeg", sizeBytes = 1_000L,
                dateTakenUnix = id, isRaw = false, folderName = folder
            )
        )
        viewModel.setItemsForTesting(listOf(item(1L, "All Folders"), item(2L, "Camera")))
        advanceUntilIdle()

        // A real folder with that name filters to itself, not to everything.
        viewModel.toggleFolder("All Folders")
        advanceUntilIdle()
        assertEquals(listOf("IMG_1.jpg"), viewModel.displayedItems.value.map { it.mediaItem.displayName })

        viewModel.clearFilters()
        advanceUntilIdle()
        assertEquals(2, viewModel.displayedItems.value.size)
    }

    private fun folderItem(id: Long, folder: String) = GalleryItem(
        primaryMediaItem = MediaItem(
            id = id, contentUri = "content://images/$id",
            filePath = "/sdcard/$folder/IMG_$id.jpg", displayName = "IMG_$id.jpg",
            mimeType = "image/jpeg", sizeBytes = 1_000L,
            dateTakenUnix = id, isRaw = false, folderName = folder
        )
    )

    private fun galleryPrefs() = ApplicationProvider.getApplicationContext<Context>()
        .getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)

    @Test
    fun testFolderNamedNoneIsShownWhenIncluded() = runTest(testDispatcher) {
        galleryPrefs().edit()
            .putStringSet(BranchDamKeys.INCLUDED_GALLERY_FOLDERS, setOf("__NONE__"))
            .putBoolean(BranchDamKeys.NO_GALLERY_FOLDERS_SELECTED, false)
            .commit()

        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        viewModel.setItemsForTesting(listOf(folderItem(1L, "__NONE__"), folderItem(2L, "Camera")))
        advanceUntilIdle()

        assertFalse(viewModel.noFoldersSelected.value)
        assertEquals(listOf("IMG_1.jpg"), viewModel.displayedItems.value.map { it.mediaItem.displayName })
    }

    @Test
    fun testNoFoldersSelectedShowsNothing() = runTest(testDispatcher) {
        galleryPrefs().edit()
            .putStringSet(BranchDamKeys.INCLUDED_GALLERY_FOLDERS, emptySet())
            .putBoolean(BranchDamKeys.NO_GALLERY_FOLDERS_SELECTED, true)
            .commit()

        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        viewModel.setItemsForTesting(listOf(folderItem(1L, "__NONE__"), folderItem(2L, "Camera")))
        advanceUntilIdle()

        assertTrue(viewModel.noFoldersSelected.value)
        assertTrue(viewModel.displayedItems.value.isEmpty())
    }

    @Test
    fun testLegacyNoneSentinelMigratedAtStartIsNoFolders() = runTest(testDispatcher) {
        val prefs = galleryPrefs()
        prefs.edit().putStringSet(BranchDamKeys.INCLUDED_GALLERY_FOLDERS, setOf("__NONE__")).commit()
        // What BranchDamApplication.onCreate does before any screen loads.
        assertTrue(GalleryFolderPrefs.migrateLegacy(prefs))

        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        viewModel.setItemsForTesting(listOf(folderItem(1L, "__NONE__"), folderItem(2L, "Camera")))
        advanceUntilIdle()

        assertTrue(viewModel.noFoldersSelected.value)
        assertEquals(emptySet<String>(), viewModel.includedFolders.value)
        assertTrue(viewModel.displayedItems.value.isEmpty())
        assertTrue(prefs.getBoolean(BranchDamKeys.NO_GALLERY_FOLDERS_SELECTED, false))
        assertEquals(emptySet<String>(), prefs.getStringSet(BranchDamKeys.INCLUDED_GALLERY_FOLDERS, null))
    }

    @Test
    fun testFolderPrefsReadAloneDoesNotWrite() {
        val prefs = galleryPrefs()
        prefs.edit()
            .remove(BranchDamKeys.NO_GALLERY_FOLDERS_SELECTED)
            .putStringSet(BranchDamKeys.INCLUDED_GALLERY_FOLDERS, setOf("__NONE__"))
            .commit()

        GalleryFolderPrefs.read(prefs)

        // The legacy value is left for migrateLegacy: read() is a pure getter.
        assertFalse(prefs.contains(BranchDamKeys.NO_GALLERY_FOLDERS_SELECTED))
        assertEquals(setOf("__NONE__"), prefs.getStringSet(BranchDamKeys.INCLUDED_GALLERY_FOLDERS, null))
        // The one-shot migration then acts exactly once.
        assertTrue(GalleryFolderPrefs.migrateLegacy(prefs))
        assertFalse(GalleryFolderPrefs.migrateLegacy(prefs))
    }

    @Test
    fun testPhaseTwoLoadsEveryImageWithoutACap() = runTest(testDispatcher) {
        val provider = org.robolectric.Robolectric.setupContentProvider(
            FakeMediaStoreProvider::class.java,
            android.provider.MediaStore.AUTHORITY,
        )
        try {
            for (i in 1L..7000L) {
                provider.insertImage(id = i, dateTakenMillis = i * 1000L, dateAddedUnix = i)
            }
            val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
            advanceUntilIdle()

            assertEquals(7000, viewModel.items.value.size)
            assertEquals(7000, viewModel.displayedItems.value.size)
        } finally {
            provider.shutdown()
        }
    }

    @Test
    fun testDateSortUsesSortDateMillisForUndatedItems() = runTest(testDispatcher) {
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        fun item(id: Long, name: String, takenMillis: Long, addedUnix: Long) = GalleryItem(
            primaryMediaItem = MediaItem(
                id = id, contentUri = "content://images/$id",
                filePath = "/sdcard/$name", displayName = name,
                mimeType = "image/jpeg", sizeBytes = 1L,
                dateTakenUnix = takenMillis / 1000L, isRaw = false,
                dateTakenMillis = takenMillis, dateAddedUnix = addedUnix,
            )
        )
        val oldDated = item(1L, "dated.jpg", takenMillis = 1_000_000L, addedUnix = 2_000L)
        val recentUndated = item(2L, "screenshot.png", takenMillis = 0L, addedUnix = 5_000L)
        assertEquals(5_000_000L, recentUndated.primaryMediaItem.sortDateMillis)

        viewModel.setItemsForTesting(listOf(oldDated, recentUndated))
        advanceUntilIdle()

        assertEquals(
            listOf("screenshot.png", "dated.jpg"),
            viewModel.displayedItems.value.map { it.mediaItem.displayName },
        )
        viewModel.setSort(
            com.branchdam.mobile.ui.gallery.GallerySortProperty.DATE,
            com.branchdam.mobile.ui.gallery.GallerySortDirection.ASC,
        )
        advanceUntilIdle()
        assertEquals(
            listOf("dated.jpg", "screenshot.png"),
            viewModel.displayedItems.value.map { it.mediaItem.displayName },
        )
    }

    private fun typedItem(id: Long, folder: String, mime: String = "image/jpeg", isRaw: Boolean = false, name: String = "IMG_$id.jpg") = GalleryItem(
        primaryMediaItem = MediaItem(
            id = id, contentUri = "content://media/$id",
            filePath = "/sdcard/$folder/$name", displayName = name,
            mimeType = mime, sizeBytes = 1_000L,
            dateTakenUnix = id, isRaw = isRaw, folderName = folder
        )
    )

    @Test
    fun testMultiSelectMediaTypes() = runTest(testDispatcher) {
        galleryPrefs().edit().clear().commit()
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        val photo = typedItem(1L, "Camera")
        val video = typedItem(2L, "Camera", mime = "video/mp4", name = "V.mp4")
        val dng = typedItem(3L, "Camera", mime = "image/x-adobe-dng", isRaw = true, name = "R.dng")
        val pair = GalleryItem(
            primaryMediaItem = typedItem(4L, "Camera").primaryMediaItem,
            companionMediaItem = typedItem(5L, "Camera", mime = "image/x-adobe-dng", isRaw = true, name = "P.dng").primaryMediaItem,
        )
        viewModel.setItemsForTesting(listOf(photo, video, dng, pair))
        advanceUntilIdle()
        assertEquals(4, viewModel.displayedItems.value.size)

        viewModel.toggleMediaType(GalleryMediaType.PHOTO)
        viewModel.toggleMediaType(GalleryMediaType.VIDEO)
        advanceUntilIdle()
        assertEquals(setOf(1L, 2L, 3L, 4L), viewModel.displayedItems.value.map { it.mediaItem.id }.toSet())

        // VIDEO alone is only the video.
        viewModel.toggleMediaType(GalleryMediaType.PHOTO)
        advanceUntilIdle()
        assertEquals(setOf(2L), viewModel.displayedItems.value.map { it.mediaItem.id }.toSet())

        // PHOTO alone is "not a video": photos, DNGs and pairs, no video.
        viewModel.toggleMediaType(GalleryMediaType.PHOTO)
        viewModel.toggleMediaType(GalleryMediaType.VIDEO)
        advanceUntilIdle()
        assertEquals(setOf(1L, 3L, 4L), viewModel.displayedItems.value.map { it.mediaItem.id }.toSet())

        viewModel.clearFilters()
        viewModel.toggleMediaType(GalleryMediaType.RAW)
        advanceUntilIdle()
        assertEquals(setOf(3L, 4L), viewModel.displayedItems.value.map { it.mediaItem.id }.toSet())

        viewModel.clearFilters()
        advanceUntilIdle()
        assertEquals(4, viewModel.displayedItems.value.size)
    }

    @Test
    fun testMultiSelectFoldersIncludeCompanionFolder() = runTest(testDispatcher) {
        galleryPrefs().edit().clear().commit()
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        val camera = typedItem(1L, "Camera")
        val shots = typedItem(2L, "Screenshots")
        val movies = typedItem(3L, "Movies")
        val pair = GalleryItem(
            primaryMediaItem = typedItem(4L, "Elsewhere").primaryMediaItem,
            companionMediaItem = typedItem(5L, "Camera", mime = "image/x-adobe-dng", isRaw = true, name = "P.dng").primaryMediaItem,
        )
        viewModel.setItemsForTesting(listOf(camera, shots, movies, pair))
        viewModel.toggleFolder("camera")
        viewModel.toggleFolder("Screenshots")
        advanceUntilIdle()
        assertEquals(setOf(1L, 2L, 4L), viewModel.displayedItems.value.map { it.mediaItem.id }.toSet())

        // Folders AND media types.
        viewModel.toggleMediaType(GalleryMediaType.RAW)
        advanceUntilIdle()
        assertEquals(setOf(4L), viewModel.displayedItems.value.map { it.mediaItem.id }.toSet())
    }

    @Test
    fun testBackedUpToggleCombinesWithOtherFilters() = runTest(testDispatcher) {
        galleryPrefs().edit().clear().commit()
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        val done = typedItem(1L, "Camera").copy(backupStatus = "COMPLETED")
        val notDone = typedItem(2L, "Camera")
        val doneOther = typedItem(3L, "Movies").copy(backupStatus = "COMPLETED")
        viewModel.setItemsForTesting(listOf(done, notDone, doneOther))
        viewModel.toggleStatus(GalleryBackupStatus.BACKED_UP)
        advanceUntilIdle()
        assertEquals(setOf(1L, 3L), viewModel.displayedItems.value.map { it.mediaItem.id }.toSet())
        viewModel.toggleFolder("Camera")
        advanceUntilIdle()
        assertEquals(setOf(1L), viewModel.displayedItems.value.map { it.mediaItem.id }.toSet())
        assertEquals(2, viewModel.activeFilterCount.value)
    }

    @Test
    fun testFilterSelectionsSurviveNewViewModel() = runTest(testDispatcher) {
        galleryPrefs().edit().clear().commit()
        val first = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        first.toggleFolder("Camera")
        first.toggleFolder("Screenshots")
        first.toggleMediaType(GalleryMediaType.VIDEO)
        first.toggleStatus(GalleryBackupStatus.BACKED_UP)
        advanceUntilIdle()

        val second = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        assertEquals(setOf("Camera", "Screenshots"), second.selectedFolders.value)
        assertEquals(setOf(GalleryMediaType.VIDEO), second.selectedMediaTypes.value)
        assertEquals(setOf(GalleryBackupStatus.BACKED_UP), second.selectedStatuses.value)

        second.clearFilters()
        val third = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        assertTrue(third.selectedFolders.value.isEmpty())
        assertTrue(third.selectedMediaTypes.value.isEmpty())
        assertTrue(third.selectedStatuses.value.isEmpty())
    }

    @Test
    fun testPersistedFolderMissingFromDeviceIsDropped() = runTest(testDispatcher) {
        galleryPrefs().edit().clear().commit()
        org.robolectric.Shadows.shadowOf(
            ApplicationProvider.getApplicationContext<android.app.Application>(),
        ).grantPermissions(
            android.Manifest.permission.READ_MEDIA_IMAGES,
            android.Manifest.permission.READ_EXTERNAL_STORAGE,
        )
        val provider = org.robolectric.Robolectric.setupContentProvider(
            FakeMediaStoreProvider::class.java,
            android.provider.MediaStore.AUTHORITY,
        )
        try {
            provider.insertImage(id = 1L, dateTakenMillis = 1000L, dateAddedUnix = 1L, bucket = "Camera")
            galleryPrefs().edit()
                .putStringSet(BranchDamKeys.GALLERY_FILTER_FOLDERS, setOf("Camera", "NoSuchFolder"))
                .commit()
            val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
            advanceUntilIdle()

            assertEquals(setOf("Camera"), viewModel.selectedFolders.value)
            assertEquals(setOf("Camera"), galleryPrefs().getStringSet(BranchDamKeys.GALLERY_FILTER_FOLDERS, null))
        } finally {
            provider.shutdown()
        }
    }

    private fun statusItem(id: Long, status: String) = typedItem(id, "Camera").let {
        it.copy(backupStatus = status, isOffloaded = status == "OFFLOADED")
    }

    private suspend fun kotlinx.coroutines.test.TestScope.idsFor(
        vararg statuses: GalleryBackupStatus,
    ): Set<Long> {
        galleryPrefs().edit().clear().commit()
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        viewModel.setItemsForTesting(
            listOf(
                statusItem(1L, "NOT_ENQUEUED"),
                statusItem(2L, "PENDING"),
                statusItem(3L, "IN_PROGRESS"),
                statusItem(4L, "FAILED"),
                statusItem(5L, "COMPLETED"),
                statusItem(6L, "OFFLOADED"),
            ),
        )
        statuses.forEach { viewModel.toggleStatus(it) }
        advanceUntilIdle()
        return viewModel.displayedItems.value.map { it.mediaItem.id }.toSet()
    }

    @Test
    fun testStatusChipNotBackedUp() = runTest(testDispatcher) {
        assertEquals(setOf(1L), idsFor(GalleryBackupStatus.NOT_BACKED_UP))
    }

    @Test
    fun testStatusChipUploading() = runTest(testDispatcher) {
        assertEquals(setOf(2L, 3L), idsFor(GalleryBackupStatus.UPLOADING))
    }

    @Test
    fun testStatusChipFailed() = runTest(testDispatcher) {
        assertEquals(setOf(4L), idsFor(GalleryBackupStatus.FAILED))
    }

    @Test
    fun testStatusChipBackedUpExcludesOffloaded() = runTest(testDispatcher) {
        assertEquals(setOf(5L), idsFor(GalleryBackupStatus.BACKED_UP))
    }

    @Test
    fun testStatusChipCloudOnly() = runTest(testDispatcher) {
        assertEquals(setOf(6L), idsFor(GalleryBackupStatus.CLOUD_ONLY))
    }

    @Test
    fun testStatusChipsOrWithinSection() = runTest(testDispatcher) {
        assertEquals(
            setOf(1L, 4L),
            idsFor(GalleryBackupStatus.NOT_BACKED_UP, GalleryBackupStatus.FAILED),
        )
    }

    @Test
    fun testNoStatusChipShowsEverything() = runTest(testDispatcher) {
        assertEquals(setOf(1L, 2L, 3L, 4L, 5L, 6L), idsFor())
    }

    @Test
    fun testLegacyBackedUpToggleMigratesToBackedUpAndCloudOnly() = runTest(testDispatcher) {
        galleryPrefs().edit().clear()
            .putBoolean(BranchDamKeys.GALLERY_FILTER_BACKED_UP, true)
            .commit()
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        assertEquals(
            setOf(GalleryBackupStatus.BACKED_UP, GalleryBackupStatus.CLOUD_ONLY),
            viewModel.selectedStatuses.value,
        )
        assertFalse(galleryPrefs().contains(BranchDamKeys.GALLERY_FILTER_BACKED_UP))

        val again = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        assertEquals(viewModel.selectedStatuses.value, again.selectedStatuses.value)
    }

    @Test
    fun testLegacyBackedUpToggleOffMigratesToNoStatus() = runTest(testDispatcher) {
        galleryPrefs().edit().clear()
            .putBoolean(BranchDamKeys.GALLERY_FILTER_BACKED_UP, false)
            .commit()
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        assertTrue(viewModel.selectedStatuses.value.isEmpty())
        assertFalse(galleryPrefs().contains(BranchDamKeys.GALLERY_FILTER_BACKED_UP))
    }

    @Test
    fun testPairsOnlyAndStatusesAndEachOther() = runTest(testDispatcher) {
        galleryPrefs().edit().clear().commit()
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        val pair = typedItem(1L, "Camera").copy(
            companionMediaItem = typedItem(2L, "Camera", mime = "image/x-adobe-dng", isRaw = true, name = "IMG_2.dng").primaryMediaItem,
            backupStatus = "COMPLETED",
        )
        val pendingPair = pair.copy(
            primaryMediaItem = typedItem(3L, "Camera").primaryMediaItem,
            backupStatus = "PENDING",
        )
        val single = typedItem(4L, "Camera").copy(backupStatus = "COMPLETED")
        viewModel.setItemsForTesting(listOf(pair, pendingPair, single))

        viewModel.togglePairsOnly()
        advanceUntilIdle()
        assertEquals(setOf(1L, 3L), viewModel.displayedItems.value.map { it.mediaItem.id }.toSet())

        viewModel.toggleStatus(GalleryBackupStatus.BACKED_UP)
        advanceUntilIdle()
        assertEquals(setOf(1L), viewModel.displayedItems.value.map { it.mediaItem.id }.toSet())
        assertEquals(2, viewModel.activeFilterCount.value)
        assertTrue(viewModel.pairsOnly.value)
    }

    private fun dayItem(id: Long, takenMillis: Long, addedUnix: Long = 0L) = GalleryItem(
        primaryMediaItem = MediaItem(
            id = id, contentUri = "content://images/$id",
            filePath = "/sdcard/IMG_$id.jpg", displayName = "IMG_$id.jpg",
            mimeType = "image/jpeg", sizeBytes = 1L,
            dateTakenUnix = takenMillis / 1000L, isRaw = false,
            dateTakenMillis = takenMillis, dateAddedUnix = addedUnix,
        )
    )

    @Test
    fun testDateRangeIsHalfOpenAndMatchesUndatedByDateAdded() = runTest(testDispatcher) {
        galleryPrefs().edit().clear().commit()
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        val zone = java.time.ZoneId.of("UTC")
        val range = GalleryDateRange.ofLocalDays(
            java.time.LocalDate.of(2026, 8, 10), java.time.LocalDate.of(2026, 8, 24), zone,
        )
        fun at(day: java.time.LocalDate, hour: Int = 12) =
            day.atTime(hour, 0).atZone(zone).toInstant().toEpochMilli()
        val firstDay = dayItem(1L, at(java.time.LocalDate.of(2026, 8, 10), 0))
        val lastDay = dayItem(2L, at(java.time.LocalDate.of(2026, 8, 24), 23))
        val before = dayItem(3L, range.fromMillis - 1)
        val dayAfter = dayItem(4L, range.toMillisExclusive)
        val undatedIn = dayItem(5L, 0L, addedUnix = at(java.time.LocalDate.of(2026, 8, 15)) / 1000L)
        val undatedOut = dayItem(6L, 0L, addedUnix = at(java.time.LocalDate.of(2026, 9, 1)) / 1000L)
        viewModel.setItemsForTesting(listOf(firstDay, lastDay, before, dayAfter, undatedIn, undatedOut))
        advanceUntilIdle()
        assertEquals(6, viewModel.displayedItems.value.size)

        viewModel.setDateRange(range)
        advanceUntilIdle()
        assertEquals(setOf(1L, 2L, 5L), viewModel.displayedItems.value.map { it.mediaItem.id }.toSet())
        assertEquals(1, viewModel.activeFilterCount.value)

        // ANDs with another filter.
        viewModel.togglePairsOnly()
        advanceUntilIdle()
        assertTrue(viewModel.displayedItems.value.isEmpty())
        viewModel.togglePairsOnly()

        // Persisted across a new view model.
        val second = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        assertEquals(range, second.dateRange.value)

        viewModel.setDateRange(null)
        advanceUntilIdle()
        assertNull(viewModel.dateRange.value)
        assertEquals(6, viewModel.displayedItems.value.size)
        assertEquals(0, viewModel.activeFilterCount.value)
        assertNull(GalleryViewModel(ApplicationProvider.getApplicationContext()).dateRange.value)
    }

    @Test
    fun testOfLocalDaysAcrossDstChangeInBerlin() {
        val berlin = java.time.ZoneId.of("Europe/Berlin")
        // 2026-10-25 is the last Sunday of October: 25 h long, CEST -> CET.
        val day = java.time.LocalDate.of(2026, 10, 25)
        val range = GalleryDateRange.ofLocalDays(day, day, berlin)
        assertEquals(
            java.time.Instant.parse("2026-10-24T22:00:00Z").toEpochMilli(),
            range.fromMillis,
        )
        assertEquals(
            java.time.Instant.parse("2026-10-25T23:00:00Z").toEpochMilli(),
            range.toMillisExclusive,
        )
        assertEquals(25L * 3_600_000L, range.toMillisExclusive - range.fromMillis)

        val spanning = GalleryDateRange.ofLocalDays(java.time.LocalDate.of(2026, 10, 24), java.time.LocalDate.of(2026, 10, 26), berlin)
        assertEquals(java.time.Instant.parse("2026-10-23T22:00:00Z").toEpochMilli(), spanning.fromMillis)
        assertEquals(java.time.Instant.parse("2026-10-26T23:00:00Z").toEpochMilli(), spanning.toMillisExclusive)
    }

    @Test
    fun testPickerMillisRoundTripAndLabel() {
        val berlin = java.time.ZoneId.of("Europe/Berlin")
        val formatter = java.time.format.DateTimeFormatter.ofLocalizedDate(java.time.format.FormatStyle.MEDIUM)
            .withLocale(java.util.Locale.US)
        fun d(m: Int, day: Int) = java.time.LocalDate.of(2026, m, day)
        val cases = listOf(
            Triple(d(8, 10), d(8, 24), "Aug 10, 2026 – Aug 24, 2026"),
            Triple(d(8, 10), d(8, 10), "Aug 10, 2026 – Aug 10, 2026"),
            // 23 h day (CET -> CEST) and 25 h day (CEST -> CET).
            Triple(d(3, 29), d(3, 29), "Mar 29, 2026 – Mar 29, 2026"),
            Triple(d(10, 25), d(10, 25), "Oct 25, 2026 – Oct 25, 2026"),
            Triple(d(10, 24), d(10, 26), "Oct 24, 2026 – Oct 26, 2026"),
        )
        for ((first, last, label) in cases) {
            val range = GalleryDateRange.ofLocalDays(first, last, berlin)
            val (startMillis, endMillis) = range.toPickerMillis(berlin)
            assertEquals(first.atStartOfDay(java.time.ZoneOffset.UTC).toInstant().toEpochMilli(), startMillis)
            assertEquals(last.atStartOfDay(java.time.ZoneOffset.UTC).toInstant().toEpochMilli(), endMillis)
            assertEquals(range, GalleryDateRange.fromPickerMillis(startMillis, endMillis, berlin))
            assertEquals(label, formatDateRange(range, formatter, berlin))
        }
        // A single-day pick has no end date.
        val start = GalleryDateRange.pickerMillisOf(d(10, 25))
        assertEquals(
            GalleryDateRange.ofLocalDays(d(10, 25), d(10, 25), berlin),
            GalleryDateRange.fromPickerMillis(start, null, berlin),
        )
        assertEquals(23L * 3_600_000L, GalleryDateRange.ofLocalDays(d(3, 29), d(3, 29), berlin).let { it.toMillisExclusive - it.fromMillis })
    }

    @Test
    fun testFavoritesOnlyWithFakeIsFavoriteRow() = runTest(testDispatcher) {
        galleryPrefs().edit().clear().commit()
        org.robolectric.Shadows.shadowOf(
            ApplicationProvider.getApplicationContext<android.app.Application>(),
        ).grantPermissions(
            android.Manifest.permission.READ_MEDIA_IMAGES,
            android.Manifest.permission.READ_EXTERNAL_STORAGE,
        )
        val provider = org.robolectric.Robolectric.setupContentProvider(
            FakeMediaStoreProvider::class.java,
            android.provider.MediaStore.AUTHORITY,
        )
        try {
            provider.insertImage(id = 1L, dateTakenMillis = 1000L, dateAddedUnix = 1L, isFavorite = true)
            provider.insertImage(id = 2L, dateTakenMillis = 2000L, dateAddedUnix = 2L)
            val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
            advanceUntilIdle()
            assertEquals(2, viewModel.displayedItems.value.size)

            assertTrue(viewModel.favoritesSupported)
            viewModel.toggleFavoritesOnly()
            advanceUntilIdle()
            assertEquals(listOf(1L), viewModel.displayedItems.value.map { it.mediaItem.id })
            assertEquals(1, viewModel.activeFilterCount.value)

            val second = GalleryViewModel(ApplicationProvider.getApplicationContext())
            advanceUntilIdle()
            assertTrue(second.favoritesOnly.value)
        } finally {
            provider.shutdown()
        }
    }

    @Test
    fun testFavoritesOnlyKeepsPairWithFavoriteCompanion() = runTest(testDispatcher) {
        galleryPrefs().edit().clear().commit()
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        val plain = typedItem(1L, "Camera")
        val pairFavoriteCompanion = GalleryItem(
            primaryMediaItem = typedItem(2L, "Camera").primaryMediaItem,
            companionMediaItem = typedItem(3L, "Camera", mime = "image/x-adobe-dng", isRaw = true, name = "IMG_3.dng")
                .primaryMediaItem.copy(isFavorite = true),
        )
        viewModel.setItemsForTesting(listOf(plain, pairFavoriteCompanion))
        advanceUntilIdle()

        viewModel.toggleFavoritesOnly()
        advanceUntilIdle()
        assertEquals(listOf(2L), viewModel.displayedItems.value.map { it.mediaItem.id })
    }

    @Test
    @Config(sdk = [29])
    fun testFavoritesFilterIsInertBelowApi30() = runTest(testDispatcher) {
        galleryPrefs().edit().clear().putBoolean(BranchDamKeys.GALLERY_FILTER_FAVORITES, true).commit()
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        assertFalse(viewModel.favoritesSupported)
        assertFalse(viewModel.favoritesOnly.value)
        viewModel.toggleFavoritesOnly()
        assertFalse(viewModel.favoritesOnly.value)
    }

    @Test
    fun testFilterAndSortAndFolder() = runTest(testDispatcher) {
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        val photo1 = GalleryItem(
            primaryMediaItem = MediaItem(
                id = 1L, contentUri = "content://images/1",
                filePath = "/sdcard/DCIM/PXL_A.jpg", displayName = "PXL_A.jpg",
                mimeType = "image/jpeg", sizeBytes = 2_000_000L,
                dateTakenUnix = 1000L, isRaw = false, folderName = "Camera"
            )
        )
        val video1 = GalleryItem(
            primaryMediaItem = MediaItem(
                id = 2L, contentUri = "content://videos/2",
                filePath = "/sdcard/Movies/PXL_B.mp4", displayName = "PXL_B.mp4",
                mimeType = "video/mp4", sizeBytes = 10_000_000L,
                dateTakenUnix = 2000L, isRaw = false, folderName = "Movies"
            )
        )
        val rawItem = GalleryItem(
            primaryMediaItem = MediaItem(
                id = 3L, contentUri = "content://images/3",
                filePath = "/sdcard/DCIM/PXL_C.dng", displayName = "PXL_C.dng",
                mimeType = "image/x-adobe-dng", sizeBytes = 25_000_000L,
                dateTakenUnix = 1500L, isRaw = true, folderName = "Camera"
            ),
            lineageStatus = "RAW"
        )

        viewModel.setItemsForTesting(listOf(photo1, video1, rawItem))
        advanceUntilIdle()

        // Default: ALL, ALL_FOLDERS, DATE DESC
        var displayed = viewModel.displayedItems.value
        assertEquals(3, displayed.size)
        assertEquals("PXL_B.mp4", displayed[0].mediaItem.displayName) // 2000L
        assertEquals("PXL_C.dng", displayed[1].mediaItem.displayName) // 1500L
        assertEquals("PXL_A.jpg", displayed[2].mediaItem.displayName) // 1000L

        // Filter: VIDEOS
        viewModel.toggleMediaType(GalleryMediaType.VIDEO)
        advanceUntilIdle()
        displayed = viewModel.displayedItems.value
        assertEquals(1, displayed.size)
        assertEquals("PXL_B.mp4", displayed[0].mediaItem.displayName)

        // Filter: RAW
        viewModel.toggleMediaType(GalleryMediaType.VIDEO)
        viewModel.toggleMediaType(GalleryMediaType.RAW)
        advanceUntilIdle()
        displayed = viewModel.displayedItems.value
        assertEquals(1, displayed.size)
        assertEquals("PXL_C.dng", displayed[0].mediaItem.displayName)

        // Filter: ALL, Folder: Movies
        viewModel.clearFilters()
        viewModel.toggleFolder("Movies")
        advanceUntilIdle()
        displayed = viewModel.displayedItems.value
        assertEquals(1, displayed.size)
        assertEquals("PXL_B.mp4", displayed[0].mediaItem.displayName)

        // Sort by SIZE DESC
        viewModel.clearFilters()
        viewModel.setSort(com.branchdam.mobile.ui.gallery.GallerySortProperty.SIZE, com.branchdam.mobile.ui.gallery.GallerySortDirection.DESC)
        advanceUntilIdle()
        displayed = viewModel.displayedItems.value
        assertEquals("PXL_C.dng", displayed[0].mediaItem.displayName) // 25MB
        assertEquals("PXL_B.mp4", displayed[1].mediaItem.displayName) // 10MB
        assertEquals("PXL_A.jpg", displayed[2].mediaItem.displayName) // 2MB
    }

    @Test
    fun testDeleteItemAndSelectedItems() = runTest(testDispatcher) {
        val app = ApplicationProvider.getApplicationContext<android.app.Application>()
        val viewModel = GalleryViewModel(app)
        advanceUntilIdle()

        val item1 = GalleryItem(
            primaryMediaItem = MediaItem(
                id = 10L, contentUri = "content://images/10",
                filePath = "/sdcard/DCIM/PXL_10.jpg", displayName = "PXL_10.jpg",
                mimeType = "image/jpeg", sizeBytes = 1000L,
                dateTakenUnix = 1000L, isRaw = false
            )
        )
        val item2 = GalleryItem(
            primaryMediaItem = MediaItem(
                id = 20L, contentUri = "content://images/20",
                filePath = "/sdcard/DCIM/PXL_20.jpg", displayName = "PXL_20.jpg",
                mimeType = "image/jpeg", sizeBytes = 1000L,
                dateTakenUnix = 2000L, isRaw = false
            )
        )

        viewModel.setItemsForTesting(listOf(item1, item2))
        advanceUntilIdle()
        assertEquals(2, viewModel.items.value.size)

        // API 28 path: legacy storage deletes directly through the
        // ContentResolver, no system confirmation.
        GalleryViewModel.deleterFactory = { ctx -> MediaStoreDeleter.forContext(ctx, sdkInt = 28) }

        // Test failed delete: contentResolver returns 0
        val failResolver = mock<ContentResolver>()
        whenever(failResolver.delete(eq(Uri.parse("content://images/10")), anyOrNull(), anyOrNull())).thenReturn(0)
        val failContext = mock<Context>()
        whenever(failContext.contentResolver).thenReturn(failResolver)

        var deleteSuccess = true
        viewModel.deleteItem(failContext, item1, alsoOnServer = false) { success ->
            deleteSuccess = success
        }
        advanceUntilIdle()

        assertFalse("Delete should fail when contentResolver returns 0 rows", deleteSuccess)
        assertEquals("Item should be restored to items list when delete fails", 2, viewModel.items.value.size)

        // Test successful delete: contentResolver returns 1
        val successResolver = mock<ContentResolver>()
        whenever(successResolver.delete(eq(Uri.parse("content://images/10")), anyOrNull(), anyOrNull())).thenReturn(1)
        val successContext = mock<Context>()
        whenever(successContext.contentResolver).thenReturn(successResolver)

        viewModel.deleteItem(successContext, item1, alsoOnServer = false) { success ->
            deleteSuccess = success
        }
        advanceUntilIdle()

        assertTrue(deleteSuccess)
        val remaining = viewModel.items.value
        assertEquals(1, remaining.size)
        assertEquals(20L, remaining[0].primaryMediaItem.id)
    }

    @Test
    fun testDeleteOnApi30WaitsForTheSystemConfirmation() = runTest(testDispatcher) {
        val app = ApplicationProvider.getApplicationContext<android.app.Application>()
        val sender: IntentSender = PendingIntent.getActivity(
            app, 0, Intent("test.CONFIRM_DELETE"), PendingIntent.FLAG_IMMUTABLE,
        ).intentSender
        val requested = mutableListOf<List<String>>()
        GalleryViewModel.deleterFactory = {
            MediaStoreDeleter(
                sdkInt = 30,
                directDelete = { error("API 30+ must not call ContentResolver.delete") },
                createDeleteRequest = { uris ->
                    requested += uris
                    sender
                },
            )
        }
        val viewModel = GalleryViewModel(app)
        advanceUntilIdle()

        val raw = MediaItem(
            id = 30L, contentUri = "content://images/30",
            filePath = "/sdcard/DCIM/PXL_30.dng", displayName = "PXL_30.dng",
            mimeType = "image/x-adobe-dng", sizeBytes = 1000L,
            dateTakenUnix = 1000L, isRaw = true
        )
        val pair = GalleryItem(
            primaryMediaItem = MediaItem(
                id = 31L, contentUri = "content://images/31",
                filePath = "/sdcard/DCIM/PXL_30.jpg", displayName = "PXL_30.jpg",
                mimeType = "image/jpeg", sizeBytes = 1000L,
                dateTakenUnix = 1000L, isRaw = false
            ),
            companionMediaItem = raw,
        )
        viewModel.setItemsForTesting(listOf(pair))
        advanceUntilIdle()

        // 1. The user declines the system dialog: nothing is deleted and
        //    the item comes back.
        var result: Boolean? = null
        viewModel.deleteItem(app, pair, alsoOnServer = false) { result = it }
        advanceUntilIdle()

        assertEquals(listOf(listOf("content://images/31", "content://images/30")), requested)
        val pending = viewModel.pendingDeleteConsent.value
        assertNotNull("API 30+ deletes must wait for the user", pending)
        assertNull("the outcome is unknown until the user answers", result)
        assertTrue(viewModel.items.value.isEmpty())

        assertTrue(viewModel.onDeleteConsentLaunched(pending!!.id))
        viewModel.onDeleteConsentResult(approved = false)
        advanceUntilIdle()

        assertEquals(false, result)
        assertNull(viewModel.pendingDeleteConsent.value)
        assertEquals(listOf(pair), viewModel.items.value)

        // 2. The user confirms: the system deleted both files.
        viewModel.deleteItem(app, pair, alsoOnServer = false) { result = it }
        advanceUntilIdle()
        viewModel.onDeleteConsentResult(approved = true)
        advanceUntilIdle()

        assertEquals(true, result)
        assertTrue(viewModel.items.value.isEmpty())
    }

    private fun motionPhotoBytes(payload: ByteArray): ByteArray {
        val xmp = "http://ns.google.com/photos/1.0/camera/ GCamera:MicroVideo=\"1\" " +
            "GCamera:MicroVideoOffset=\"${payload.size}\" padding"
        return xmp.toByteArray(Charsets.ISO_8859_1) + ByteArray(2048) { 0x20 } + payload
    }

    private fun contextWithMockResolver(
        files: Map<Uri, ByteArray>,
    ): Context {
        val app = ApplicationProvider.getApplicationContext<Context>()
        val resolver: ContentResolver = mock()
        for ((uri, bytes) in files) {
            whenever(resolver.query(eq(uri), anyOrNull(), anyOrNull(), anyOrNull(), anyOrNull()))
                .thenAnswer {
                    val cursor: android.database.Cursor = mock()
                    whenever(cursor.moveToFirst()).thenReturn(true)
                    whenever(cursor.getLong(0)).thenReturn(bytes.size.toLong())
                    cursor
                }
            whenever(resolver.openInputStream(eq(uri))).thenAnswer { java.io.ByteArrayInputStream(bytes) }
        }
        val spyContext = org.mockito.Mockito.spy(app)
        whenever(spyContext.contentResolver).thenReturn(resolver)
        whenever(spyContext.applicationContext).thenReturn(spyContext)
        return spyContext
    }

    @Test
    fun testUploadItem_motionPhotoQueuesStillAndMicroVideoAndDeduplicatesRepeat() = runTest(testDispatcher) {
        val payload = "GALLERY_MOTION_VIDEO".toByteArray(Charsets.ISO_8859_1)
        val motionBytes = motionPhotoBytes(payload)
        val motionUri = Uri.parse("content://media/external/images/media/501")
        val context = contextWithMockResolver(mapOf(motionUri to motionBytes))

        val enqueued = mutableListOf<Pair<String, String>>()
        val lineageEvents = mutableListOf<Triple<String, String, String>>()
        var nextQueueId = 10L
        GalleryViewModel.enqueueMedia = { path, _, _, localId, _ ->
            enqueued += Pair(localId, path)
            nextQueueId++
        }
        GalleryViewModel.enqueueLineageEvent = { parent, child, rel, _, confidence ->
            assertEquals(1.00, confidence, 0.001)
            lineageEvents += Triple(parent, child, rel)
            "evt-${lineageEvents.size}"
        }

        val item = MediaItem(
            id = 501L,
            contentUri = motionUri.toString(),
            filePath = "",
            displayName = "PXL_501.jpg",
            mimeType = "image/jpeg",
            sizeBytes = motionBytes.size.toLong(),
            dateTakenUnix = 1724000000L,
            isRaw = false,
        )

        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        var firstResult: Boolean? = null
        viewModel.uploadItem(context, item) { firstResult = it }
        advanceUntilIdle()

        assertEquals(true, firstResult)
        val childLocalId = "$motionUri/microvideo"
        assertEquals(listOf(motionUri.toString(), childLocalId), enqueued.map { it.first })
        assertEquals(
            UploadStaging.microVideoFile(context, item).absolutePath,
            enqueued[1].second,
        )
        assertEquals("GALLERY_MOTION_VIDEO", java.io.File(enqueued[1].second).readText(Charsets.ISO_8859_1))
        assertEquals(listOf(Triple(motionUri.toString(), childLocalId, "MOTION_PHOTO_CONTAINS")), lineageEvents)

        // Repeat upload while the micro video is already queued must not create a duplicate video upload row.
        GalleryViewModel.mediaStatusProvider = { id -> if (id == childLocalId) "PENDING" else "NOT_ENQUEUED" }
        enqueued.clear()
        var secondResult: Boolean? = null
        viewModel.uploadItem(context, item) { secondResult = it }
        advanceUntilIdle()

        assertEquals(true, secondResult)
        assertEquals(listOf(motionUri.toString()), enqueued.map { it.first })
    }

    @Test
    fun testUploadSelectedItems_motionPhotoWithRawPairAndOrdinaryStill() = runTest(testDispatcher) {
        val payload = "SELECTED_MOTION_VIDEO".toByteArray(Charsets.ISO_8859_1)
        val motionBytes = motionPhotoBytes(payload)
        val stillBytes = "ORDINARY_JPEG".toByteArray(Charsets.ISO_8859_1)
        val rawBytes = "RAW_DNG".toByteArray(Charsets.ISO_8859_1)

        val motionUri = Uri.parse("content://media/external/images/media/601")
        val rawUri = Uri.parse("content://media/external/images/media/602")
        val stillUri = Uri.parse("content://media/external/images/media/603")
        val context = contextWithMockResolver(
            mapOf(
                motionUri to motionBytes,
                rawUri to rawBytes,
                stillUri to stillBytes,
            )
        )

        val enqueued = mutableListOf<Pair<String, String>>()
        val lineageEvents = mutableListOf<Triple<String, String, String>>()
        var nextQueueId = 100L
        GalleryViewModel.enqueueMedia = { path, _, _, localId, _ ->
            enqueued += Pair(localId, path)
            nextQueueId++
        }
        GalleryViewModel.enqueueLineageEvent = { parent, child, rel, _, _ ->
            lineageEvents += Triple(parent, child, rel)
            "evt-${lineageEvents.size}"
        }

        val motionPrimary = MediaItem(
            id = 601L,
            contentUri = motionUri.toString(),
            filePath = "",
            displayName = "PXL_601.jpg",
            mimeType = "image/jpeg",
            sizeBytes = motionBytes.size.toLong(),
            dateTakenUnix = 1724000000L,
            isRaw = false,
        )
        val rawCompanion = MediaItem(
            id = 602L,
            contentUri = rawUri.toString(),
            filePath = "",
            displayName = "PXL_601.dng",
            mimeType = "image/x-adobe-dng",
            sizeBytes = rawBytes.size.toLong(),
            dateTakenUnix = 1724000000L,
            isRaw = true,
        )
        val ordinaryStill = MediaItem(
            id = 603L,
            contentUri = stillUri.toString(),
            filePath = "",
            displayName = "PXL_603.jpg",
            mimeType = "image/jpeg",
            sizeBytes = stillBytes.size.toLong(),
            dateTakenUnix = 1724000001L,
            isRaw = false,
        )

        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        viewModel.setItemsForTesting(
            listOf(
                GalleryItem(
                    primaryMediaItem = motionPrimary,
                    companionMediaItem = rawCompanion,
                    companionConfidence = 1.00,
                    lineageStatus = "RAW+JPEG",
                ),
                GalleryItem(
                    primaryMediaItem = ordinaryStill,
                    lineageStatus = "Unpaired",
                ),
            )
        )
        viewModel.toggleSelection(601L)
        viewModel.toggleSelection(603L)

        var selectedCount = -1
        viewModel.uploadSelectedItems(context) { selectedCount = it }
        advanceUntilIdle()

        assertEquals(2, selectedCount)
        val childLocalId = "$motionUri/microvideo"
        assertEquals(
            listOf(motionUri.toString(), childLocalId, rawUri.toString(), stillUri.toString()),
            enqueued.map { it.first },
        )
        assertFalse(
            "ordinary still must not produce a microvideo staging file",
            UploadStaging.microVideoFile(context, ordinaryStill).exists(),
        )
        assertTrue(
            lineageEvents.contains(Triple(motionUri.toString(), childLocalId, "MOTION_PHOTO_CONTAINS")),
        )
        assertTrue(
            lineageEvents.contains(Triple(rawUri.toString(), motionUri.toString(), "DERIVED_FROM")),
        )

        // Repeat selection upload skips re-enqueuing the already-queued micro video.
        EngineHolder.mockMediaStatusMap[childLocalId] = "COMPLETED"
        enqueued.clear()
        viewModel.toggleSelection(601L)
        viewModel.uploadSelectedItems(context) { selectedCount = it }
        advanceUntilIdle()

        assertEquals(1, selectedCount)
        assertEquals(listOf(motionUri.toString(), rawUri.toString()), enqueued.map { it.first })
    }

    @Test
    fun testPersistedFoldersKeptUnderLimitedAccess() = runTest(testDispatcher) {
        galleryPrefs().edit().clear().commit()
        val provider = org.robolectric.Robolectric.setupContentProvider(
            FakeMediaStoreProvider::class.java,
            android.provider.MediaStore.AUTHORITY,
        )
        try {
            org.robolectric.Shadows.shadowOf(
                ApplicationProvider.getApplicationContext<android.app.Application>(),
            ).grantPermissions(android.Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED)
            provider.insertImage(id = 1L, dateTakenMillis = 1000L, dateAddedUnix = 1L, bucket = "Pictures")
            galleryPrefs().edit()
                .putStringSet(BranchDamKeys.GALLERY_FILTER_FOLDERS, setOf("Camera", "Screenshots"))
                .commit()
            val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
            advanceUntilIdle()

            assertEquals(setOf("Camera", "Screenshots"), viewModel.selectedFolders.value)
        } finally {
            provider.shutdown()
        }
    }

    @Test
    fun testMotionPhotoChipShowsOnlyDetectedItems() = runTest(testDispatcher) {
        galleryPrefs().edit().clear().commit()
        val detected = mutableListOf<String>()
        GalleryViewModel.motionPhotoDetector = { _, uri -> detected += uri; uri.endsWith("/2") }
        try {
            val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
            advanceUntilIdle()
            val video = typedItem(3L, "Camera", mime = "video/mp4", name = "V.mp4")
            viewModel.setItemsForTesting(listOf(typedItem(1L, "Camera"), typedItem(2L, "Camera"), video))
            viewModel.reloadMotionPhotosForTesting()
            advanceUntilIdle()

            viewModel.toggleMediaType(GalleryMediaType.MOTION_PHOTO)
            advanceUntilIdle()
            assertEquals(listOf(2L), viewModel.displayedItems.value.map { it.mediaItem.id })
            assertFalse("video must not be read", detected.any { it.endsWith("/3") })
        } finally {
            GalleryViewModel.motionPhotoDetector = { ctx, uri ->
                com.branchdam.mobile.lineage.MotionPhotoExtractor.detectMotionPhoto(ctx, Uri.parse(uri)).isMotionPhoto
            }
        }
    }

    @Test
    fun testClearedViewModelStopsMotionScan() = runTest(testDispatcher) {
        galleryPrefs().edit().clear().commit()
        var calls = 0
        GalleryViewModel.motionPhotoDetector = { _, _ -> calls++; false }
        try {
            val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
            advanceUntilIdle()
            viewModel.setItemsForTesting((1L..5L).map { typedItem(it, "Camera") })
            viewModel.reloadMotionPhotosForTesting()
            // The scan is queued but has not run; clearing must cancel it.
            GalleryViewModel::class.java.getDeclaredMethod("onCleared").apply { isAccessible = true }.invoke(viewModel)
            advanceUntilIdle()
            assertEquals(0, calls)
        } finally {
            GalleryViewModel.motionPhotoDetector = { ctx, uri ->
                com.branchdam.mobile.lineage.MotionPhotoExtractor.detectMotionPhoto(ctx, Uri.parse(uri)).isMotionPhoto
            }
        }
    }

    // ---- Server collections -------------------------------------------------

    private val berlinZone = java.time.ZoneId.of("Europe/Berlin")

    private fun berlinMillis(month: Int, day: Int, hour: Int = 12, minute: Int = 0) =
        java.time.LocalDateTime.of(2026, month, day, hour, minute).atZone(berlinZone).toInstant().toEpochMilli()

    private fun collection(
        from: String = "2026-08-10T00:00:00+02:00",
        to: String = "2026-08-25T00:00:00+02:00",
        id: Long = 7L,
        hasOtherFilters: Boolean = true,
        queryValid: Boolean = true,
    ) = ServerCollection(id, "Lisbon trip", true, from, to, hasOtherFilters, queryValid)

    private fun statusItem(id: Long, takenMillis: Long, status: String, offloaded: Boolean = false) =
        dayItem(id, takenMillis).copy(backupStatus = status, isOffloaded = offloaded)

    private suspend fun kotlinx.coroutines.test.TestScope.freshViewModel(): GalleryViewModel {
        galleryPrefs().edit().clear().commit()
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        return viewModel
    }

    @Test
    fun testSelectCollection_isHalfOpenInBerlinTime() = runTest(testDispatcher) {
        val viewModel = freshViewModel()
        viewModel.setItemsForTesting(
            listOf(
                dayItem(1L, berlinMillis(8, 10, 0, 0)),
                dayItem(2L, berlinMillis(8, 24, 23, 59)),
                dayItem(3L, berlinMillis(8, 25, 0, 0)),
                dayItem(4L, berlinMillis(8, 9, 23, 59)),
            )
        )
        viewModel.selectCollection(collection())
        advanceUntilIdle()

        assertEquals(setOf(1L, 2L), viewModel.displayedItems.value.map { it.mediaItem.id }.toSet())
        assertEquals(SelectedCollection(7L, "Lisbon trip", datesOnly = true), viewModel.selectedCollection.value)
        assertEquals(1, viewModel.activeFilterCount.value)

        // Kept with the other filters across a new view model.
        val second = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        assertEquals(viewModel.selectedCollection.value, second.selectedCollection.value)
        assertEquals(viewModel.dateRange.value, second.dateRange.value)
    }

    @Test
    fun testBannerCountsOnlyNotEnqueuedAndFailedItemsInRange() = runTest(testDispatcher) {
        val viewModel = freshViewModel()
        assertNull(viewModel.collectionBanner.value)
        viewModel.setItemsForTesting(
            listOf(
                statusItem(1L, berlinMillis(8, 11), "NOT_ENQUEUED"),
                statusItem(2L, berlinMillis(8, 12), "FAILED"),
                statusItem(3L, berlinMillis(8, 13), "COMPLETED"),
                statusItem(4L, berlinMillis(8, 14), "PENDING"),
                statusItem(5L, berlinMillis(8, 15), "OFFLOADED", offloaded = true),
                statusItem(6L, berlinMillis(9, 1), "NOT_ENQUEUED"),
            )
        )
        viewModel.selectCollection(collection())
        // A status filter must not change what "Upload all" would send.
        viewModel.toggleStatus(GalleryBackupStatus.BACKED_UP)
        advanceUntilIdle()

        val banner = viewModel.collectionBanner.value!!
        assertEquals(setOf(1L, 2L), banner.missing.map { it.mediaItem.id }.toSet())
        assertEquals(2, banner.count)
        assertEquals(2L, banner.totalBytes)
    }

    private fun trashedItem(id: Long, takenMillis: Long, serverState: String) =
        statusItem(id, takenMillis, "COMPLETED").copy(serverState = serverState)

    @Test
    fun testTrashedOnServerItemLeavesBackedUpBannerAndUploadMissing() = runTest(testDispatcher) {
        val viewModel = freshViewModel()
        val uris = (1L..3L).associateWith { Uri.parse("content://media/external/images/media/$it") }
        val context = contextWithMockResolver(uris.values.associateWith { "BYTES".toByteArray() })
        val enqueued = mutableListOf<String>()
        var nextId = 10L
        GalleryViewModel.enqueueMedia = { _, _, _, localId, _ -> enqueued += localId; nextId++ }
        fun withUri(item: GalleryItem, id: Long) =
            item.copy(primaryMediaItem = item.primaryMediaItem.copy(contentUri = uris.getValue(id).toString()))
        val trashed = withUri(trashedItem(1L, berlinMillis(8, 11), "trashed"), 1L)
        val live = withUri(trashedItem(2L, berlinMillis(8, 12), "live"), 2L)
        val missing = withUri(statusItem(3L, berlinMillis(8, 13), "NOT_ENQUEUED"), 3L)
        viewModel.setItemsForTesting(listOf(trashed, live, missing))
        viewModel.selectCollection(collection())
        advanceUntilIdle()

        assertTrue(trashed.isTrashedOnServer)
        assertFalse("trashed no longer reads as backed up", trashed.isBackedUp)
        assertTrue(live.isBackedUp)
        // The banner and "Upload missing" leave the trashed item alone.
        assertEquals(setOf(3L), viewModel.collectionBanner.value!!.missing.map { it.mediaItem.id }.toSet())
        var count = -1
        viewModel.uploadCollectionMissing(context) { count = it }
        advanceUntilIdle()
        assertEquals(1, count)
        assertEquals(listOf(uris.getValue(3L).toString()), enqueued)

        // Status chips partition: the trashed item is in exactly its own chip.
        assertFalse(GalleryBackupStatus.BACKED_UP.matches(trashed))
        assertTrue(GalleryBackupStatus.TRASHED_ON_SERVER.matches(trashed))
        assertTrue(GalleryBackupStatus.BACKED_UP.matches(live))
        assertFalse(GalleryBackupStatus.TRASHED_ON_SERVER.matches(live))
    }

    @Test
    fun testManualUploadSkipsTrashedUnlessConfirmed() = runTest(testDispatcher) {
        val viewModel = freshViewModel()
        val uri = Uri.parse("content://media/external/images/media/1")
        val context = contextWithMockResolver(mapOf(uri to "BYTES".toByteArray()))
        val enqueued = mutableListOf<String>()
        var nextId = 10L
        // Each entry is "reupload:<id>" or "enqueue:<id>", in call order.
        val calls = mutableListOf<String>()
        GalleryViewModel.enqueueMedia = { _, _, _, localId, _ -> enqueued += localId; calls += "enqueue:$localId"; nextId++ }
        GalleryViewModel.requestReupload = { calls += "reupload:$it" }
        val trashed = trashedItem(1L, berlinMillis(8, 11), "trashed").let {
            it.copy(primaryMediaItem = it.primaryMediaItem.copy(contentUri = uri.toString()))
        }
        viewModel.setItemsForTesting(listOf(trashed))
        viewModel.toggleSelection(1L)
        assertEquals(1, viewModel.selectedTrashedCount())

        var count = -1
        viewModel.uploadSelectedItems(context) { count = it }
        advanceUntilIdle()
        assertEquals(0, count)
        assertTrue(enqueued.isEmpty())

        var single: Boolean? = null
        viewModel.uploadItem(context, trashed.mediaItem) { single = it }
        advanceUntilIdle()
        assertEquals(false, single)
        assertTrue(enqueued.isEmpty())

        // The skipped upload cleared the selection; select again and confirm.
        viewModel.toggleSelection(1L)
        viewModel.uploadSelectedItems(context, includeTrashed = true) { count = it }
        advanceUntilIdle()
        assertEquals(1, count)
        assertEquals(listOf(uri.toString()), enqueued)
        // The engine is told about the confirmation before the enqueue, or
        // the enqueue would return the completed row and send nothing.
        assertEquals(listOf("reupload:$uri", "enqueue:$uri"), calls)

        // The single-item path does the same (the item is trashed again
        // after the next refresh).
        calls.clear()
        viewModel.setItemsForTesting(listOf(trashed))
        viewModel.uploadItem(context, trashed.mediaItem, includeTrashed = true) { single = it }
        advanceUntilIdle()
        assertEquals(listOf("reupload:$uri", "enqueue:$uri"), calls)
    }

    @Test
    fun testServerStatesMapOntoItemsAndRestoreReturnsToBackedUp() {
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        val media = galleryItem(1L).primaryMediaItem
        val statuses = mapOf(media.contentUri to "COMPLETED")

        val (trashed, _) = viewModel.processMediaItems(listOf(media), statuses, mapOf(media.contentUri to "trashed"))
        assertTrue(trashed.single().isTrashedOnServer)
        assertFalse(trashed.single().isBackedUp)

        // Restored on the server: the next sync stores "live", and the item is backed up again.
        val (restored, _) = viewModel.processMediaItems(listOf(media), statuses, mapOf(media.contentUri to "live"))
        assertFalse(restored.single().isTrashedOnServer)
        assertTrue(restored.single().isBackedUp)

        // No server state yet (never refreshed) is not trashed.
        val (unknown, _) = viewModel.processMediaItems(listOf(media), statuses)
        assertTrue(unknown.single().isBackedUp)
    }

    private fun collectionFolderItem(id: Long, folder: String, status: String = "NOT_ENQUEUED") =
        statusItem(id, berlinMillis(8, 11), status).let {
            it.copy(primaryMediaItem = it.primaryMediaItem.copy(folderName = folder))
        }

    @Test
    fun testBannerAndUploadHonorGalleryFolderFilter() = runTest(testDispatcher) {
        val viewModel = freshViewModel()
        val uris = (1L..3L).associateWith { Uri.parse("content://media/external/images/media/$it") }
        val context = contextWithMockResolver(uris.values.associateWith { "BYTES".toByteArray() })
        val enqueued = mutableListOf<String>()
        var nextId = 10L
        GalleryViewModel.enqueueMedia = { _, _, _, localId, _ -> enqueued += localId; nextId++ }
        fun item(id: Long, folder: String) = collectionFolderItem(id, folder).let {
            it.copy(primaryMediaItem = it.primaryMediaItem.copy(contentUri = uris.getValue(id).toString()))
        }
        viewModel.setItemsForTesting(listOf(item(1L, "Camera"), item(2L, "WhatsApp Images"), item(3L, "Screenshots")))
        viewModel.selectCollection(collection())
        viewModel.toggleFolder("Camera")
        advanceUntilIdle()

        val banner = viewModel.collectionBanner.value!!
        assertEquals(setOf(1L), banner.missing.map { it.mediaItem.id }.toSet())
        assertEquals(listOf("Camera"), banner.folders)

        var count = -1
        viewModel.uploadCollectionMissing(context) { count = it }
        advanceUntilIdle()
        assertEquals(1, count)
        assertEquals(listOf(uris.getValue(1L).toString()), enqueued)
    }

    @Test
    fun testBannerWithoutFolderChipKeepsSettingsFolders() = runTest(testDispatcher) {
        galleryPrefs().edit().clear().commit()
        GalleryFolderPrefs.write(
            galleryPrefs(),
            com.branchdam.mobile.ui.settings.GalleryFolderSelection(folders = setOf("Camera"), noneSelected = false),
        )
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        viewModel.setItemsForTesting(
            listOf(collectionFolderItem(1L, "Camera"), collectionFolderItem(2L, "WhatsApp Images"), collectionFolderItem(3L, "Screenshots"))
        )
        viewModel.selectCollection(collection())
        advanceUntilIdle()
        val banner = viewModel.collectionBanner.value!!
        assertEquals(setOf(1L), banner.missing.map { it.mediaItem.id }.toSet())
        assertTrue(banner.folders.isEmpty())
    }

    @Test
    fun testBannerFolderChipMatchesCaseInsensitively() = runTest(testDispatcher) {
        val viewModel = freshViewModel()
        viewModel.setItemsForTesting(listOf(collectionFolderItem(1L, "Camera"), collectionFolderItem(2L, "WhatsApp Images")))
        viewModel.selectCollection(collection())
        viewModel.toggleFolder("camera")
        advanceUntilIdle()
        assertEquals(setOf(1L), viewModel.collectionBanner.value!!.missing.map { it.mediaItem.id }.toSet())
    }

    @Test
    fun testConfirmTextNamesFolderFilter() = runTest(testDispatcher) {
        val viewModel = freshViewModel()
        viewModel.setItemsForTesting(listOf(collectionFolderItem(1L, "Camera"), collectionFolderItem(2L, "WhatsApp Images")))
        viewModel.selectCollection(collection())
        advanceUntilIdle()
        val resources = ApplicationProvider.getApplicationContext<android.content.Context>().resources
        val plain = com.branchdam.mobile.ui.gallery.collectionUploadConfirmText(
            resources, viewModel.collectionBanner.value!!, "2 B",
        )
        assertFalse(plain.contains("Camera"))

        viewModel.toggleFolder("Camera")
        advanceUntilIdle()
        val text = com.branchdam.mobile.ui.gallery.collectionUploadConfirmText(
            resources, viewModel.collectionBanner.value!!, "1 B",
        )
        assertEquals("Upload 1 item (1 B) from Camera that is not backed up yet?", text)
    }

    @Test
    fun testUploadCollectionMissingUploadsExactlyTheBannerItems() = runTest(testDispatcher) {
        val viewModel = freshViewModel()
        val uris = (1L..4L).associateWith { Uri.parse("content://media/external/images/media/$it") }
        val context = contextWithMockResolver(uris.values.associateWith { "BYTES".toByteArray() })
        val enqueued = mutableListOf<String>()
        var nextId = 10L
        GalleryViewModel.enqueueMedia = { _, _, _, localId, _ -> enqueued += localId; nextId++ }
        fun item(id: Long, millis: Long, status: String) = statusItem(id, millis, status).let {
            it.copy(primaryMediaItem = it.primaryMediaItem.copy(contentUri = uris.getValue(id).toString()))
        }
        viewModel.setItemsForTesting(
            listOf(
                item(1L, berlinMillis(8, 11), "NOT_ENQUEUED"),
                item(2L, berlinMillis(8, 12), "FAILED"),
                item(3L, berlinMillis(8, 13), "COMPLETED"),
                item(4L, berlinMillis(9, 1), "NOT_ENQUEUED"),
            )
        )
        viewModel.selectCollection(collection())
        advanceUntilIdle()

        var count = -1
        viewModel.uploadCollectionMissing(context) { count = it }
        advanceUntilIdle()

        assertEquals(2, count)
        assertEquals(setOf(uris.getValue(1L).toString(), uris.getValue(2L).toString()), enqueued.toSet())
        // They are pending now, so nothing is left to upload.
        assertEquals(0, viewModel.collectionBanner.value!!.count)
    }

    @Test
    fun testOpenEndedCollectionsHaveOpenBounds() = runTest(testDispatcher) {
        val viewModel = freshViewModel()
        viewModel.setItemsForTesting(
            listOf(
                dayItem(1L, berlinMillis(1, 1)),
                dayItem(2L, berlinMillis(8, 10, 0, 0)),
                dayItem(3L, berlinMillis(12, 31)),
            )
        )
        viewModel.selectCollection(collection(to = ""))
        advanceUntilIdle()
        assertEquals(setOf(2L, 3L), viewModel.displayedItems.value.map { it.mediaItem.id }.toSet())

        viewModel.selectCollection(collection(from = ""))
        advanceUntilIdle()
        assertEquals(setOf(1L, 2L), viewModel.displayedItems.value.map { it.mediaItem.id }.toSet())

        // Persisted with its open end.
        val second = GalleryViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        assertEquals(viewModel.dateRange.value, second.dateRange.value)
        assertEquals(7L, second.selectedCollection.value?.id)
    }

    @Test
    fun testCollectionsWithoutUsableDatesCannotBeSelected() = runTest(testDispatcher) {
        val viewModel = freshViewModel()
        for (c in listOf(collection(from = "", to = ""), collection(queryValid = false), collection(from = "garbage"))) {
            assertFalse(c.hasDateRange)
            viewModel.selectCollection(c)
            assertNull(viewModel.selectedCollection.value)
            assertNull(viewModel.dateRange.value)
        }
    }

    @Test
    fun testManualDateRangeAndClearFiltersDropTheCollection() = runTest(testDispatcher) {
        val viewModel = freshViewModel()
        viewModel.selectCollection(collection())
        assertNotNull(viewModel.selectedCollection.value)

        val manual = GalleryDateRange.ofLocalDays(
            java.time.LocalDate.of(2026, 7, 1), java.time.LocalDate.of(2026, 7, 2), berlinZone,
        )
        viewModel.setDateRange(manual)
        advanceUntilIdle()
        assertNull(viewModel.selectedCollection.value)
        assertNull(viewModel.collectionBanner.value)
        assertEquals(manual, viewModel.dateRange.value)
        assertNull(GalleryViewModel(ApplicationProvider.getApplicationContext()).selectedCollection.value)

        viewModel.selectCollection(collection())
        viewModel.clearFilters()
        assertNull(viewModel.selectedCollection.value)
        assertNull(viewModel.dateRange.value)
        assertNull(GalleryViewModel(ApplicationProvider.getApplicationContext()).selectedCollection.value)
    }

    @Test
    fun testLoadCollectionsMapsServerErrors() = runTest(testDispatcher) {
        val viewModel = freshViewModel()
        try {
            val list = listOf(collection())
            GalleryViewModel.listCollections = { list }
            viewModel.loadCollections()
            advanceUntilIdle()
            assertEquals(CollectionsState.Loaded(list), viewModel.collectionsState.value)

            GalleryViewModel.listCollections = { throw RuntimeException("branchdam: SERVER_UNSUPPORTED: no route") }
            viewModel.loadCollections()
            advanceUntilIdle()
            assertEquals(CollectionsState.Unsupported, viewModel.collectionsState.value)

            GalleryViewModel.listCollections = { throw RuntimeException("branchdam: AUTH_FAILED: http error 401") }
            viewModel.loadCollections()
            advanceUntilIdle()
            assertEquals(CollectionsState.AuthFailed, viewModel.collectionsState.value)

            GalleryViewModel.listCollections = { throw RuntimeException("branchdam: NETWORK_ERROR: down") }
            viewModel.loadCollections()
            advanceUntilIdle()
            assertTrue(viewModel.collectionsState.value is CollectionsState.Failed)
        } finally {
            GalleryViewModel.listCollections = EngineHolder::listServerCollections
        }
    }

    @Test
    fun testParseServerCollectionsReadsTheBindingJson() {
        val parsed = parseServerCollections(
            """[{"id":7,"name":"Lisbon trip","shared":true,"capturedFrom":"2026-08-10T00:00:00+02:00",""" +
                """"capturedTo":"2026-08-25T00:00:00+02:00","hasOtherFilters":true,"queryValid":true},""" +
                """{"id":8,"name":"Empty","shared":false,"capturedFrom":"","capturedTo":"","hasOtherFilters":false,"queryValid":false}]"""
        )
        assertEquals(listOf(collection(), ServerCollection(8L, "Empty", false, "", "", false, false)), parsed)
        assertTrue(parseServerCollections("[]").isEmpty())
    }

    @Test
    fun testFormatCollectionDates() {
        val us = java.util.Locale.US
        fun fmt(range: GalleryDateRange) =
            formatCollectionDates(range, berlinZone, us, { "from $it" }, { "until $it" })
        fun days(a: java.time.LocalDate, b: java.time.LocalDate) = GalleryDateRange.ofLocalDays(a, b, berlinZone)
        fun d(m: Int, day: Int, y: Int = 2026) = java.time.LocalDate.of(y, m, day)

        assertEquals("Aug 10 – 24", fmt(collection().toDateRange()!!))
        assertEquals("Aug 28 – Sep 3", fmt(days(d(8, 28), d(9, 3))))
        assertEquals("Dec 30, 2026 – Jan 2, 2027", fmt(days(d(12, 30), d(1, 2, 2027))))
        assertEquals("Aug 10", fmt(days(d(8, 10), d(8, 10))))
        assertEquals("from Aug 10, 2026", fmt(collection(to = "").toDateRange()!!))
        assertEquals("until Aug 24, 2026", fmt(collection(from = "").toDateRange()!!))
    }

    @Test
    fun testUploadSelectedItems_clearsSelectionAndMarksPendingBeforeEnqueueCompletes() = runTest(testDispatcher) {
        val gate = CompletableDeferred<Unit>()
        val injectedScope = CoroutineScope(SupervisorJob() + testDispatcher)
        try {
            GalleryViewModel.appScope = injectedScope
            GalleryViewModel.triggerImmediateSync = {}
            GalleryViewModel.enqueueItemSuspending = { _, _, _ ->
                gate.await()
                true
            }

            val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
            val items = listOf(galleryItem(1L), galleryItem(2L))
            viewModel.setItemsForTesting(items)
            viewModel.toggleSelection(1L)
            viewModel.toggleSelection(2L)

            var callbackCount = -1
            viewModel.uploadSelectedItems(ApplicationProvider.getApplicationContext()) { callbackCount = it }

            assertTrue("selection must clear immediately", viewModel.selectedItemIds.value.isEmpty())
            assertTrue("items must be marked PENDING immediately", viewModel.items.value.all { it.backupStatus == "PENDING" })
            assertEquals(
                UploadBatchProgress(completed = 0, total = 2, succeeded = 0, failed = 0, isDone = false),
                viewModel.uploadBatchProgress.value,
            )

            runCurrent()
            assertEquals("callback must wait until batch finishes", -1, callbackCount)

            gate.complete(Unit)
            advanceUntilIdle()

            assertEquals(2, callbackCount)
            assertEquals(
                UploadBatchProgress(completed = 2, total = 2, succeeded = 2, failed = 0, isDone = true),
                viewModel.uploadBatchProgress.value,
            )
        } finally {
            injectedScope.cancel()
        }
    }

    @Test
    fun testUploadSelectedItems_capsConcurrencyAtThree() = runTest(testDispatcher) {
        val inFlight = AtomicInteger(0)
        val peak = AtomicInteger(0)
        val gates = (1L..8L).associateWith { CompletableDeferred<Unit>() }
        val injectedScope = CoroutineScope(SupervisorJob() + testDispatcher)
        try {
            GalleryViewModel.appScope = injectedScope
            GalleryViewModel.triggerImmediateSync = {}
            GalleryViewModel.enqueueItemSuspending = { _, item, _ ->
                val cur = inFlight.incrementAndGet()
                peak.updateAndGet { prev -> maxOf(prev, cur) }
                try {
                    gates.getValue(item.mediaItem.id).await()
                    true
                } finally {
                    inFlight.decrementAndGet()
                }
            }

            val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
            val items = (1L..8L).map { galleryItem(it) }
            viewModel.setItemsForTesting(items)
            items.forEach { viewModel.toggleSelection(it.mediaItem.id) }

            var callbackCount = -1
            viewModel.uploadSelectedItems(ApplicationProvider.getApplicationContext()) { callbackCount = it }
            runCurrent()

            assertEquals("at most 3 enqueues may be in flight at once", 3, peak.get())
            assertEquals(3, inFlight.get())

            gates.values.forEach { it.complete(Unit) }
            advanceUntilIdle()

            assertEquals(3, peak.get())
            assertEquals(8, callbackCount)
        } finally {
            injectedScope.cancel()
        }
    }

    @Test
    fun testUploadSelectedItems_failedItemRestoresPreviousStatusAndCountsFailure() = runTest(testDispatcher) {
        val injectedScope = CoroutineScope(SupervisorJob() + testDispatcher)
        try {
            GalleryViewModel.appScope = injectedScope
            GalleryViewModel.triggerImmediateSync = {}
            GalleryViewModel.enqueueItemSuspending = { _, item, _ ->
                item.mediaItem.id != 2L
            }

            val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
            advanceUntilIdle()
            val items = listOf(
                galleryItem(1L).copy(backupStatus = "NOT_ENQUEUED"),
                galleryItem(2L).copy(backupStatus = "FAILED"),
                galleryItem(3L).copy(backupStatus = "NOT_ENQUEUED"),
            )
            viewModel.setItemsForTesting(items)
            items.forEach { viewModel.toggleSelection(it.mediaItem.id) }

            var callbackCount = -1
            viewModel.uploadSelectedItems(ApplicationProvider.getApplicationContext()) { callbackCount = it }
            advanceUntilIdle()

            assertEquals(2, callbackCount)
            val byId = viewModel.items.value.associateBy { it.mediaItem.id }
            assertEquals("PENDING", byId.getValue(1L).backupStatus)
            assertEquals("FAILED", byId.getValue(2L).backupStatus)
            assertEquals("PENDING", byId.getValue(3L).backupStatus)
            assertEquals(
                UploadBatchProgress(completed = 3, total = 3, succeeded = 2, failed = 1, isDone = true),
                viewModel.uploadBatchProgress.value,
            )
        } finally {
            injectedScope.cancel()
        }
    }

    @Test
    fun testUploadSelectedItems_triggersSyncAfterFirstSuccess() = runTest(testDispatcher) {
        val gates = (1L..3L).associateWith { CompletableDeferred<Unit>() }
        val syncCalls = AtomicInteger(0)
        val injectedScope = CoroutineScope(SupervisorJob() + testDispatcher)
        try {
            GalleryViewModel.appScope = injectedScope
            GalleryViewModel.triggerImmediateSync = { syncCalls.incrementAndGet() }
            GalleryViewModel.enqueueItemSuspending = { _, item, _ ->
                gates.getValue(item.mediaItem.id).await()
                true
            }

            val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
            val items = (1L..3L).map { galleryItem(it) }
            viewModel.setItemsForTesting(items)
            items.forEach { viewModel.toggleSelection(it.mediaItem.id) }

            viewModel.uploadSelectedItems(ApplicationProvider.getApplicationContext()) {}
            runCurrent()
            assertEquals("sync must not fire before any success", 0, syncCalls.get())

            gates.getValue(1L).complete(Unit)
            runCurrent()
            assertEquals("sync must fire after the first success", 1, syncCalls.get())

            gates.getValue(2L).complete(Unit)
            runCurrent()
            assertEquals("sync must not fire again mid-batch", 1, syncCalls.get())

            gates.getValue(3L).complete(Unit)
            advanceUntilIdle()
            assertEquals("final sync call fires after batch finishes", 2, syncCalls.get())
        } finally {
            injectedScope.cancel()
        }
    }

    @Test
    fun testUploadSelectedItems_survivesViewModelOnCleared() = runTest(testDispatcher) {
        val gate = CompletableDeferred<Unit>()
        val enqueuedIds = mutableListOf<Long>()
        val syncCalls = AtomicInteger(0)
        val injectedScope = CoroutineScope(SupervisorJob() + testDispatcher)
        try {
            GalleryViewModel.appScope = injectedScope
            GalleryViewModel.triggerImmediateSync = { syncCalls.incrementAndGet() }
            GalleryViewModel.enqueueItemSuspending = { _, item, _ ->
                gate.await()
                synchronized(enqueuedIds) { enqueuedIds.add(item.mediaItem.id) }
                true
            }

            val app = ApplicationProvider.getApplicationContext<android.app.Application>()
            val store = androidx.lifecycle.ViewModelStore()
            val provider = androidx.lifecycle.ViewModelProvider(
                store,
                androidx.lifecycle.ViewModelProvider.AndroidViewModelFactory.getInstance(app),
            )
            val viewModel = provider[GalleryViewModel::class.java]
            advanceUntilIdle()
            val items = listOf(galleryItem(1L), galleryItem(2L))
            viewModel.setItemsForTesting(items)
            items.forEach { viewModel.toggleSelection(it.mediaItem.id) }

            var callbackCount = -1
            viewModel.uploadSelectedItems(app) { callbackCount = it }
            runCurrent()

            store.clear()

            gate.complete(Unit)
            advanceUntilIdle()

            assertEquals(setOf(1L, 2L), enqueuedIds.toSet())
            assertEquals(2, callbackCount)
            assertEquals(2, syncCalls.get())
        } finally {
            injectedScope.cancel()
        }
    }
}
