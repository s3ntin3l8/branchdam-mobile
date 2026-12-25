package com.branchdam.mobile

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import androidx.work.ForegroundUpdater
import androidx.work.WorkInfo
import androidx.work.impl.utils.futures.SettableFuture
import androidx.work.testing.TestListenableWorkerBuilder
import androidx.work.workDataOf
import com.branchdam.mobile.otg.OtgImportSession
import com.branchdam.mobile.otg.OtgIngestManager
import com.branchdam.mobile.otg.OtgMediaCandidate
import com.branchdam.mobile.otg.OtgScanResult
import com.branchdam.mobile.otg.OtgState
import com.branchdam.mobile.otg.PrefsOtgSessionStore
import com.branchdam.mobile.service.OtgImportWorker
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.test.StandardTestDispatcher
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class OtgImportWorkerTest {

    private val context: Context = ApplicationProvider.getApplicationContext()

    @After
    fun tearDown() {
        setSingleton(null)
        PrefsOtgSessionStore(context).clear()
    }

    @Test
    fun testPrefsStoreRoundTripsAndClears() {
        val session = OtgImportSession("s1", total = 5, done = 2, failed = 1)
        PrefsOtgSessionStore(context).apply {
            save(session)
            grantUri = "content://tree/card"
        }

        val reopened = PrefsOtgSessionStore(context)
        assertEquals(session, reopened.load())
        assertEquals("content://tree/card", reopened.grantUri)

        reopened.clear()
        assertNull(PrefsOtgSessionStore(context).load())
        // The grant is released separately from the session.
        assertEquals("content://tree/card", reopened.grantUri)
        reopened.grantUri = null
        assertNull(PrefsOtgSessionStore(context).grantUri)
    }

    @Test
    fun testForegroundServiceTimeoutInterruptsTheImport() {
        val interrupted = CountDownLatch(1)
        // Never advanced, so the import stays running.
        val manager = OtgIngestManager(
            scope = CoroutineScope(StandardTestDispatcher()),
            sessionStore = PrefsOtgSessionStore(context),
            onInterrupted = { interrupted.countDown() },
        )
        setSingleton(manager)
        manager.confirmImport(
            scanResult = OtgScanResult(
                "CARD",
                "/card",
                listOf(OtgMediaCandidate("/card/IMG_1.JPG", "IMG_1.JPG", "IMG_1.JPG", 10L, 0L, isRaw = false, isVideo = false)),
            ),
            destinationDir = File(context.cacheDir, "otg_worker_test"),
        )
        val sessionId = requireNotNull(PrefsOtgSessionStore(context).load()).id

        val inForeground = CountDownLatch(1)
        val updater = ForegroundUpdater { _, _, _ ->
            inForeground.countDown()
            SettableFuture.create<Void?>().apply { set(null) }
        }
        val worker = TestListenableWorkerBuilder<OtgImportWorker>(context)
            .setInputData(workDataOf("session_id" to sessionId))
            .setForegroundUpdater(updater)
            .build()

        // What WorkManager does when Android stops the foreground service.
        val work = worker.startWork()
        assertTrue(inForeground.await(10, TimeUnit.SECONDS))
        worker.stop(WorkInfo.STOP_REASON_FOREGROUND_SERVICE_TIMEOUT)
        work.cancel(true)

        assertTrue(interrupted.await(10, TimeUnit.SECONDS))
        assertEquals(OtgState.Interrupted(importedCount = 0, totalFiles = 1), manager.state.value)
    }

    private fun setSingleton(manager: OtgIngestManager?) {
        OtgIngestManager::class.java.getDeclaredField("instance")
            .apply { isAccessible = true }
            .set(null, manager)
    }
}
