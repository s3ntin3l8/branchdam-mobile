import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.observer.MediaItem
import com.branchdam.mobile.ui.gallery.GalleryBackupStatus
import com.branchdam.mobile.ui.gallery.GalleryItem
import com.branchdam.mobile.ui.gallery.GalleryMediaType
import com.branchdam.mobile.ui.gallery.GalleryViewModel
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
internal class GalleryViewModelFilterTest : GalleryViewModelTestSupport() {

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
}
