import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.observer.MediaItem
import com.branchdam.mobile.ui.gallery.SelectedCollection
import com.branchdam.mobile.ui.gallery.GalleryItem
import com.branchdam.mobile.ui.gallery.GalleryViewModel
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
internal class GalleryViewModelSelectionTest : GalleryViewModelTestSupport() {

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
}
