package com.branchdam.mobile

import androidx.arch.core.executor.testing.InstantTaskExecutorRule
import androidx.lifecycle.viewModelScope
import androidx.test.core.app.ApplicationProvider
import androidx.work.Configuration
import androidx.work.testing.WorkManagerTestInitHelper
import androidx.work.WorkManager
import com.branchdam.mobile.service.ImportConfirmationNotifier
import com.branchdam.mobile.service.ImportConfirmationWorker
import com.branchdam.mobile.ui.sync.SyncStatusViewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.cancel
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * Regression coverage for the PR #131 server reachability check.
 *
 * The original PR shipped `checkConnection()` without a timeout, so a
 * misconfigured server's TCP timeout (~75s) would lock the Sync screen
 * UI and (more importantly) the single-threaded `EngineHolder`
 * executor that backs every other gomobile binding, stalling
 * `syncBatch` for the duration. The fix wraps the handshake in
 * `withTimeoutOrNull(reachabilityTimeoutMs)`.
 *
 * The test seam (`SyncStatusViewModel.testConnectionFn`) lets us
 * drive success / failure / hang paths without loading the AAR.
 * The IO-dispatcher seam (`SyncStatusViewModel.ioDispatcher`) lets
 * the timeout test advance on the virtual clock.
 */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SyncStatusViewModelTest {

    @get:Rule
    val instantExecutorRule = InstantTaskExecutorRule()

    private val testDispatcher = StandardTestDispatcher()

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
        // Pin the production code's `withContext(ioDispatcher)` to the
        // test scheduler so the timeout and the busy-wait both
        // advance on the virtual clock. Without this, the real
        // `Dispatchers.IO` would not be observable by
        // `advanceUntilIdle` and the test would hang.
        SyncStatusViewModel.ioDispatcher = testDispatcher
        // WorkManager.getInstance() in the ViewModel constructor
        // needs a real Configuration. WorkManagerTestInitHelper
        // installs a synchronous in-memory one for the test
        // Application.
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        val config = Configuration.Builder()
            .setMinimumLoggingLevel(android.util.Log.DEBUG)
            .build()
        WorkManagerTestInitHelper.initializeTestWorkManager(context, config)
    }

    private val viewModels = mutableListOf<SyncStatusViewModel>()

    private fun newViewModel(app: android.app.Application) = SyncStatusViewModel(app).also { viewModels += it }

    @After
    fun tearDown() {
        // A live ViewModel keeps collecting WorkManager flows and would
        // touch Dispatchers.Main while a later test class replaces it.
        viewModels.forEach { it.viewModelScope.cancel() }
        Dispatchers.resetMain()
        // Reset the static test seams to their production defaults so
        // cross-test contamination can't leak a stub into a later
        // test class that forgets to set its own.
        SyncStatusViewModel.testConnectionFn = { com.branchdam.mobile.EngineHolder.testConnection() }
        SyncStatusViewModel.ioDispatcher = kotlinx.coroutines.Dispatchers.IO
        SyncStatusViewModel.reachabilityTimeoutMs = 5_000L
        SyncStatusViewModel.serverStorageFn = { com.branchdam.mobile.EngineHolder.serverStorage() }
        SyncStatusViewModel.failedUploadsCountFn = { com.branchdam.mobile.EngineHolder.countFailedUploads() }
        SyncStatusViewModel.resetFailedUploadsFn = { com.branchdam.mobile.EngineHolder.resetFailedUploads() }
        SyncStatusViewModel.requiredClientVersionFn = { com.branchdam.mobile.EngineHolder.requiredClientVersion() }
    }

    @Test
    fun testFailedUploadsAreShownAndRetryResetsThem() = runTest(testDispatcher) {
        SyncStatusViewModel.testConnectionFn = { true }
        var failed = 2L
        var resets = 0
        SyncStatusViewModel.failedUploadsCountFn = { failed }
        SyncStatusViewModel.resetFailedUploadsFn = {
            resets++
            failed.also { failed = 0L }
        }

        val viewModel = SyncStatusViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        assertEquals(2L, viewModel.uiState.value.failedUploadsCount)

        viewModel.triggerSync()
        // runCurrent: the enqueued sync keeps the progress poll re-arming.
        runCurrent()
        viewModel.viewModelScope.cancel()

        assertEquals(1, resets)
        assertEquals(0L, viewModel.uiState.value.failedUploadsCount)
    }

    @Test
    fun testServerStorage_reachesUiState() = runTest(testDispatcher) {
        SyncStatusViewModel.testConnectionFn = { true }
        val storage = ServerStorage(known = true, freeBytes = 1L shl 40, totalBytes = 2L shl 40, lowSpace = false, paused = true)
        SyncStatusViewModel.serverStorageFn = { storage }

        val viewModel = newViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        viewModel.refresh()
        advanceUntilIdle()

        assertEquals(storage, viewModel.uiState.value.serverStorage)
    }

    @Test
    fun testRequiredClientVersion_reachesUiState() = runTest(testDispatcher) {
        SyncStatusViewModel.testConnectionFn = { true }
        SyncStatusViewModel.requiredClientVersionFn = { "9.0.0" }

        val viewModel = SyncStatusViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        assertEquals("9.0.0", viewModel.uiState.value.requiredClientVersion)
    }

    @Test
    fun testCheckConnection_successSetsIsServerReachableTrue() = runTest(testDispatcher) {
        SyncStatusViewModel.testConnectionFn = { true }

        val viewModel = newViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        assertTrue(
            "successful handshake must set isServerReachable = true",
            viewModel.uiState.value.isServerReachable,
        )
    }

    @Test
    fun testCheckConnection_failureSetsIsServerReachableFalse() = runTest(testDispatcher) {
        SyncStatusViewModel.testConnectionFn = { false }

        val viewModel = newViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        assertFalse(
            "failed handshake must set isServerReachable = false",
            viewModel.uiState.value.isServerReachable,
        )
    }

    @Test
    fun testCheckConnection_http401SetsNeedsRepairTrue() = runTest(testDispatcher) {
        SyncStatusViewModel.testConnectionFn = { false }
        SyncStatusViewModel.testConnectionDetailedFn = { "branchdam: AUTH_FAILED: branchdam client: AUTH_FAILED: handshake failed: http error 401" }

        val viewModel = newViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        assertTrue(
            "checkConnection returning 401 must set needsRepair = true",
            viewModel.uiState.value.needsRepair,
        )
    }

    @Test
    fun testCheckConnection_http403SetsNeedsRepairTrue() = runTest(testDispatcher) {
        SyncStatusViewModel.testConnectionFn = { false }
        SyncStatusViewModel.testConnectionDetailedFn = { "branchdam: AUTH_FAILED: branchdam client: AUTH_FAILED: handshake failed: http error 403" }

        val viewModel = newViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        assertTrue(
            "checkConnection returning 403 must set needsRepair = true",
            viewModel.uiState.value.needsRepair,
        )
    }

    @Test
    fun testCheckConnection_accountDisabledDoesNotAskToRepair() = runTest(testDispatcher) {
        SyncStatusViewModel.testConnectionFn = { false }
        SyncStatusViewModel.testConnectionDetailedFn = { "branchdam: ACCOUNT_DISABLED: http error 403" }

        val viewModel = newViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        assertTrue(viewModel.uiState.value.accountDisabled)
        assertFalse(viewModel.uiState.value.needsRepair)
    }

    @Test
    fun testCheckConnection_statusDigitsInTheUrlAreNotAnHttpStatus() = runTest(testDispatcher) {
        SyncStatusViewModel.testConnectionFn = { false }
        SyncStatusViewModel.testConnectionDetailedFn = {
            "branchdam: NETWORK_ERROR: handshake failed: dial https://nas.local:4010"
        }

        val context = ApplicationProvider.getApplicationContext<android.app.Application>()
        val viewModel = newViewModel(context)
        advanceUntilIdle()

        assertEquals(context.getString(R.string.sync_server_unreachable), viewModel.uiState.value.connectionError)
        assertFalse(viewModel.uiState.value.needsRepair)
    }

    @Test
    fun testSuccessfulSyncClearsTheBannerOnceTheAccountIsReEnabled() = runTest(testDispatcher) {
        var disabled = true
        SyncStatusViewModel.testConnectionFn = { !disabled }
        SyncStatusViewModel.testConnectionDetailedFn = {
            if (disabled) "branchdam: ACCOUNT_DISABLED: http error 403" else null
        }

        val viewModel = newViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        // A replayed success while still disabled keeps the banner.
        viewModel.onWorkerState(androidx.work.WorkInfo.State.SUCCEEDED)
        advanceUntilIdle()
        assertTrue(viewModel.uiState.value.accountDisabled)

        disabled = false
        viewModel.onWorkerState(androidx.work.WorkInfo.State.SUCCEEDED)
        advanceUntilIdle()
        assertFalse(viewModel.uiState.value.accountDisabled)
        assertTrue(viewModel.uiState.value.isServerReachable)
    }

    @Test
    fun testCheckConnection_transientFailureKeepsNeedsRepairFalse() = runTest(testDispatcher) {
        SyncStatusViewModel.testConnectionFn = { false }
        SyncStatusViewModel.testConnectionDetailedFn = { "Connection timed out" }

        val viewModel = newViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        assertFalse(
            "transient connection failure must not set needsRepair = true",
            viewModel.uiState.value.needsRepair,
        )
    }

    @Test
    fun testCheckConnection_timeoutSetsIsServerReachableFalse() = runTest(testDispatcher) {
        // Synthetic hang: simulates a misconfigured server whose TCP
        // connect never returns. The withTimeoutOrNull wrapper in
        // checkConnection must turn this into isServerReachable = false
        // rather than locking the viewModelScope. We lower the
        // production 5s timeout to 100ms via the test seam and
        // install a 1s `delay()` so the timeout fires first. `delay`
        // (not busy-wait) is the right primitive here because
        // `withTimeoutOrNull` cooperates with the coroutine
        // scheduler; the test scheduler auto-advances virtual time
        // for `delay` and fires the timeout on the virtual clock.
        SyncStatusViewModel.reachabilityTimeoutMs = 100L
        SyncStatusViewModel.testConnectionFn = {
            kotlinx.coroutines.delay(1_000L)
            true
        }

        val viewModel = newViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        assertFalse(
            "a handshake that exceeds the timeout must be treated as " +
                "unreachable rather than locking the UI",
            viewModel.uiState.value.isServerReachable,
        )
    }

    @Test
    fun testRefresh_rerunsCheckConnection() = runTest(testDispatcher) {
        var callCount = 0
        SyncStatusViewModel.testConnectionFn = {
            callCount++
            true
        }

        val viewModel = newViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        val initialCalls = callCount

        viewModel.refresh()
        advanceUntilIdle()

        assertTrue(
            "refresh() must re-run checkConnection at least once " +
                "(initial=$initialCalls after=$callCount)",
            callCount > initialCalls,
        )
        assertTrue(
            "successful refresh must leave isServerReachable = true",
            viewModel.uiState.value.isServerReachable,
        )
    }

    @Test
    fun testPendingUploadsCountInUiState() = runTest(testDispatcher) {
        EngineHolder.mockPendingUploadsCount = 3L
        SyncStatusViewModel.testConnectionFn = { true }

        val viewModel = newViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        assertEquals(3L, viewModel.uiState.value.pendingUploadsCount)
    }

    // --- M6: last-sync time, Sync Now constraints, re-pair status ---

    private fun prefs() = ApplicationProvider.getApplicationContext<android.content.Context>()
        .getSharedPreferences(BranchDamKeys.PREFS_NAME, android.content.Context.MODE_PRIVATE)

    /** The app's resources: the status text comes from strings.xml. */
    private fun resources() = ApplicationProvider.getApplicationContext<android.content.Context>().resources

    @Test
    fun testReplayedSucceededStateKeepsThePersistedLastSyncTime() {
        val snapshot = SyncStatusViewModel.workerSnapshot(
            resources = resources(),
            state = androidx.work.WorkInfo.State.SUCCEEDED,
            runAttemptCount = 0,
            lastSyncTime = 12_345L,
            authFailedAt = 0L,
            engineReady = true,
        )
        assertEquals(
            "opening the screen must show when the sync ran, not \"now\"",
            12_345L,
            snapshot.lastSyncTime
        )
        assertEquals(resources().getString(R.string.sync_state_succeeded), snapshot.workerState)
        assertFalse(snapshot.needsRepair)
    }

    @Test
    fun testWifiOnlySyncOnMeteredNetworkIsWaitingNotSyncing() {
        val held = SyncStatusViewModel.workerSnapshot(
            resources = resources(),
            state = androidx.work.WorkInfo.State.ENQUEUED,
            runAttemptCount = 0,
            lastSyncTime = 0L,
            authFailedAt = 0L,
            engineReady = true,
            waitingForWifi = true,
        )
        assertFalse("nothing can run until Wi-Fi returns", held.isSyncing)
        assertEquals(resources().getString(R.string.sync_state_waiting_for_wifi), held.workerState)

        val ready = SyncStatusViewModel.workerSnapshot(
            resources = resources(),
            state = androidx.work.WorkInfo.State.ENQUEUED,
            runAttemptCount = 0,
            lastSyncTime = 0L,
            authFailedAt = 0L,
            engineReady = true,
        )
        assertTrue(ready.isSyncing)
        assertEquals(resources().getString(R.string.sync_state_enqueued), ready.workerState)
    }

    @Test
    fun testViewModelReadsButNeverWritesLastSyncTime() = runTest(testDispatcher) {
        prefs().edit().clear().putLong(BranchDamKeys.LAST_SYNC_TIME, 12_345L).commit()
        SyncStatusViewModel.testConnectionFn = { true }

        val viewModel = newViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        viewModel.refresh()
        advanceUntilIdle()

        assertEquals(12_345L, viewModel.uiState.value.lastSyncTime)
        assertEquals(12_345L, prefs().getLong(BranchDamKeys.LAST_SYNC_TIME, 0L))
    }

    @Test
    fun testAuthFailureShowsRepairInsteadOfAGenericFailure() {
        val snapshot = SyncStatusViewModel.workerSnapshot(
            resources = resources(),
            state = androidx.work.WorkInfo.State.FAILED,
            runAttemptCount = 1,
            lastSyncTime = 0L,
            authFailedAt = 99L,
            engineReady = true,
        )
        assertTrue(snapshot.needsRepair)
        assertEquals(resources().getString(R.string.sync_repair_required), snapshot.workerState)

        // A sync running after a re-pair shows as running.
        val running = SyncStatusViewModel.workerSnapshot(
            resources = resources(),
            state = androidx.work.WorkInfo.State.RUNNING,
            runAttemptCount = 0,
            lastSyncTime = 0L,
            authFailedAt = 99L,
            engineReady = true,
        )
        assertEquals(resources().getString(R.string.sync_state_running), running.workerState)
    }

    @Test
    fun testTransientOfflineDoesNotRequireRepair() {
        val snapshot = SyncStatusViewModel.workerSnapshot(
            resources = resources(),
            state = androidx.work.WorkInfo.State.FAILED,
            runAttemptCount = 1,
            lastSyncTime = 0L,
            authFailedAt = 0L,
            engineReady = true,
        )
        assertFalse("transient failure without authFailedAt must not mark needsRepair", snapshot.needsRepair)
    }

    @Test
    fun testSyncNowIsWifiOnlyByDefault() = runTest(testDispatcher) {
        prefs().edit().clear().putBoolean(BranchDamKeys.SYNC_ON_MOBILE_DATA, false).commit()
        assertEquals(androidx.work.NetworkType.UNMETERED, triggerSyncAndReadNetworkType())
    }

    @Test
    fun testSyncNowUsesMobileDataOnlyWhenAllowed() = runTest(testDispatcher) {
        prefs().edit().clear().putBoolean(BranchDamKeys.SYNC_ON_MOBILE_DATA, true).commit()
        assertEquals(androidx.work.NetworkType.CONNECTED, triggerSyncAndReadNetworkType())
    }

    private fun kotlinx.coroutines.test.TestScope.triggerSyncAndReadNetworkType(): androidx.work.NetworkType {
        SyncStatusViewModel.testConnectionFn = { true }
        val app = ApplicationProvider.getApplicationContext<android.content.Context>()
        val viewModel = newViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        viewModel.triggerSync()
        // runCurrent, not advanceUntilIdle: the enqueued sync stays
        // ENQUEUED (the test WorkManager never meets its network
        // constraint), which the screen shows as syncing, so its
        // upload-progress poll re-arms every 500 ms for as long as the
        // view model lives and virtual time would never go idle.
        runCurrent()

        val infos = androidx.work.WorkManager.getInstance(app)
            .getWorkInfosForUniqueWork(com.branchdam.mobile.service.SyncScheduler.IMMEDIATE_WORK_TAG)
            .get(5, java.util.concurrent.TimeUnit.SECONDS)
        // Stop the poll before runTest finishes, as onCleared would.
        viewModel.viewModelScope.cancel()
        assertEquals("Sync Now must enqueue exactly one immediate sync", 1, infos.size)
        return infos.single().constraints.requiredNetworkType
    }

    @Test
    fun testSelectDisplayWorkInfoPrefersUnfinishedRunningThenEnqueuedOverFinished() {
        fun info(state: androidx.work.WorkInfo.State, attempt: Int): androidx.work.WorkInfo {
            val w = org.mockito.kotlin.mock<androidx.work.WorkInfo>()
            org.mockito.kotlin.whenever(w.state).thenReturn(state)
            org.mockito.kotlin.whenever(w.runAttemptCount).thenReturn(attempt)
            return w
        }

        val succeeded = info(androidx.work.WorkInfo.State.SUCCEEDED, attempt = 3)
        val enqueued = info(androidx.work.WorkInfo.State.ENQUEUED, attempt = 0)
        val blocked = info(androidx.work.WorkInfo.State.BLOCKED, attempt = 1)
        val running = info(androidx.work.WorkInfo.State.RUNNING, attempt = 0)

        assertEquals(enqueued, SyncStatusViewModel.selectDisplayWorkInfo(listOf(succeeded, enqueued)))
        assertEquals(blocked, SyncStatusViewModel.selectDisplayWorkInfo(listOf(succeeded, enqueued, blocked)))
        assertEquals(running, SyncStatusViewModel.selectDisplayWorkInfo(listOf(succeeded, enqueued, blocked, running)))
        assertEquals(succeeded, SyncStatusViewModel.selectDisplayWorkInfo(listOf(succeeded)))
        assertEquals(null, SyncStatusViewModel.selectDisplayWorkInfo(emptyList()))
    }

    private fun stagePending(id: String, stagedAt: Long) {
        EngineHolder.mockPendingImports.clock = { stagedAt }
        EngineHolder.stagePendingImport(id, "/DCIM/$id.jpg", "$id.jpg", "image/jpeg", 1L, stagedAt)
    }

    @Test
    fun testPendingImports_reachUiStateAndActionTargetsOnlyTheShownRows() = runTest(testDispatcher) {
        SyncStatusViewModel.testConnectionFn = { true }
        val app = ApplicationProvider.getApplicationContext<android.app.Application>()
        EngineHolder.mockPendingImports.clear()
        try {
            stagePending("shown", 100L)
            val viewModel = newViewModel(app)
            viewModel.loadPendingImports()
            advanceUntilIdle()
            val shown = viewModel.uiState.value.pendingImports
            assertEquals(listOf("shown"), shown.map { it.localId })

            // Staged after the card was drawn, within the same second.
            stagePending("later-arrival", 100L)
            viewModel.applyImportAction(ImportConfirmationNotifier.ACTION_SKIP, shown)
            assertTrue(viewModel.uiState.value.isApplyingImportAction)

            val info = WorkManager.getInstance(app)
                .getWorkInfosForUniqueWork(ImportConfirmationWorker.UNIQUE_WORK_NAME).get().single()
            WorkManagerTestInitHelper.getTestDriver(app)!!.setAllConstraintsMet(info.id)
            val prefs = app.getSharedPreferences(BranchDamKeys.PREFS_NAME, android.content.Context.MODE_PRIVATE)
            // The worker runs on WorkManager's own threads.
            val deadline = System.currentTimeMillis() + 10_000L
            while (System.currentTimeMillis() < deadline &&
                prefs.all.keys.any { it.startsWith("branchdam_import_shown_") }
            ) {
                Thread.sleep(20L)
            }
            viewModel.loadPendingImports()
            advanceUntilIdle()

            assertTrue(EngineHolder.isImportSuppressed("shown"))
            assertEquals(listOf("later-arrival"), viewModel.uiState.value.pendingImports.map { it.localId })
            viewModel.viewModelScope.cancel()
        } finally {
            EngineHolder.mockPendingImports.clear()
            EngineHolder.mockPendingImports.clock = { System.currentTimeMillis() / 1000L }
        }
    }
}
