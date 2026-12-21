import com.branchdam.mobile.ui.gallery.GalleryBackupStatus
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
internal class GalleryViewModelStatusTest : GalleryViewModelTestSupport() {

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
}
