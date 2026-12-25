package com.branchdam.mobile.ui.sync

import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SyncStatusUpdateRequiredTest {
    @get:Rule
    val composeRule = createComposeRule()

    @Test
    fun updateRequiredShowsTheBanner() {
        composeRule.setContent { UpdateRequiredBanner("0.9.0") }
        composeRule.onNodeWithTag(UPDATE_REQUIRED_BANNER_TAG).assertExists()
        composeRule.onNodeWithText("Update required: server needs v0.9.0").assertExists()
    }

    @Test
    fun noRequiredVersionHidesTheBanner() {
        composeRule.setContent { UpdateRequiredBanner("") }
        composeRule.onNodeWithTag(UPDATE_REQUIRED_BANNER_TAG).assertDoesNotExist()
    }
}
