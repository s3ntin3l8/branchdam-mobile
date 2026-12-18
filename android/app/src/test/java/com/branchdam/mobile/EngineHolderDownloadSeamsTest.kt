package com.branchdam.mobile

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

/** The download/downloaded-copy entry points of [EngineHolder] that the save flow and `TrashSyncObserver` rely on. */
class EngineHolderDownloadSeamsTest {

    @Before
    fun setUp() {
        EngineHolder.resetStateForTest()
    }

    @After
    fun tearDown() {
        EngineHolder.resetStateForTest()
    }

    @Test
    fun isDownloadedCopyThrowsWhenTheEngineIsNotOpen() {
        EngineHolder.setStateForTest(nativeAvailable = true, initialized = false)
        EngineHolder.isDownloadedCopyBinding = { true }

        try {
            EngineHolder.isDownloadedCopy("content://media/external/images/media/1")
            fail("an unanswerable check must throw so callers keep the server master")
        } catch (_: IllegalStateException) {
            // expected
        }
    }

    @Test
    fun isDownloadedCopyIsFalseWithoutTheNativeLibrary() {
        EngineHolder.setStateForTest(nativeAvailable = false, initialized = false)
        assertFalse(EngineHolder.isDownloadedCopy("content://media/external/images/media/1"))
    }

    @Test
    fun bindingsAreReachedThroughTheSeamsWhenTheEngineIsOpen() {
        EngineHolder.setStateForTest(nativeAvailable = true, initialized = true)
        val calls = mutableListOf<String>()
        EngineHolder.isDownloadedCopyBinding = { calls += "is:$it"; it.endsWith("/1") }
        EngineHolder.downloadServerAssetBinding = { n, h, d -> calls += "download:$n:$h:$d" }
        EngineHolder.cancelServerDownloadBinding = { calls += "cancel" }
        EngineHolder.serverDownloadProgressBinding = { """{"bytes":1}""" }
        EngineHolder.recordDownloadedMediaBinding = { l, n, h, s, m -> calls += "record:$l:$n:$h:$s:$m" }
        EngineHolder.forgetDownloadedMediaBinding = { calls += "forget:$it" }

        assertTrue(EngineHolder.isDownloadedCopy("u/1"))
        assertFalse(EngineHolder.isDownloadedCopy("u/2"))
        EngineHolder.downloadServerAsset("n", "h", "/d")
        EngineHolder.cancelServerDownload()
        EngineHolder.recordDownloadedMedia("u/1", "n", "h", 0L, 0L)
        EngineHolder.forgetDownloadedMedia("u/1")

        assertEquals("""{"bytes":1}""", EngineHolder.serverDownloadProgress())
        assertEquals(
            listOf("is:u/1", "is:u/2", "download:n:h:/d", "cancel", "record:u/1:n:h:0:0", "forget:u/1"),
            calls,
        )
    }

    @Test
    fun cancelStillReachesTheBindingAndProgressReturnsEmptyWhenTheEngineIsNotOpen() {
        EngineHolder.setStateForTest(nativeAvailable = true, initialized = false)
        var cancelled = false
        EngineHolder.cancelServerDownloadBinding = { cancelled = true }
        EngineHolder.serverDownloadProgressBinding = { """{"bytes":1}""" }

        assertEquals("{}", EngineHolder.serverDownloadProgress())
        EngineHolder.cancelServerDownload() // reaches the binding; it is safe to cancel
        assertTrue(cancelled)
    }
}
