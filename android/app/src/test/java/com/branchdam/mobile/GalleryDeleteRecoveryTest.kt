import android.Manifest
import android.app.Application
import android.app.PendingIntent
import android.content.Intent
import android.content.IntentSender
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.triage.GalleryDeleteJournal
import com.branchdam.mobile.triage.MediaStoreDeleter
import com.branchdam.mobile.triage.MediaStoreStamp
import com.branchdam.mobile.triage.canProveDeletion
import com.branchdam.mobile.ui.gallery.GalleryViewModel
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * A gallery delete survives the process dying behind the system dialog: it is
 * on record before the dialog, and a later start reports what is gone.
 */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
internal class GalleryDeleteRecoveryTest : GalleryViewModelTestSupport() {

    private val app: Application get() = ApplicationProvider.getApplicationContext()
    private val sent = mutableListOf<Pair<String, String>>()
    private val gone = mutableSetOf<String>()
    private var stamp = MediaStoreStamp("v1", setOf("external_primary"))
    private var syncs = 0

    private val first = "content://images/1"
    private val second = "content://images/2"

    @Before
    fun seams() {
        val sender: IntentSender = PendingIntent.getActivity(
            app, 0, Intent("test.CONFIRM_DELETE"), PendingIntent.FLAG_IMMUTABLE,
        ).intentSender
        GalleryViewModel.deleterFactory = {
            MediaStoreDeleter(sdkInt = 34, directDelete = { error("unused") }, createDeleteRequest = { sender })
        }
        GalleryViewModel.isDownloadedCopy = { false }
        GalleryViewModel.enqueueDeleteEvent = { uri, scope -> sent += uri to scope; "event-id" }
        GalleryViewModel.currentMediaStoreStamp = { stamp }
        GalleryViewModel.deletedMediaVolume = { _, _ -> "external_primary" }
        GalleryViewModel.deletedMediaMayExist = { _, uri -> uri !in gone }
        GalleryViewModel.triggerImmediateSync = { syncs++ }
        grantFullAccess()
    }

    private fun grantFullAccess() = shadowOf(app).grantPermissions(
        Manifest.permission.READ_MEDIA_IMAGES,
        Manifest.permission.READ_MEDIA_VIDEO,
    )

    private fun journal() = GalleryDeleteJournal(galleryPrefs())

    private fun recover() = GalleryViewModel.recoverInterruptedDeletes(app)

    /** Selects two items, asks to delete them and stops at the system dialog. */
    private fun TestScope.deleteUpToTheDialog(store: ViewModelStore = ViewModelStore()): GalleryViewModel {
        val viewModel = ViewModelProvider(store, ViewModelProvider.AndroidViewModelFactory(app))[GalleryViewModel::class.java]
        advanceUntilIdle()
        viewModel.setItemsForTesting(listOf(galleryItem(1L), galleryItem(2L)))
        viewModel.toggleSelection(1L)
        viewModel.toggleSelection(2L)
        viewModel.deleteSelectedItems(app, alsoOnServer = true) {}
        advanceUntilIdle()
        assertNotNull(viewModel.pendingDeleteConsent.value)
        return viewModel
    }

    private fun processDeath() = GalleryDeleteJournal.forgetInFlightForTesting()

    @Test
    fun aRecreatedViewModelReportsWhatTheDialogDeleted() = runTest(testDispatcher) {
        deleteUpToTheDialog()
        processDeath()
        gone += first

        val recreated = GalleryViewModel(app)
        advanceUntilIdle()
        // The restored activity still gets the dialog's result; nothing owns it.
        recreated.onDeleteConsentResult(approved = true)
        advanceUntilIdle()
        recover()

        assertEquals(listOf(first to "everywhere"), sent)
        assertEquals(1, syncs)
        // The item that still exists is discarded, so nothing is left.
        assertTrue(journal().interrupted().isEmpty())
        recover()
        assertEquals(1, sent.size)
    }

    @Test
    fun aClearedViewModelHandsItsDeleteToRecovery() = runTest(testDispatcher) {
        val store = ViewModelStore()
        deleteUpToTheDialog(store)
        gone += listOf(first, second)

        recover()
        assertTrue("a live operation is not recovered", sent.isEmpty())

        store.clear()
        recover()
        assertEquals(listOf(first to "everywhere", second to "everywhere"), sent)
    }

    @Test
    fun anAnsweredDialogLeavesNothingToRecover() = runTest(testDispatcher) {
        val declined = deleteUpToTheDialog()
        declined.onDeleteConsentResult(approved = false)
        advanceUntilIdle()
        processDeath()
        assertTrue(journal().interrupted().isEmpty())

        val approved = deleteUpToTheDialog()
        approved.onDeleteConsentResult(approved = true)
        advanceUntilIdle()
        processDeath()
        assertTrue(journal().interrupted().isEmpty())
        assertEquals(2, sent.size)
    }

    @Test
    fun aHiddenPhotoIsNotTakenForADeletedOne() = runTest(testDispatcher) {
        deleteUpToTheDialog()
        processDeath()
        gone += listOf(first, second)
        shadowOf(app).denyPermissions(Manifest.permission.READ_MEDIA_VIDEO)

        recover()
        assertTrue(sent.isEmpty())
        assertEquals(2, journal().interrupted().size)

        grantFullAccess()
        stamp = stamp.copy(volumes = emptySet())
        recover()
        assertTrue("its volume is not mounted", sent.isEmpty())
        assertEquals(2, journal().interrupted().size)
    }

    @Test
    fun anAbsentVolumeHoldsBackOnlyItsOwnPhotos() = runTest(testDispatcher) {
        stamp = stamp.copy(volumes = setOf("external_primary", "1234-abcd"))
        GalleryViewModel.deletedMediaVolume = { _, uri -> if (uri == first) "external_primary" else "1234-abcd" }
        // An ejected volume makes MediaStore throw rather than answer.
        GalleryViewModel.deletedMediaMayExist = { _, uri ->
            require(uri == first || "1234-abcd" in stamp.volumes) { "Volume not found" }
            uri !in gone
        }
        deleteUpToTheDialog()
        processDeath()
        gone += listOf(first, second)
        stamp = stamp.copy(volumes = setOf("external_primary"))

        recover()
        assertEquals(listOf(first to "everywhere"), sent)
        assertEquals(listOf(second), journal().interrupted().map { it.contentUri })

        stamp = stamp.copy(volumes = setOf("external_primary", "1234-abcd"))
        recover()
        assertEquals(listOf(first to "everywhere", second to "everywhere"), sent)
        assertTrue(journal().interrupted().isEmpty())
    }

    @Test
    fun aPhotoOfUnknownVolumeWaitsForAllOfThem() = runTest(testDispatcher) {
        stamp = stamp.copy(volumes = setOf("external_primary", "1234-abcd"))
        GalleryViewModel.deletedMediaVolume = { _, _ -> null }
        deleteUpToTheDialog()
        processDeath()
        gone += listOf(first, second)
        stamp = stamp.copy(volumes = setOf("external_primary"))

        recover()

        assertTrue(sent.isEmpty())
        assertEquals(2, journal().interrupted().size)
    }

    @Test
    fun aFailedExistenceCheckKeepsTheRecord() = runTest(testDispatcher) {
        deleteUpToTheDialog()
        processDeath()
        GalleryViewModel.deletedMediaMayExist = { _, _ -> throw IllegalArgumentException("Volume not found") }

        recover()

        assertTrue(sent.isEmpty())
        assertEquals(2, journal().interrupted().size)
    }

    @Test
    fun aRebuiltMediaStoreDropsTheRecord() = runTest(testDispatcher) {
        deleteUpToTheDialog()
        processDeath()
        gone += listOf(first, second)
        stamp = stamp.copy(version = "v2")

        recover()

        assertTrue(sent.isEmpty())
        assertTrue(journal().interrupted().isEmpty())
    }

    @Test
    fun recoveryKeepsTheSavedCopyException() = runTest(testDispatcher) {
        deleteUpToTheDialog()
        processDeath()
        gone += listOf(first, second)
        val forgotten = mutableListOf<String>()
        GalleryViewModel.forgetDownloadedMedia = { forgotten += it }
        GalleryViewModel.isDownloadedCopy = { uri ->
            if (uri == second) throw IllegalStateException("engine not initialized")
            true
        }

        recover()

        assertTrue(sent.isEmpty())
        assertEquals(listOf(first), forgotten)
        assertEquals(listOf(second), journal().interrupted().map { it.contentUri })
    }

    @Test
    fun anEventTheEngineRefusesIsRetried() = runTest(testDispatcher) {
        GalleryViewModel.enqueueDeleteEvent = { _, _ -> "" }
        val viewModel = deleteUpToTheDialog()
        viewModel.onDeleteConsentResult(approved = true)
        advanceUntilIdle()
        gone += listOf(first, second)
        assertEquals(2, journal().interrupted().size)

        GalleryViewModel.enqueueDeleteEvent = { uri, scope -> sent += uri to scope; "event-id" }
        recover()

        assertEquals(listOf(first to "everywhere", second to "everywhere"), sent)
        assertTrue(journal().interrupted().isEmpty())
    }

    @Test
    fun onlyBothMediaPermissionsProveADeletion() {
        assertFalse(canProveDeletion(34) { it == Manifest.permission.READ_MEDIA_IMAGES })
        assertFalse(canProveDeletion(34) { it == Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED })
        assertTrue(canProveDeletion(30) { it == Manifest.permission.READ_EXTERNAL_STORAGE })
    }
}
