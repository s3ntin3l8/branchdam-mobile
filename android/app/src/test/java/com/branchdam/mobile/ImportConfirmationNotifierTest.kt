package com.branchdam.mobile

import android.app.Application
import android.app.NotificationChannel
import android.app.NotificationManager
import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.observer.CaptureTime
import com.branchdam.mobile.observer.MediaItem
import com.branchdam.mobile.service.ImportConfirmationNotifier
import com.branchdam.mobile.service.toMediaItem
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * The confirmation flow's pending and skipped items live in the core's
 * pending_import table. Without the native library EngineHolder serves
 * the same contract from [MockPendingImportStore], which these tests
 * drive.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ImportConfirmationNotifierTest {

    @Before
    fun setUp() {
        EngineHolder.mockPendingImports.clear()
        EngineHolder.mockPendingImports.clock = { 1_700_000_000L }
    }

    private fun item(id: Long, takenAt: Long = 1_700_000_000L + id) = MediaItem(
        id = id,
        contentUri = "content://media/external/images/media/$id",
        filePath = "/storage/emulated/0/DCIM/Camera/IMG_$id.JPG",
        displayName = "IMG_$id.JPG",
        mimeType = "image/jpeg",
        sizeBytes = 1024L * id,
        dateTakenUnix = takenAt,
        isRaw = false
    )

    @Test
    fun testConstants() {
        assertEquals("branchdam_import_channel", ImportConfirmationNotifier.CHANNEL_ID)
        assertEquals(4101, ImportConfirmationNotifier.NOTIFICATION_ID)
        assertEquals("branchdam_auto_import_camera_roll", ImportConfirmationNotifier.KEY_AUTO_IMPORT)
        assertEquals("com.branchdam.mobile.action.IMPORT_NOW", ImportConfirmationNotifier.ACTION_IMPORT_NOW)
        assertEquals("com.branchdam.mobile.action.LATER", ImportConfirmationNotifier.ACTION_LATER)
        assertEquals("com.branchdam.mobile.action.SKIP", ImportConfirmationNotifier.ACTION_SKIP)
    }

    @Test
    fun testStagingRecordsTheResolvedCaptureTimeForPhotosWithoutDateTaken() {
        // The JVM has no native core: stand in for the Go parser (tested in core/capturetime).
        val originalParser = CaptureTime.filenameParser
        CaptureTime.filenameParser = CaptureTime.FilenameParser { name, _ ->
            if (name == "IMG-20260817-WA0002.jpg") 1_786_968_000L else 0L // 2026-08-17 12:00 UTC
        }
        try {
            // A name the filename parser does not match, so only DATE_ADDED can supply the date.
            val noExif = MediaItem(
                id = 7L,
                contentUri = "content://media/external/images/media/7",
                filePath = "/Download/photo.jpg",
                displayName = "photo.jpg",
                mimeType = "image/jpeg",
                sizeBytes = 10L,
                dateTakenUnix = 0L,
                dateAddedUnix = 1_800_000_000L,
                isRaw = false,
            )
            // A filename date wins over DATE_ADDED.
            val whatsApp = noExif.copy(
                id = 8L,
                contentUri = "content://media/external/images/media/8",
                filePath = "/Download/IMG-20260817-WA0002.jpg",
                displayName = "IMG-20260817-WA0002.jpg",
            )
            ImportConfirmationNotifier.stagePendingItem(noExif)
            ImportConfirmationNotifier.stagePendingItem(whatsApp)

            val byId = ImportConfirmationNotifier.getPendingItems().associateBy { it.localId }
            val staged = byId.getValue(noExif.contentUri)
            assertEquals(1_800_000_000L, staged.capturedAtUnix)
            assertEquals(1_800_000_000L, staged.toMediaItem().captureUnix)
            val stagedWa = byId.getValue(whatsApp.contentUri)
            assertEquals(whatsApp.captureUnix, stagedWa.capturedAtUnix)
            assertTrue(stagedWa.capturedAtUnix != 1_800_000_000L)
            assertEquals(whatsApp.captureUnix, stagedWa.toMediaItem().captureUnix)
        } finally {
            CaptureTime.filenameParser = originalParser
        }
    }

    @Test
    fun testStagedItemsAreReadBackWithTheirMetadata() {
        assertEquals(EngineHolder.StageResult.STAGED, ImportConfirmationNotifier.stagePendingItem(item(2)))
        assertEquals(EngineHolder.StageResult.STAGED, ImportConfirmationNotifier.stagePendingItem(item(1)))

        val pending = ImportConfirmationNotifier.getPendingItems()
        assertEquals(listOf(item(1).contentUri, item(2).contentUri), pending.map { it.localId })
        val first = pending.first()
        assertEquals(item(1).filePath, first.localPath)
        assertEquals("IMG_1.JPG", first.filename)
        assertEquals("image/jpeg", first.mimeType)
        assertEquals(1024L, first.sizeBytes)
        assertEquals(item(1).dateTakenUnix, first.capturedAtUnix)
    }

    @Test
    fun testImportNowReadsPersistedItemsAndForgetsThemOnceQueued() {
        // Staged by an earlier process: nothing in the notifier holds them.
        ImportConfirmationNotifier.stagePendingItem(item(10))
        ImportConfirmationNotifier.stagePendingItem(item(11))

        val handled = ImportConfirmationNotifier.handleAction(
            context = null,
            action = ImportConfirmationNotifier.ACTION_IMPORT_NOW,
        )

        assertTrue(handled)
        assertTrue(
            "imported items must leave pending_import",
            ImportConfirmationNotifier.getPendingItems().isEmpty()
        )
        assertFalse(ImportConfirmationNotifier.isItemSuppressed(item(10).contentUri))
    }

    @Test
    fun testSkipSuppressesAndScansDoNotReofferTheItem() {
        ImportConfirmationNotifier.stagePendingItem(item(20))

        ImportConfirmationNotifier.handleAction(
            context = null,
            action = ImportConfirmationNotifier.ACTION_SKIP,
        )

        assertTrue(ImportConfirmationNotifier.isItemSuppressed(item(20).contentUri))
        assertTrue(ImportConfirmationNotifier.getPendingItems().isEmpty())
        assertEquals(
            "a skipped item must not be staged again by a later scan",
            EngineHolder.StageResult.SUPPRESSED,
            ImportConfirmationNotifier.stagePendingItem(item(20))
        )
        assertTrue(ImportConfirmationNotifier.getPendingItems().isEmpty())
    }

    @Test
    fun testActionOnlyAppliesToItemsStagedBeforeTheNotification() {
        EngineHolder.mockPendingImports.clock = { 100L }
        ImportConfirmationNotifier.stagePendingItem(item(30))
        EngineHolder.mockPendingImports.clock = { 200L }
        ImportConfirmationNotifier.stagePendingItem(item(31))

        // The user tapped Skip on a notification posted at t=150.
        ImportConfirmationNotifier.handleAction(
            context = null,
            action = ImportConfirmationNotifier.ACTION_SKIP,
            stagedBeforeUnix = 150L,
        )

        assertTrue(ImportConfirmationNotifier.isItemSuppressed(item(30).contentUri))
        assertFalse(
            "an item staged after the notification was posted must not be skipped",
            ImportConfirmationNotifier.isItemSuppressed(item(31).contentUri)
        )
        assertEquals(listOf(item(31).contentUri), ImportConfirmationNotifier.getPendingItems().map { it.localId })
    }

    @Test
    fun testInAppActionAppliesOnlyToTheShownRows() {
        val app = ApplicationProvider.getApplicationContext<Application>()
        ImportConfirmationNotifier.stagePendingItem(item(50))
        ImportConfirmationNotifier.stagePendingItem(item(51))
        // The notification announced both; the screen showed only one.
        ImportConfirmationNotifier.recordAnnounced(app, listOf(item(50).contentUri, item(51).contentUri))

        ImportConfirmationNotifier.handleAction(
            context = app,
            action = ImportConfirmationNotifier.ACTION_SKIP,
            shownIds = setOf(item(50).contentUri),
        )

        assertTrue(ImportConfirmationNotifier.isItemSuppressed(item(50).contentUri))
        assertEquals(listOf(item(51).contentUri), ImportConfirmationNotifier.getPendingItems().map { it.localId })
    }

    @Test
    fun testShownIdsRoundTripAndReadNullOnceCleared() {
        val app = ApplicationProvider.getApplicationContext<Application>()
        val key = ImportConfirmationNotifier.saveShownIds(app, listOf("a", "b"))
        assertEquals(setOf("a", "b"), ImportConfirmationNotifier.shownIds(app, key))
        ImportConfirmationNotifier.clearShownIds(app, key)
        assertNull(ImportConfirmationNotifier.shownIds(app, key))
    }

    @Test
    fun testNotificationsBlockedByTheAppSettingOrTheImportChannel() {
        val app = ApplicationProvider.getApplicationContext<Application>()
        val manager = app.getSystemService(NotificationManager::class.java)
        shadowOf(manager).setNotificationsEnabled(true)
        assertFalse(ImportConfirmationNotifier.areNotificationsBlocked(app))

        shadowOf(manager).setNotificationsEnabled(false)
        assertTrue(ImportConfirmationNotifier.areNotificationsBlocked(app))

        shadowOf(manager).setNotificationsEnabled(true)
        manager.createNotificationChannel(
            NotificationChannel(ImportConfirmationNotifier.CHANNEL_ID, "Import", NotificationManager.IMPORTANCE_NONE),
        )
        assertTrue(ImportConfirmationNotifier.areNotificationsBlocked(app))
    }

    @Test
    fun testManualSuppression() {
        val id = "content://media/external/images/media/42"
        assertFalse(ImportConfirmationNotifier.isItemSuppressed(id))
        assertTrue(ImportConfirmationNotifier.suppressItem(id))
        assertTrue(ImportConfirmationNotifier.isItemSuppressed(id))
    }

    @Test
    fun testPendingImportRebuildsTheMediaItemUploadStagingNeeds() {
        ImportConfirmationNotifier.stagePendingItem(item(77).copy(mimeType = "image/x-adobe-dng", displayName = "PXL_77.DNG"))
        val rebuilt = ImportConfirmationNotifier.getPendingItems().single().toMediaItem()

        // UploadStaging names the staged copy after the MediaStore row ID.
        assertEquals(77L, rebuilt.id)
        assertEquals(item(77).contentUri, rebuilt.contentUri)
        assertEquals(item(77).filePath, rebuilt.filePath)
        assertEquals("PXL_77.DNG", rebuilt.displayName)
        assertEquals(item(77).dateTakenUnix, rebuilt.dateTakenUnix)
        assertTrue(rebuilt.isRaw)
    }
}
