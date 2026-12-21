import android.content.Context
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.BranchDamKeys
import com.branchdam.mobile.ui.gallery.GalleryBackupStatus
import com.branchdam.mobile.ui.gallery.GalleryViewModel
import com.branchdam.mobile.ui.settings.GalleryFolderPrefs
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class GalleryViewModelBannerTest : GalleryViewModelTestSupport() {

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
}
