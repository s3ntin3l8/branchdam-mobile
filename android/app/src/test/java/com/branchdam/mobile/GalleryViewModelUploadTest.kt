import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.observer.MediaItem
import com.branchdam.mobile.observer.UploadStaging
import com.branchdam.mobile.ui.gallery.GalleryItem
import com.branchdam.mobile.ui.gallery.GalleryViewModel
import com.branchdam.mobile.ui.gallery.UploadBatchProgress
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.test.runCurrent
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
internal class GalleryViewModelUploadTest : GalleryViewModelTestSupport() {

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
    fun testUploadCollectionMissingQueuesAFailedMotionVideoAgain() = runTest(testDispatcher) {
        val uri = Uri.parse("content://media/external/images/media/701")
        val context = contextWithMockResolver(mapOf(uri to motionPhotoBytes("VIDEO".toByteArray())))
        val videoId = "$uri/microvideo"
        val statuses = mutableMapOf(uri.toString() to "COMPLETED", videoId to "FAILED")
        val enqueued = mutableListOf<String>()
        var videoQueues = false
        GalleryViewModel.triggerImmediateSync = {}
        GalleryViewModel.enqueueMedia = { _, _, _, localId, _ ->
            enqueued += localId
            if (localId == videoId && !videoQueues) {
                0L
            } else {
                if (localId == videoId) statuses[videoId] = "PENDING"
                1L
            }
        }
        GalleryViewModel.enqueueLineageEvent = { _, _, _, _, _ -> "evt" }
        GalleryViewModel.mediaStatusProvider = { statuses[it] ?: "NOT_ENQUEUED" }
        val viewModel = freshViewModel()
        val photo = statusItem(701L, berlinMillis(8, 11), "COMPLETED").primaryMediaItem
            .copy(contentUri = uri.toString())
        viewModel.setItemsForTesting(viewModel.processMediaItems(listOf(photo), statuses).first)
        viewModel.selectCollection(collection())
        advanceUntilIdle()
        assertEquals("FAILED", viewModel.displayedItems.value.single().backupStatus)

        var count = -1
        viewModel.uploadCollectionMissing(context) { count = it }
        advanceUntilIdle()
        // The video was refused, so the item stays FAILED.
        assertEquals(0, count)
        assertEquals("FAILED", viewModel.displayedItems.value.single().backupStatus)

        videoQueues = true
        enqueued.clear()
        viewModel.uploadCollectionMissing(context) { count = it }
        advanceUntilIdle()
        assertEquals(1, count)
        assertEquals(listOf(uri.toString(), videoId), enqueued)
        assertEquals("PENDING", viewModel.displayedItems.value.single().backupStatus)
    }
    @Test
    fun testUploadCollectionMissingQueuesAFailedRawCompanionVideoAgain() = runTest(testDispatcher) {
        val jpegUri = Uri.parse("content://media/external/images/media/702")
        val rawUri = Uri.parse("content://media/external/images/media/703")
        val context = contextWithMockResolver(
            mapOf(jpegUri to "JPEG".toByteArray(), rawUri to motionPhotoBytes("VIDEO".toByteArray()))
        )
        val videoId = "$rawUri/microvideo"
        val statuses = mutableMapOf(
            jpegUri.toString() to "COMPLETED",
            rawUri.toString() to "COMPLETED",
            videoId to "FAILED",
        )
        val enqueued = mutableListOf<String>()
        var videoQueues = false
        GalleryViewModel.triggerImmediateSync = {}
        GalleryViewModel.enqueueMedia = { _, _, _, localId, _ ->
            enqueued += localId
            if (localId == videoId && !videoQueues) {
                0L
            } else {
                if (localId == videoId) statuses[videoId] = "PENDING"
                1L
            }
        }
        GalleryViewModel.enqueueLineageEvent = { _, _, _, _, _ -> "evt" }
        GalleryViewModel.mediaStatusProvider = { statuses[it] ?: "NOT_ENQUEUED" }
        val viewModel = freshViewModel()
        val jpeg = statusItem(702L, berlinMillis(8, 11), "COMPLETED").primaryMediaItem
            .copy(contentUri = jpegUri.toString(), displayName = "PXL_702.jpg")
        val raw = jpeg.copy(
            id = 703L,
            contentUri = rawUri.toString(),
            displayName = "PXL_702.dng",
            mimeType = "image/x-adobe-dng",
            isRaw = true,
        )
        viewModel.setItemsForTesting(viewModel.processMediaItems(listOf(jpeg, raw), statuses).first)
        viewModel.selectCollection(collection())
        advanceUntilIdle()
        assertEquals("FAILED", viewModel.displayedItems.value.single().backupStatus)

        var count = -1
        viewModel.uploadCollectionMissing(context) { count = it }
        advanceUntilIdle()
        // The companion's video was refused, so the pair stays FAILED.
        assertEquals(0, count)
        assertEquals("FAILED", viewModel.displayedItems.value.single().backupStatus)

        videoQueues = true
        enqueued.clear()
        viewModel.uploadCollectionMissing(context) { count = it }
        advanceUntilIdle()
        assertEquals(1, count)
        assertEquals(listOf(jpegUri.toString(), rawUri.toString(), videoId), enqueued)
        assertEquals("PENDING", viewModel.displayedItems.value.single().backupStatus)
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
    @Test
    fun testUpload_pairFailsWhenEitherHalfFailsButStillSyncsTheQueuedHalf() = runTest(testDispatcher) {
        val jpegUri = Uri.parse("content://media/external/images/media/701")
        val rawUri = Uri.parse("content://media/external/images/media/702")
        val context = contextWithMockResolver(
            mapOf(jpegUri to "JPEG".toByteArray(), rawUri to "RAW".toByteArray())
        )
        val jpeg = galleryItem(701L).primaryMediaItem.copy(contentUri = jpegUri.toString(), filePath = "")
        val raw = jpeg.copy(
            id = 702L, contentUri = rawUri.toString(), displayName = "PXL_701.dng",
            mimeType = "image/x-adobe-dng", isRaw = true,
        )
        val pair = GalleryItem(primaryMediaItem = jpeg, companionMediaItem = raw, companionConfidence = 1.00)
        val injectedScope = CoroutineScope(SupervisorJob() + testDispatcher)
        try {
            GalleryViewModel.appScope = injectedScope
            val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
            advanceUntilIdle()

            for (failing in listOf(rawUri.toString(), jpegUri.toString())) {
                var syncCalls = 0
                val lineageEvents = mutableListOf<String>()
                GalleryViewModel.triggerImmediateSync = { syncCalls++ }
                GalleryViewModel.enqueueMedia = { _, _, _, localId, _ -> if (localId == failing) 0L else 5L }
                GalleryViewModel.enqueueLineageEvent = { parent, _, _, _, _ -> lineageEvents += parent; "evt" }
                viewModel.setItemsForTesting(listOf(pair))

                var single: Boolean? = null
                viewModel.uploadItem(context, jpeg) { single = it }
                advanceUntilIdle()

                assertEquals(failing, false, single)
                assertEquals(failing, "NOT_ENQUEUED", viewModel.items.value.single().backupStatus)
                assertEquals(failing, 1, syncCalls)

                viewModel.toggleSelection(701L)
                var count = -1
                viewModel.uploadSelectedItems(context) { count = it }
                advanceUntilIdle()

                assertEquals(failing, 0, count)
                assertEquals(failing, "NOT_ENQUEUED", viewModel.items.value.single().backupStatus)
                assertEquals(
                    failing,
                    UploadBatchProgress(completed = 1, total = 1, succeeded = 0, failed = 1, isDone = true),
                    viewModel.uploadBatchProgress.value,
                )
                assertEquals(failing, 2, syncCalls)
                assertTrue(failing, lineageEvents.isEmpty())
            }
        } finally {
            injectedScope.cancel()
        }
    }
}
