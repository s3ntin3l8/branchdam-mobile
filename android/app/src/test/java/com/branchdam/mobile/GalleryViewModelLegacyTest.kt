import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.BranchDamKeys
import com.branchdam.mobile.ui.gallery.GalleryBackupStatus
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
internal class GalleryViewModelLegacyTest : GalleryViewModelTestSupport() {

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
}
