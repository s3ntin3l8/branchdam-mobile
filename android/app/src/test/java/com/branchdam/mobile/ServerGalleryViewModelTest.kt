package com.branchdam.mobile

import android.app.Application
import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.servergallery.ServerAsset
import com.branchdam.mobile.servergallery.ServerAssetDetail
import com.branchdam.mobile.servergallery.ServerAssetList
import com.branchdam.mobile.servergallery.formatCamera
import com.branchdam.mobile.servergallery.formatCapturedAt
import com.branchdam.mobile.servergallery.formatDimensions
import com.branchdam.mobile.servergallery.formatDuration
import com.branchdam.mobile.servergallery.formatMegapixels
import com.branchdam.mobile.servergallery.parseServerAssetDetail
import com.branchdam.mobile.servergallery.parseServerAssetList
import com.branchdam.mobile.servergallery.parseServerAssets
import com.branchdam.mobile.ui.servergallery.ServerAssetDetailState
import com.branchdam.mobile.ui.servergallery.ServerGalleryFilter
import com.branchdam.mobile.ui.servergallery.ServerGalleryViewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
class ServerGalleryViewModelTest {

    private val testDispatcher = StandardTestDispatcher()

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    @Test
    fun parseServerAssets_decodesJsonArray() {
        val json = """
            [
                {
                    "localId": "content://media/external/images/media/1",
                    "nodeUuid": "node-1",
                    "blake3Hash": "hash-1",
                    "filename": "IMG_0001.JPG",
                    "sizeBytes": 1048576,
                    "capturedAtUnix": 1700000000,
                    "isOffloaded": true,
                    "lifecycleState": "ACTIVE"
                }
            ]
        """.trimIndent()

        val assets = parseServerAssets(json)
        assertEquals(1, assets.size)
        assertEquals("node-1", assets[0].nodeUuid)
        assertEquals("hash-1", assets[0].blake3Hash)
        assertEquals("IMG_0001.JPG", assets[0].filename)
        assertTrue(assets[0].isOffloaded)
    }

    @Test
    fun parseServerAssets_handlesEmptyJson() {
        assertEquals(emptyList<ServerAsset>(), parseServerAssets(null))
        assertEquals(emptyList<ServerAsset>(), parseServerAssets(""))
        assertEquals(emptyList<ServerAsset>(), parseServerAssets("[]"))
    }

    @Test
    fun viewModel_loadsAssetsAndAppliesFilters() = runTest(testDispatcher) {
        val app = ApplicationProvider.getApplicationContext<Application>()
        val mockAssets = listOf(
            ServerAsset(
                localId = "loc-1",
                nodeUuid = "node-1",
                blake3Hash = "hash1",
                filename = "Photo1.JPG",
                sizeBytes = 1000,
                isOffloaded = true
            ),
            ServerAsset(
                localId = "loc-2",
                nodeUuid = "node-2",
                blake3Hash = "hash2",
                filename = "Photo2.DNG",
                sizeBytes = 2000,
                isOffloaded = false
            )
        )

        val vm = ServerGalleryViewModel(
            app,
            getEngineAssets = { ServerAssetList(mockAssets) },
            localUrisProvider = { mapOf("loc-2" to android.net.Uri.parse("content://media/external/images/media/2")) },
            ioDispatcher = testDispatcher
        )
        testDispatcher.scheduler.advanceUntilIdle()

        val state = vm.uiState.value
        assertFalse(state.isLoading)
        assertEquals(2, state.items.size)
        assertEquals(2, state.filteredItems.size)
        assertEquals(3000L, state.totalBytes)

        // Filter: Offloaded only
        vm.setFilter(ServerGalleryFilter.OFFLOADED_ONLY)
        val offloadedState = vm.uiState.value
        assertEquals(1, offloadedState.filteredItems.size)
        assertEquals("node-1", offloadedState.filteredItems[0].nodeUuid)

        // Search query
        vm.setFilter(ServerGalleryFilter.ALL)
        vm.setSearchQuery("Photo2")
        val searchState = vm.uiState.value
        assertEquals(1, searchState.filteredItems.size)
        assertEquals("node-2", searchState.filteredItems[0].nodeUuid)
    }

    @Test
    fun serverOnlyAssetsAreCloudOnlyAndNotOnDevice() = runTest(testDispatcher) {
        val app = ApplicationProvider.getApplicationContext<Application>()
        val assets = listOf(
            // Held by another device: the core hands it over with no local id.
            ServerAsset(nodeUuid = "n-server", blake3Hash = "h1", filename = "Elsewhere.JPG", sizeBytes = 10, isOffloaded = true),
            ServerAsset(localId = "content://media/external/images/media/7", nodeUuid = "n-here", blake3Hash = "h2", filename = "Here.JPG", sizeBytes = 20),
        )
        val vm = ServerGalleryViewModel(
            app,
            getEngineAssets = { ServerAssetList(assets) },
            localUrisProvider = {
                mapOf(
                    "content://media/external/images/media/7" to
                        android.net.Uri.parse("content://media/external/images/media/7"),
                )
            },
            ioDispatcher = testDispatcher,
        )
        testDispatcher.scheduler.advanceUntilIdle()

        assertEquals(setOf("n-server", "n-here"), vm.uiState.value.filteredItems.map { it.nodeUuid }.toSet())
        vm.setFilter(ServerGalleryFilter.OFFLOADED_ONLY)
        assertEquals(listOf("n-server"), vm.uiState.value.filteredItems.map { it.nodeUuid })
        vm.setFilter(ServerGalleryFilter.ON_DEVICE_ONLY)
        assertEquals(listOf("n-here"), vm.uiState.value.filteredItems.map { it.nodeUuid })
    }

    @Test
    fun serverOnlyFilterShowsOnlyAssetsThisPhoneNeverHadAndKeepsTheNewFields() = runTest(testDispatcher) {
        val app = ApplicationProvider.getApplicationContext<Application>()
        val assets = listOf(
            ServerAsset(
                nodeUuid = "n-server", blake3Hash = "h1", filename = "Elsewhere.JPG", isOffloaded = true,
                serverOnly = true, mimeType = "image/jpeg", verified = true, tier = "TIER3_MASTER_ARCHIVE", lifecycleState = "HIDDEN",
            ),
            // Reclaimed from this phone: offloaded, but not server-only.
            ServerAsset(localId = "content://media/external/images/media/8", nodeUuid = "n-reclaimed", blake3Hash = "h2", filename = "Gone.JPG", isOffloaded = true),
        )
        val vm = ServerGalleryViewModel(
            app,
            getEngineAssets = { ServerAssetList(assets) },
            localUrisProvider = { emptyMap() },
            ioDispatcher = testDispatcher,
        )
        testDispatcher.scheduler.advanceUntilIdle()

        vm.setFilter(ServerGalleryFilter.SERVER_ONLY)
        val shown = vm.uiState.value.filteredItems
        assertEquals(listOf("n-server"), shown.map { it.nodeUuid })
        assertEquals("image/jpeg", shown[0].mimeType)
        assertTrue(shown[0].verified)
        assertEquals("TIER3_MASTER_ARCHIVE", shown[0].tier)
        assertEquals("HIDDEN", shown[0].lifecycleState)
        vm.setFilter(ServerGalleryFilter.OFFLOADED_ONLY)
        assertEquals(listOf("n-reclaimed"), vm.uiState.value.filteredItems.map { it.nodeUuid })
    }

    @Test
    fun parseServerAssets_readsTypeVerificationTierAndServerOnly() {
        val a = parseServerAssets(
            """[{"nodeUuid":"n","mimeType":"video/mp4","verified":true,"tier":"TIER1_HOT","serverOnly":true}]""",
        ).single()
        assertEquals("video/mp4", a.mimeType)
        assertTrue(a.verified)
        assertEquals("TIER1_HOT", a.tier)
        assertTrue(a.serverOnly)
        assertEquals(false, parseServerAssets("""[{"nodeUuid":"n"}]""").single().serverOnly)
    }

    @Test
    fun failedFetchShowsTheErrorAndKeepsThePreviousList() = runTest(testDispatcher) {
        val app = ApplicationProvider.getApplicationContext<Application>()
        var fail = false
        val vm = ServerGalleryViewModel(
            app,
            getEngineAssets = {
                if (fail) throw java.io.IOException("branchdam: AUTH_FAILED: rejected")
                ServerAssetList(listOf(ServerAsset(nodeUuid = "n1", blake3Hash = "h1", filename = "A.JPG", sizeBytes = 5, isOffloaded = true)))
            },
            localUrisProvider = { emptyMap() },
            ioDispatcher = testDispatcher,
        )
        testDispatcher.scheduler.advanceUntilIdle()
        assertEquals(1, vm.uiState.value.items.size)

        fail = true
        vm.refresh()
        testDispatcher.scheduler.advanceUntilIdle()

        val state = vm.uiState.value
        assertFalse(state.isLoading)
        assertEquals(app.getString(R.string.sync_repair_required), state.loadError)
        assertTrue(state.needsRepair)
        assertEquals("a failed refresh does not blank the list", 1, state.items.size)
    }

    @Test
    fun networkFailureKeepsTheGenericMessage() = runTest(testDispatcher) {
        val app = ApplicationProvider.getApplicationContext<Application>()
        val vm = ServerGalleryViewModel(
            app,
            getEngineAssets = { throw java.io.IOException("branchdam: NETWORK_ERROR: unreachable") },
            localUrisProvider = { emptyMap() },
            ioDispatcher = testDispatcher,
        )
        testDispatcher.scheduler.advanceUntilIdle()

        assertEquals("branchdam: NETWORK_ERROR: unreachable", vm.uiState.value.loadError)
        assertFalse(vm.uiState.value.needsRepair)
    }

    @Test
    fun serverUnsupportedShowsTheUpdateServerMessageAndKeepsThePreviousList() = runTest(testDispatcher) {
        val app = ApplicationProvider.getApplicationContext<Application>()
        var fail = false
        val vm = ServerGalleryViewModel(
            app,
            getEngineAssets = {
                if (fail) throw java.io.IOException("branchdam: SERVER_UNSUPPORTED: server does not support the asset list endpoint")
                ServerAssetList(listOf(ServerAsset(nodeUuid = "n1", blake3Hash = "h1", filename = "A.JPG", sizeBytes = 5, isOffloaded = true)))
            },
            localUrisProvider = { emptyMap() },
            ioDispatcher = testDispatcher,
        )
        testDispatcher.scheduler.advanceUntilIdle()
        fail = true
        vm.refresh()
        testDispatcher.scheduler.advanceUntilIdle()

        val state = vm.uiState.value
        assertEquals(app.getString(R.string.server_gallery_server_unsupported), state.loadError)
        assertEquals(1, state.items.size)
    }

    @Test
    fun unavailableEngineIsAnErrorNotAnEmptyServer() = runTest(testDispatcher) {
        val app = ApplicationProvider.getApplicationContext<Application>()
        val vm = ServerGalleryViewModel(
            app,
            getEngineAssets = { null },
            localUrisProvider = { emptyMap() },
            ioDispatcher = testDispatcher,
        )
        testDispatcher.scheduler.advanceUntilIdle()

        assertEquals(app.getString(R.string.server_gallery_engine_not_ready), vm.uiState.value.loadError)
    }

    @Test
    fun aSupersededLoadDoesNotOverwriteTheNewerOne() = runTest(testDispatcher) {
        val app = ApplicationProvider.getApplicationContext<Application>()
        var call = 0
        val vm = ServerGalleryViewModel(
            app,
            getEngineAssets = {
                call++
                ServerAssetList(listOf(ServerAsset(nodeUuid = "load-$call", blake3Hash = "h$call", filename = "F$call.JPG", isOffloaded = true)))
            },
            localUrisProvider = { emptyMap() },
            ioDispatcher = testDispatcher,
        )
        // Second load starts before the first has run.
        vm.refresh()
        testDispatcher.scheduler.advanceUntilIdle()

        assertEquals(listOf("load-1"), vm.uiState.value.items.map { it.nodeUuid })
        assertEquals("the cancelled first load never fetched", 1, call)
    }

    @Test
    fun parseServerAssetList_readsTheTruncationFlag() {
        val json = """{"truncated":true,"assets":[{"nodeUuid":"n1","blake3Hash":"h1"}]}"""
        val list = parseServerAssetList(json)
        assertTrue(list.truncated)
        assertEquals(listOf("n1"), list.assets.map { it.nodeUuid })
        assertFalse(parseServerAssetList("""{"assets":[]}""").truncated)
        assertFalse(parseServerAssetList(null).truncated)
    }

    @Test
    fun truncatedListMarksTheCountAsALowerBoundAndSurvivesFilteringAndRefresh() = runTest(testDispatcher) {
        val app = ApplicationProvider.getApplicationContext<Application>()
        var truncated = true
        val vm = ServerGalleryViewModel(
            app,
            getEngineAssets = {
                ServerAssetList(
                    listOf(ServerAsset(nodeUuid = "n1", blake3Hash = "h1", filename = "A.JPG", sizeBytes = 5, isOffloaded = true)),
                    truncated = truncated,
                )
            },
            localUrisProvider = { emptyMap() },
            ioDispatcher = testDispatcher,
        )
        testDispatcher.scheduler.advanceUntilIdle()
        assertTrue(vm.uiState.value.truncated)
        assertEquals(1, vm.uiState.value.totalCount)

        vm.setFilter(ServerGalleryFilter.ON_DEVICE_ONLY)
        vm.setSearchQuery("zzz")
        assertTrue("filtering keeps the flag", vm.uiState.value.truncated)

        truncated = false
        vm.refresh()
        testDispatcher.scheduler.advanceUntilIdle()
        assertFalse("a complete refresh clears the flag", vm.uiState.value.truncated)
    }

    private fun detailVm(app: Application, load: (String) -> ServerAssetDetail?) = ServerGalleryViewModel(
        app,
        getEngineAssets = { ServerAssetList(emptyList()) },
        getEngineAssetDetail = load,
        localUrisProvider = { emptyMap() },
        ioDispatcher = testDispatcher,
    )

    @Test
    fun detail_loadedState() = runTest(testDispatcher) {
        val app = ApplicationProvider.getApplicationContext<Application>()
        val detail = parseServerAssetDetail(
            """{"nodeUuid":"n1","capturedAt":"2025-10-09T08:06:40+02:00","captureTimeSource":"exif_local",
               "cameraMake":"Canon","cameraModel":"EOS R5","lensModel":"RF24-70mm","width":1920,"height":1080,
               "durationMs":12500,"thumbState":"READY","tags":["holiday","sunset"]}""",
        )!!
        val vm = detailVm(app) { detail }
        testDispatcher.scheduler.advanceUntilIdle()
        assertEquals(ServerAssetDetailState.Idle, vm.uiState.value.detail)

        vm.loadDetail("n1")
        assertEquals(ServerAssetDetailState.Loading("n1"), vm.uiState.value.detail)
        testDispatcher.scheduler.advanceUntilIdle()
        val state = vm.uiState.value.detail as ServerAssetDetailState.Loaded
        assertEquals("EOS R5", state.detail.cameraModel)
        assertEquals(listOf("holiday", "sunset"), state.detail.tags)
    }

    @Test
    fun detail_errorKeepsTheListFieldsAndShowsANote() = runTest(testDispatcher) {
        val app = ApplicationProvider.getApplicationContext<Application>()
        val vm = detailVm(app) { throw RuntimeException("branchdam: NETWORK_ERROR: boom") }
        testDispatcher.scheduler.advanceUntilIdle()
        vm.loadDetail("n1")
        testDispatcher.scheduler.advanceUntilIdle()
        val state = vm.uiState.value.detail as ServerAssetDetailState.Failed
        assertEquals(app.getString(R.string.server_gallery_detail_load_failed), state.message)
        assertFalse(vm.uiState.value.isLoading)
    }

    @Test
    fun detail_serverUnsupportedMessage() = runTest(testDispatcher) {
        val app = ApplicationProvider.getApplicationContext<Application>()
        val vm = detailVm(app) { throw RuntimeException("branchdam: SERVER_UNSUPPORTED: no detail route") }
        testDispatcher.scheduler.advanceUntilIdle()
        vm.loadDetail("n1")
        testDispatcher.scheduler.advanceUntilIdle()
        val state = vm.uiState.value.detail as ServerAssetDetailState.Failed
        assertEquals("Update the branchDAM server to see more details", state.message)
    }

    @Test
    fun detail_cancelDropsTheLoadAndASecondOpenReloads() = runTest(testDispatcher) {
        val app = ApplicationProvider.getApplicationContext<Application>()
        var calls = 0
        val vm = detailVm(app) { calls++; ServerAssetDetail(nodeUuid = it) }
        testDispatcher.scheduler.advanceUntilIdle()
        vm.loadDetail("n1")
        vm.cancelDetail()
        testDispatcher.scheduler.advanceUntilIdle()
        assertEquals(ServerAssetDetailState.Idle, vm.uiState.value.detail)
        vm.loadDetail("n1")
        testDispatcher.scheduler.advanceUntilIdle()
        assertTrue(vm.uiState.value.detail is ServerAssetDetailState.Loaded)
        vm.loadDetail("n1") // already loaded: kept
        testDispatcher.scheduler.advanceUntilIdle()
        assertEquals(1, calls)
    }

    @Test
    fun detailFormatting() {
        assertEquals("4032 × 3024", formatDimensions(4032, 3024))
        assertEquals("12.2 MP", formatMegapixels(4032, 3024))
        assertNull(formatDimensions(0, 10))
        assertEquals("0:12", formatDuration(12_500))
        assertEquals("1:02:03", formatDuration(3_723_000))
        assertNull(formatDuration(0))
        assertEquals("Canon EOS R5", formatCamera("Canon", "EOS R5"))
        assertEquals("Canon EOS R5", formatCamera("Canon", "Canon EOS R5"))
        assertNull(formatCamera("", ""))
        assertEquals("2025-10-09 08:06:40 UTC+02:00", formatCapturedAt("2025-10-09T08:06:40+02:00"))
        assertNull(formatCapturedAt(""))
        assertEquals("garbage", formatCapturedAt("garbage"))
    }
}
