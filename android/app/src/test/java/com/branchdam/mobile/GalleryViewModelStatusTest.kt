import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.observer.MediaItem
import com.branchdam.mobile.ui.gallery.GalleryBackupStatus
import com.branchdam.mobile.ui.gallery.GalleryViewModel
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceUntilIdle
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

    private fun sameNameMedia(id: Long, folder: String, name: String = "IMG_0001.JPG") = MediaItem(
        id = id, contentUri = "content://media/$id",
        filePath = "/sdcard/$folder/$name", displayName = name,
        mimeType = if (name.endsWith(".dng")) "image/x-adobe-dng" else "image/jpeg",
        sizeBytes = 1_000L, dateTakenUnix = id, isRaw = name.endsWith(".dng"), folderName = folder,
    )

    @Test
    fun testSameFilenameDoesNotShareBackupStatus() = runTest(testDispatcher) {
        val uploaded = mutableListOf<Long>()
        GalleryViewModel.triggerImmediateSync = {}
        GalleryViewModel.enqueueItemSuspending = { _, item, _ -> uploaded.add(item.mediaItem.id) }
        val viewModel = freshViewModel()
        // A filename key in the map must be ignored, for status and server state alike.
        val (items, _) = viewModel.processMediaItems(
            listOf(sameNameMedia(1L, "Camera"), sameNameMedia(2L, "Other")),
            mapOf("content://media/1" to "COMPLETED", "IMG_0001.JPG" to "COMPLETED"),
            mapOf("IMG_0001.JPG" to "trashed"),
        )
        assertEquals(listOf("COMPLETED", "NOT_ENQUEUED"), items.map { it.backupStatus })
        assertEquals(listOf("", ""), items.map { it.serverState })

        viewModel.setItemsForTesting(items)
        viewModel.toggleStatus(GalleryBackupStatus.NOT_BACKED_UP)
        advanceUntilIdle()
        assertEquals(listOf(2L), viewModel.displayedItems.value.map { it.mediaItem.id })

        viewModel.selectAll()
        viewModel.uploadSelectedItems(ApplicationProvider.getApplicationContext()) {}
        advanceUntilIdle()
        assertEquals(listOf(2L), uploaded)
    }

    @Test
    fun testRawJpegPairDoesNotTakeStatusFromFilename() = runTest(testDispatcher) {
        val viewModel = freshViewModel()
        val (items, _) = viewModel.processMediaItems(
            listOf(
                sameNameMedia(1L, "Camera", "PXL_1.jpg"),
                sameNameMedia(2L, "Camera", "PXL_1.dng"),
            ),
            mapOf("PXL_1.jpg" to "COMPLETED", "PXL_1.dng" to "COMPLETED"),
        )
        assertEquals("RAW+JPEG", items.single().lineageStatus)
        assertEquals("NOT_ENQUEUED", items.single().backupStatus)
    }

    @Test
    fun testMotionPhotoVideoCountsTowardsBackupStatus() = runTest(testDispatcher) {
        val viewModel = freshViewModel()
        val photo = sameNameMedia(1L, "Camera", "PXL_1.jpg")
        val video = "${photo.contentUri}/microvideo"
        // photo, video (null: no entry), expected
        val cases = listOf(
            Triple("COMPLETED", "FAILED", "FAILED"),
            Triple("COMPLETED", null, "COMPLETED"),
            Triple("COMPLETED", "PENDING", "PENDING"),
            Triple("COMPLETED", "COMPLETED", "COMPLETED"),
            Triple("OFFLOADED", "COMPLETED", "OFFLOADED"),
            Triple("PENDING", "COMPLETED", "PENDING"),
        )
        for ((photoStatus, videoStatus, expected) in cases) {
            val statuses = buildMap {
                put(photo.contentUri, photoStatus)
                videoStatus?.let { put(video, it) }
            }
            val item = viewModel.processMediaItems(listOf(photo), statuses).first.single()
            assertEquals("photo=$photoStatus video=$videoStatus", expected, item.backupStatus)
        }
    }

    @Test
    fun testRawCompanionVideoCountsTowardsPairStatus() = runTest(testDispatcher) {
        val viewModel = freshViewModel()
        val jpeg = sameNameMedia(1L, "Camera", "PXL_1.jpg")
        val raw = sameNameMedia(2L, "Camera", "PXL_1.dng")
        val (items, _) = viewModel.processMediaItems(
            listOf(jpeg, raw),
            mapOf(
                jpeg.contentUri to "COMPLETED",
                raw.contentUri to "COMPLETED",
                "${raw.contentUri}/microvideo" to "FAILED",
            ),
        )
        assertEquals("FAILED", items.single().backupStatus)
    }
}
