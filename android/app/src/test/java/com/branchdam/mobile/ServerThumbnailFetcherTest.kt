package com.branchdam.mobile

import android.net.Uri
import com.branchdam.mobile.ui.components.ServerThumbnail
import com.branchdam.mobile.ui.servergallery.ServerAssetItem
import com.branchdam.mobile.ui.servergallery.thumbnailModel
import java.io.File
import java.util.concurrent.atomic.AtomicInteger
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ServerThumbnailFetcherTest {
    @get:Rule
    val tmp = TemporaryFolder()

    private val node = "0b6f6c9e-1f0a-4c1e-8a57-3f1d2b9c7a10"

    @Before
    fun setUp() {
        EngineHolder.resetStateForTest()
        EngineHolder.setStateForTest(nativeAvailable = true, initialized = true)
        val cache = tmp.newFolder("cache")
        EngineHolder.thumbnailCacheDirProvider = { cache }
    }

    @After
    fun tearDown() = EngineHolder.resetStateForTest()

    @Test
    fun secondRequestUsesTheCacheFileWithoutCallingTheEngine() {
        val calls = AtomicInteger()
        EngineHolder.fetchServerThumbnailBinding = { _, dest ->
            calls.incrementAndGet()
            File(dest).writeBytes(byteArrayOf(1, 2, 3))
            true
        }
        val first = EngineHolder.fetchServerThumbnail(node)
        val second = EngineHolder.fetchServerThumbnail(node)
        assertEquals(1, calls.get())
        assertEquals(first, second)
        assertEquals("server_thumbs/$node.jpg", first!!.parentFile!!.name + "/" + first.name)
    }

    @Test
    fun missingThumbnailReturnsNullAndIsNotAskedAgainSoon() {
        val calls = AtomicInteger()
        EngineHolder.fetchServerThumbnailBinding = { _, _ -> calls.incrementAndGet(); false }
        assertNull(EngineHolder.fetchServerThumbnail(node))
        assertNull(EngineHolder.fetchServerThumbnail(node))
        assertEquals(1, calls.get())
    }

    @Test
    fun bindingFailureReturnsNull() {
        EngineHolder.fetchServerThumbnailBinding = { _, _ -> throw RuntimeException("AUTH_FAILED") }
        assertNull(EngineHolder.fetchServerThumbnail(node))
    }

    @Test
    fun nonUuidNodeIsRefusedBeforeTouchingTheEngineOrDisk() {
        val calls = AtomicInteger()
        EngineHolder.fetchServerThumbnailBinding = { _, _ -> calls.incrementAndGet(); true }
        assertNull(EngineHolder.fetchServerThumbnail("../../x"))
        assertEquals(0, calls.get())
    }

    @Test
    fun serverOnlyItemModelIsServerThumbnailAndLocalItemKeepsItsUri() {
        val serverOnly = item(contentUri = null)
        assertEquals(ServerThumbnail(node), thumbnailModel(serverOnly))
        val uri = Uri.parse("content://media/external/images/media/7")
        assertEquals(uri, thumbnailModel(item(contentUri = uri)))
        assertNull(thumbnailModel(item(contentUri = null).copy(nodeUuid = "")))
    }

    private fun item(contentUri: Uri?) = ServerAssetItem(
        nodeUuid = node, localId = "", blake3Hash = "", filename = "a.jpg", sizeBytes = 1,
        capturedAtUnix = 0, isOffloaded = true, hasLocalCopy = false, contentUri = contentUri,
    )
}
