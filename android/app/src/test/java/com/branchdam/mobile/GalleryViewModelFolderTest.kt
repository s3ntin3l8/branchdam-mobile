import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.BranchDamKeys
import com.branchdam.mobile.observer.MediaItem
import com.branchdam.mobile.ui.gallery.GalleryItem
import com.branchdam.mobile.ui.gallery.GalleryMediaType
import com.branchdam.mobile.ui.gallery.GalleryViewModel
import com.branchdam.mobile.ui.settings.GalleryFolderPrefs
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
internal class GalleryViewModelFolderTest : GalleryViewModelTestSupport() {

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
}
