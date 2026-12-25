package com.branchdam.mobile.ui.sync

import androidx.compose.foundation.layout.Column
import androidx.compose.ui.test.assertTextEquals
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.ServerStorage
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SyncStatusServerStorageTest {
    @get:Rule
    val composeRule = createComposeRule()

    private fun show(storage: ServerStorage) {
        composeRule.setContent {
            Column {
                ServerStorageBanner(storage)
                if (storage.known) ServerFreeSpaceRow(storage)
            }
        }
    }

    @Test
    fun pausedShowsTheBannerAndTheFreeSpace() {
        show(ServerStorage(known = true, freeBytes = 1_319_413_953_331L, totalBytes = 2L shl 40, lowSpace = true, paused = true))
        composeRule.onNodeWithTag(SERVER_STORAGE_FULL_BANNER_TAG).assertExists()
        composeRule.onNodeWithTag(SERVER_FREE_SPACE_TAG, useUnmergedTree = true).assertExists()
        composeRule.onNodeWithTag(SERVER_FREE_SPACE_TAG).assertTextEquals("Server: 1.2 TB free")
    }

    @Test
    fun notPausedShowsFreeSpaceWithoutBanner() {
        show(ServerStorage(known = true, freeBytes = 5L shl 30, totalBytes = 10L shl 30))
        composeRule.onNodeWithTag(SERVER_STORAGE_FULL_BANNER_TAG).assertDoesNotExist()
        composeRule.onNodeWithTag(SERVER_FREE_SPACE_TAG).assertTextEquals("Server: 5.0 GB free")
    }

    @Test
    fun unknownShowsNeither() {
        show(ServerStorage.UNKNOWN)
        composeRule.onNodeWithTag(SERVER_STORAGE_FULL_BANNER_TAG).assertDoesNotExist()
        composeRule.onNodeWithTag(SERVER_FREE_SPACE_TAG).assertDoesNotExist()
    }

    @Test
    fun failedUploadsRowShowsTheCountAndRetries() {
        var retries = 0
        composeRule.setContent { FailedUploadsRow(count = 3L, retryEnabled = true, onRetry = { retries++ }) }
        composeRule.onNodeWithText("3 uploads failed").assertExists()
        composeRule.onNodeWithTag(FAILED_UPLOADS_RETRY_TAG).performClick()
        assertEquals(1, retries)
    }

    @Test
    fun parsesTheCoreJson() {
        val st = EngineHolder.parseServerStorage(
            """{"known":true,"freeBytes":100,"totalBytes":1000,"lowSpace":true,"paused":true}""",
        )
        assertEquals(ServerStorage(true, 100, 1000, lowSpace = true, paused = true), st)
        assertFalse(EngineHolder.parseServerStorage("{}").known)
        assertFalse(EngineHolder.parseServerStorage("not json").paused)
        assertTrue(EngineHolder.parseServerStorage(null) == ServerStorage.UNKNOWN)
    }
}
