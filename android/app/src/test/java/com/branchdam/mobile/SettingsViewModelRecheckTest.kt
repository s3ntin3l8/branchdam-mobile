package com.branchdam.mobile

import androidx.arch.core.executor.testing.InstantTaskExecutorRule
import androidx.test.core.app.ApplicationProvider
import androidx.work.Configuration
import androidx.work.testing.WorkManagerTestInitHelper
import com.branchdam.mobile.ui.PairingConfig
import com.branchdam.mobile.ui.settings.GalleryFolderPrefs
import com.branchdam.mobile.ui.settings.SettingsViewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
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
 * Regression coverage for the PR #133 connection-status refresh.
 *
 * The PR closed the PR #131 review point #4 (re-check trigger after
 * server URL change in Settings) by:
 *  1. Adding [SettingsViewModel.checkConnection] that runs the
 *     `EngineHolder.testConnection` handshake and updates
 *     `isConnected` accordingly.
 *  2. Wiring a `LaunchedEffect(Unit)` in [SettingsScreen] so the
 *     check fires on every re-entry (cold start, navigation back
 *     from Sync Status, …).
 *  3. Calling `connect()` from `applyPairingConfig` so a fresh QR
 *     pair immediately tries the new server.
 *
 * Three seams (`testConnectionFn`, `reachabilityTimeoutMs`,
 * `testIoDispatcher`) plus a `withTimeoutOrNull` mirror of the
 * SyncStatusViewModel fix let a JVM test drive success / failure /
 * hang paths under a virtual-clock StandardTestDispatcher.
 */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SettingsViewModelRecheckTest {

    @get:Rule
    val instantExecutorRule = InstantTaskExecutorRule()

    private val testDispatcher = StandardTestDispatcher()

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
        SettingsViewModel.testIoDispatcher = testDispatcher
        // Robolectric has no Android Keystore: stand in a plain prefs
        // file for the secure store so connect() can save the key.
        SettingsViewModel.securePrefsProvider = {
            it.getSharedPreferences("test_secure_prefs", android.content.Context.MODE_PRIVATE)
        }
        // WorkManager is initialised in the SettingsViewModel branch
        // via syncOnMobileData reads — install a synchronous
        // WorkManager so the constructor doesn't crash.
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        WorkManagerTestInitHelper.initializeTestWorkManager(
            context,
            Configuration.Builder().build(),
        )
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
        // Reset every test seam to its production default so
        // cross-test contamination can't leak a stub into a later
        // test class.
        SettingsViewModel.testConnectionFn = { com.branchdam.mobile.EngineHolder.testConnection() }
        SettingsViewModel.reachabilityTimeoutMs = 5_000L
        SettingsViewModel.repairDeadlineFn = { com.branchdam.mobile.EngineHolder.repairDeadlineUnix() }
        SettingsViewModel.deleteDefaultFn = { com.branchdam.mobile.EngineHolder.deleteDefault() }
        SettingsViewModel.failedEventsCountFn = { com.branchdam.mobile.EngineHolder.failedEventsCount() }
        SettingsViewModel.testIoDispatcher = Dispatchers.IO
        SettingsViewModel.securePrefsProvider = { com.branchdam.mobile.EncryptedPrefs.get(it) }
        SettingsViewModel.engineInit = { _, _, _, _, _, _ ->
            com.branchdam.mobile.EngineHolder.initialize(
                dbPath = "",
                baseURL = "",
                apiKey = "",
                agentID = "",
                version = "",
                devCleartextHosts = "",
            )
        }
    }

    @Test
    fun testCheckConnection_successSetsIsConnectedTrue() = runTest(testDispatcher) {
        SettingsViewModel.testConnectionFn = { true }

        val viewModel = SettingsViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        assertTrue(
            "a successful handshake must update isConnected = true",
            viewModel.isConnected.value,
        )
    }

    @Test
    fun testCheckConnection_readsRepairDeadline() = runTest(testDispatcher) {
        // #218: an undeliverable key rotation leaves a re-pair deadline
        // on the engine; the handshake this screen makes refreshes it,
        // and a later handshake without the rotation clears it.
        var deadline = 1_900_000_000L
        SettingsViewModel.testConnectionFn = { true }
        SettingsViewModel.repairDeadlineFn = { deadline }

        val viewModel = SettingsViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        assertEquals(1_900_000_000L, viewModel.repairDeadlineUnix.value)

        deadline = 0L
        viewModel.checkConnection()
        advanceUntilIdle()
        assertEquals(0L, viewModel.repairDeadlineUnix.value)
    }

    @Test
    fun testCheckConnection_readsFailedEventsCount() = runTest(testDispatcher) {
        // The handshake counts this device's permanently failed events; the
        // count drops to 0 once a server admin re-queues them.
        var count = 3L
        SettingsViewModel.testConnectionFn = { true }
        SettingsViewModel.failedEventsCountFn = { count }

        val viewModel = SettingsViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        assertEquals(3L, viewModel.failedEventsCount.value)
        assertTrue(SettingsViewModel.shouldShowFailedEvents(viewModel.failedEventsCount.value))

        count = 0L
        viewModel.checkConnection()
        advanceUntilIdle()
        assertEquals(0L, viewModel.failedEventsCount.value)
        assertFalse("no message for zero", SettingsViewModel.shouldShowFailedEvents(viewModel.failedEventsCount.value))
    }

    @Test
    fun testCheckConnection_readsDeleteDefault() = runTest(testDispatcher) {
        // branchDAM#1260: the handshake says what a delete in another app
        // does; "" (an older server) leaves the Settings line hidden.
        var setting = "trash"
        SettingsViewModel.testConnectionFn = { true }
        SettingsViewModel.deleteDefaultFn = { setting }

        val viewModel = SettingsViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        assertEquals("trash", viewModel.deleteDefault.value)

        setting = "ask"
        viewModel.checkConnection()
        advanceUntilIdle()
        assertEquals("ask", viewModel.deleteDefault.value)

        setting = ""
        viewModel.checkConnection()
        advanceUntilIdle()
        assertEquals("", viewModel.deleteDefault.value)
    }

    @Test
    fun testShouldShowRepairPrompt() {
        val now = 1_800_000_000_000L
        assertFalse("no deadline", SettingsViewModel.shouldShowRepairPrompt(0L, now))
        assertFalse("deadline passed", SettingsViewModel.shouldShowRepairPrompt(1_700_000_000L, now))
        assertTrue("deadline ahead", SettingsViewModel.shouldShowRepairPrompt(1_900_000_000L, now))
    }

    @Test
    fun testCheckConnection_failureSetsIsConnectedFalse() = runTest(testDispatcher) {
        SettingsViewModel.testConnectionFn = { false }

        val viewModel = SettingsViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        assertFalse(
            "a failed handshake must update isConnected = false",
            viewModel.isConnected.value,
        )
    }

    @Test
    fun testCheckConnection_timeoutSetsIsConnectedFalse() = runTest(testDispatcher) {
        // A misconfigured server whose TCP connect never returns
        // must be treated as unreachable after the timeout rather
        // than locking the screen UI or the EngineHolder executor
        // that backs the gomobile binding. Lower the timeout to
        // 100ms via the test seam and install a 1s `delay()` (which
        // cooperates with the test scheduler's virtual clock) so
        // the timeout fires first.
        SettingsViewModel.reachabilityTimeoutMs = 100L
        SettingsViewModel.testConnectionFn = {
            kotlinx.coroutines.delay(1_000L)
            true
        }

        val viewModel = SettingsViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        assertFalse(
            "a handshake that exceeds reachabilityTimeoutMs must be " +
                "treated as unreachable rather than locking the UI",
            viewModel.isConnected.value,
        )
    }

    @Test
    fun testApplyPairingConfig_invokesConnect() = runTest(testDispatcher) {
        // The QR-scan path goes QR → onConfigApplied →
        // applyPairingConfig → connect. The fix threads
        // `applyPairingConfig → connect` so the user sees the
        // status pill flip to "Connecting…" / "Connected" the
        // moment they land back on Settings after scanning.
        var engineInitCalls = 0
        SettingsViewModel.engineInit = { _, _, _, _, _, _ ->
            engineInitCalls++
            true
        }
        SettingsViewModel.testConnectionFn = { true }

        val viewModel = SettingsViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        val baseline = engineInitCalls

        viewModel.applyPairingConfig(
            PairingConfig(
                serverUrl = "https://branchdam.example.com",
                apiKey = "test-key",  // pragma: allowlist secret
                agentId = "test-agent",
            ),
        )
        advanceUntilIdle()

        assertTrue(
            "applyPairingConfig must invoke connect (engineInit) " +
                "(baseline=$baseline after=$engineInitCalls)",
            engineInitCalls > baseline,
        )
    }

    @Test
    fun testApplyPairingConfig_fillsUiStateFromConfig() = runTest(testDispatcher) {
        SettingsViewModel.engineInit = { _, _, _, _, _, _ -> true }
        SettingsViewModel.testConnectionFn = { true }

        val viewModel = SettingsViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        viewModel.applyPairingConfig(
            PairingConfig(
                serverUrl = "https://branchdam.example.com",
                apiKey = "test-key",  // pragma: allowlist secret
                agentId = "test-agent",
            ),
        )

        assertTrue(
            "serverUrl must reflect the QR-scanned value",
            "https://branchdam.example.com" == viewModel.serverUrl.value,
        )
        assertTrue(
            "apiKey must reflect the QR-scanned value",
            "test-key" == viewModel.apiKey.value,
        )
        assertTrue(
            "agentId must reflect the QR-scanned value",
            "test-agent" == viewModel.agentId.value,
        )
    }

    @Test
    fun testToggleFolderIncluded_whenInitiallyEmpty_disablesOnlyTargetFolder() = runTest(testDispatcher) {
        SettingsViewModel.engineInit = { _, _, _, _, _, _ -> true }
        SettingsViewModel.testConnectionFn = { true }

        val viewModel = SettingsViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        val availableFolders = listOf("Camera", "Download", "Pictures")
        assertEquals(emptySet<String>(), viewModel.includedFolders.value)

        // Toggle "Camera" off when initially all folders are included (emptySet)
        viewModel.toggleFolderIncluded("Camera", availableFolders)

        val expected = setOf("Download", "Pictures")
        assertEquals(expected, viewModel.includedFolders.value)
        assertFalse(viewModel.includedFolders.value.contains("Camera"))
        assertTrue(viewModel.includedFolders.value.contains("Download"))
        assertTrue(viewModel.includedFolders.value.contains("Pictures"))
    }

    @Test
    fun testToggleFolderIncluded_whenToggledBack_restoresAllFoldersAsEmptySet() = runTest(testDispatcher) {
        SettingsViewModel.engineInit = { _, _, _, _, _, _ -> true }
        SettingsViewModel.testConnectionFn = { true }

        val viewModel = SettingsViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        val availableFolders = listOf("Camera", "Download", "Pictures")

        // First disable Camera
        viewModel.toggleFolderIncluded("Camera", availableFolders)
        assertEquals(setOf("Download", "Pictures"), viewModel.includedFolders.value)

        // Toggle Camera back on
        viewModel.toggleFolderIncluded("Camera", availableFolders)

        // Should normalize back to emptySet (meaning all folders included)
        assertEquals(emptySet<String>(), viewModel.includedFolders.value)
    }

    @Test
    fun testToggleFolderIncluded_whenDisablingMultipleFolders() = runTest(testDispatcher) {
        SettingsViewModel.engineInit = { _, _, _, _, _, _ -> true }
        SettingsViewModel.testConnectionFn = { true }

        val viewModel = SettingsViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        val availableFolders = listOf("Camera", "Download", "Pictures")

        // Disable Camera -> ["Download", "Pictures"]
        viewModel.toggleFolderIncluded("Camera", availableFolders)

        // Disable Download -> ["Pictures"]
        viewModel.toggleFolderIncluded("Download", availableFolders)

        assertEquals(setOf("Pictures"), viewModel.includedFolders.value)
    }

    @Test
    fun testToggleFolderIncluded_whenLastRemainingFolderToggled_resetsToEmptySet() = runTest(testDispatcher) {
        SettingsViewModel.engineInit = { _, _, _, _, _, _ -> true }
        SettingsViewModel.testConnectionFn = { true }

        val viewModel = SettingsViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        val availableFolders = listOf("Camera", "Download", "Pictures")

        viewModel.toggleFolderIncluded("Camera", availableFolders)
        viewModel.toggleFolderIncluded("Download", availableFolders)
        assertEquals(setOf("Pictures"), viewModel.includedFolders.value)

        // Unchecking the last remaining checked folder sets the "none" flag and empties the set
        viewModel.toggleFolderIncluded("Pictures", availableFolders)
        assertTrue(viewModel.noFoldersSelected.value)
        assertEquals(emptySet<String>(), viewModel.includedFolders.value)
        val prefs = ApplicationProvider.getApplicationContext<android.content.Context>()
            .getSharedPreferences(BranchDamKeys.PREFS_NAME, android.content.Context.MODE_PRIVATE)
        assertTrue(prefs.getBoolean(BranchDamKeys.NO_GALLERY_FOLDERS_SELECTED, false))
        assertEquals(emptySet<String>(), prefs.getStringSet(BranchDamKeys.INCLUDED_GALLERY_FOLDERS, null))

        // Re-checking a folder after all were unchecked clears the flag and includes only the re-checked folder
        viewModel.toggleFolderIncluded("Camera", availableFolders)
        assertFalse(viewModel.noFoldersSelected.value)
        assertEquals(setOf("Camera"), viewModel.includedFolders.value)
    }

    @Test
    fun testToggleFolderIncluded_folderNamedNoneIsAnOrdinaryFolder() = runTest(testDispatcher) {
        SettingsViewModel.engineInit = { _, _, _, _, _, _ -> true }
        SettingsViewModel.testConnectionFn = { true }

        val viewModel = SettingsViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        val availableFolders = listOf("Camera", "__NONE__")

        // Leave only the real "__NONE__" folder checked.
        viewModel.toggleFolderIncluded("Camera", availableFolders)
        assertEquals(setOf("__NONE__"), viewModel.includedFolders.value)
        assertFalse(viewModel.noFoldersSelected.value)

        // A fresh load must not mistake it for the legacy "no folders" marker.
        val reloaded = SettingsViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        assertEquals(setOf("__NONE__"), reloaded.includedFolders.value)
        assertFalse(reloaded.noFoldersSelected.value)
    }

    @Test
    fun testLegacyNoneSentinelMigratedAtStartIsNoFoldersSelected() = runTest(testDispatcher) {
        SettingsViewModel.engineInit = { _, _, _, _, _, _ -> true }
        SettingsViewModel.testConnectionFn = { true }

        val prefs = ApplicationProvider.getApplicationContext<android.content.Context>()
            .getSharedPreferences(BranchDamKeys.PREFS_NAME, android.content.Context.MODE_PRIVATE)
        prefs.edit().putStringSet(BranchDamKeys.INCLUDED_GALLERY_FOLDERS, setOf("__NONE__")).commit()
        // What BranchDamApplication.onCreate does before any screen loads.
        GalleryFolderPrefs.migrateLegacy(prefs)

        val viewModel = SettingsViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()

        assertTrue(viewModel.noFoldersSelected.value)
        assertEquals(emptySet<String>(), viewModel.includedFolders.value)
        assertTrue(prefs.getBoolean(BranchDamKeys.NO_GALLERY_FOLDERS_SELECTED, false))
        assertEquals(emptySet<String>(), prefs.getStringSet(BranchDamKeys.INCLUDED_GALLERY_FOLDERS, null))
    }

    @Test
    fun testApplyPairingConfig_withoutKeyStorageDoesNotConnect() = runTest(testDispatcher) {
        // With no Keystore the key can't be stored, so connect() must
        // refuse instead of initialising the engine with a key that
        // background sync could never read back.
        SettingsViewModel.securePrefsProvider = { null }
        var engineInitCalls = 0
        SettingsViewModel.engineInit = { _, _, _, _, _, _ ->
            engineInitCalls++
            true
        }
        SettingsViewModel.testConnectionFn = { true }

        val viewModel = SettingsViewModel(ApplicationProvider.getApplicationContext())
        advanceUntilIdle()
        val baseline = engineInitCalls

        viewModel.applyPairingConfig(
            PairingConfig(
                serverUrl = "https://branchdam.example.com",
                apiKey = "test-key",  // pragma: allowlist secret
                agentId = "test-agent",
            ),
        )
        advanceUntilIdle()

        assertEquals("engineInit must not run without key storage", baseline, engineInitCalls)
        assertFalse(viewModel.isConnected.value)
        assertTrue(
            "the refusal must be explained",
            viewModel.connectionError.value != null,
        )
    }
}
