package com.branchdam.mobile

import android.app.Application
import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.servergallery.ServerAsset
import com.branchdam.mobile.servergallery.parseServerAssets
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
            getEngineAssets = { mockAssets },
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
}
