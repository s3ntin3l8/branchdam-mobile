package com.branchdam.mobile

import android.app.Application
import android.net.Uri
import androidx.lifecycle.viewModelScope
import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.servergallery.SaveEngine
import com.branchdam.mobile.servergallery.SaveMediaSink
import com.branchdam.mobile.servergallery.SaveRequest
import com.branchdam.mobile.servergallery.ServerAssetList
import com.branchdam.mobile.servergallery.ServerAssetSaver
import com.branchdam.mobile.triage.LocalFileState
import com.branchdam.mobile.ui.servergallery.SaveToPhoneState
import com.branchdam.mobile.ui.servergallery.ServerAssetItem
import com.branchdam.mobile.ui.servergallery.ServerGalleryViewModel
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.job
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestCoroutineScheduler
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** The "Save to phone" flow of [ServerGalleryViewModel], behind its injected seams. */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ServerGallerySaveTest {

    private val scheduler = TestCoroutineScheduler()
    private val testDispatcher = StandardTestDispatcher(scheduler)
    private lateinit var app: Application
    private lateinit var cacheDir: File
    private val uri = Uri.parse("content://media/external/images/media/9")

    private val item = ServerAssetItem(
        nodeUuid = "node-9",
        localId = "",
        blake3Hash = "b".repeat(64),
        filename = "IMG_9.jpg",
        sizeBytes = 1_200_000_000L,
        capturedAtUnix = 1_700_000_000L,
        isOffloaded = false,
        hasLocalCopy = false,
        mimeType = "image/jpeg",
        serverOnly = true,
    )

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
        app = ApplicationProvider.getApplicationContext()
        cacheDir = java.nio.file.Files.createTempDirectory("vmsave").toFile()
    }

    /** Every view model and engine a test made, for [tearDown] to stop. */
    private val viewModels = mutableListOf<ServerGalleryViewModel>()
    private val engines = mutableListOf<FakeEngine>()

    @After
    fun tearDown() {
        try {
            stopViewModels()
        } finally {
            Dispatchers.resetMain()
            cacheDir.deleteRecursively()
        }
    }

    /**
     * Cancels each view model's scope and waits for it to finish. Cancelling is
     * not enough: a `withContext` on the real IO dispatcher still resumes onto
     * Main when its block returns, which must not race [resetMain].
     */
    private fun stopViewModels() {
        val jobs = viewModels.map { it.viewModelScope.coroutineContext.job }
        jobs.forEach { it.cancel() }
        engines.forEach { it.release.countDown() }
        settle { jobs.all { it.isCompleted } }
    }

    private class FakeEngine : SaveEngine {
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        @Volatile var cancelCalls = 0
        @Volatile var block = false
        @Volatile var error: Throwable? = null

        override fun download(nodeUuid: String, blake3: String, destPath: String) {
            started.countDown()
            if (block) release.await(5, TimeUnit.SECONDS)
            error?.let { throw it }
            File(destPath).writeText("bytes")
        }

        override fun cancelDownload() {
            cancelCalls++
            release.countDown()
        }

        override fun record(localId: String, nodeUuid: String, blake3: String, sizeBytes: Long, modifiedUnix: Long) = Unit
        override fun forget(localId: String) = Unit
    }

    private inner class FakeSink : SaveMediaSink {
        override fun insertPending(request: SaveRequest): Uri? = uri
        override fun copyInto(uri: Uri, source: File) = true
        override fun publish(uri: Uri) = true
        override fun readState(uri: Uri) = LocalFileState(5L, 1_700_000_100L)
        override fun delete(uri: Uri) = Unit
    }

    private class Harness(val vm: ServerGalleryViewModel, val listCalls: () -> Int, val saved: () -> Int)

    private fun harness(
        engine: FakeEngine,
        metered: Boolean = false,
        mobileData: Boolean = false,
        progress: () -> String = { "{}" },
    ): Harness {
        var listCalls = 0
        var saved = 0
        val vm = ServerGalleryViewModel(
            app,
            getEngineAssets = { listCalls++; ServerAssetList(emptyList()) },
            ioDispatcher = Dispatchers.IO,
            saver = ServerAssetSaver(engine, FakeSink()) { cacheDir },
            isMetered = { metered },
            syncOnMobileData = { mobileData },
            downloadProgress = progress,
            onSaved = { saved++ },
            progressIntervalMs = 300L,
        )
        viewModels += vm
        engines += engine
        scheduler.advanceUntilIdle()
        return Harness(vm, { listCalls }, { saved })
    }

    /** Loads and saves run on a real IO thread; let them hand back to the test dispatcher. */
    private fun settle(until: () -> Boolean) {
        val deadline = System.currentTimeMillis() + 5_000
        while (!until() && System.currentTimeMillis() < deadline) {
            Thread.sleep(10)
            scheduler.advanceUntilIdle()
        }
        assertTrue("state did not settle", until())
    }

    @Test
    fun meteredNetworkAsksFirstThenSavesRefreshesAndNotifies() {
        val engine = FakeEngine()
        val h = harness(engine, metered = true, mobileData = false)
        val listsBefore = h.listCalls()

        h.vm.requestSave(item)
        assertEquals(SaveToPhoneState.ConfirmMetered("node-9", 1_200_000_000L), h.vm.uiState.value.save)
        assertEquals("nothing is downloaded before the user agrees", 1L, engine.started.count)

        h.vm.confirmSave()
        assertTrue(h.vm.uiState.value.save is SaveToPhoneState.Downloading)
        settle { h.vm.uiState.value.save == SaveToPhoneState.Idle && h.saved() == 1 && h.listCalls() > listsBefore }

        assertEquals(1, h.saved())
        assertTrue("the Server Gallery list is reloaded", h.listCalls() > listsBefore)
    }

    @Test
    fun unmeteredOrMobileDataAllowedStartsWithoutAsking() {
        val engine = FakeEngine().apply { block = true }
        val h = harness(engine, metered = true, mobileData = true)

        h.vm.requestSave(item)
        assertTrue(h.vm.uiState.value.save is SaveToPhoneState.Downloading)
        engine.release.countDown()
        settle { h.saved() == 1 }
    }

    @Test
    fun dismissingTheMeteredQuestionDownloadsNothing() {
        val engine = FakeEngine()
        val h = harness(engine, metered = true, mobileData = false)

        h.vm.requestSave(item)
        h.vm.dismissSave()
        h.vm.confirmSave() // nothing pending any more

        assertEquals(SaveToPhoneState.Idle, h.vm.uiState.value.save)
        assertEquals(1L, engine.started.count)
        assertEquals(0, h.saved())
    }

    @Test
    fun progressIsPolledAndCancelReachesTheSaver() {
        val engine = FakeEngine().apply {
            block = true
            error = RuntimeException("branchdam: CONTEXT_CANCELED: canceled")
        }
        val h = harness(
            engine,
            progress = { """{"nodeUuid":"node-9","bytes":300,"total":1000}""" },
        )

        h.vm.requestSave(item)
        scheduler.runCurrent() // start the save coroutine and the poller
        assertTrue(engine.started.await(5, TimeUnit.SECONDS))
        scheduler.advanceTimeBy(350)
        scheduler.runCurrent()
        assertEquals(SaveToPhoneState.Downloading("node-9", 300L, 1000L), h.vm.uiState.value.save)

        h.vm.cancelSave()
        assertEquals(1, engine.cancelCalls)
        settle { h.vm.uiState.value.save == SaveToPhoneState.Idle }
        assertEquals(0, h.saved())
    }

    @Test
    fun aFailedDownloadShowsTheDownloadMessage() {
        val engine = FakeEngine().apply { error = RuntimeException("branchdam: HASH_MISMATCH: x") }
        val h = harness(engine)

        h.vm.requestSave(item)
        settle { h.vm.uiState.value.save is SaveToPhoneState.Failed }

        val failed = h.vm.uiState.value.save as SaveToPhoneState.Failed
        assertEquals("node-9", failed.nodeUuid)
        assertEquals(app.getString(R.string.server_gallery_save_download_failed), failed.message)
        assertEquals(0, h.saved())
    }
}
