package com.branchdam.mobile.ui.gallery

import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DeleteChoiceButtonsTest {
    @get:Rule
    val composeRule = createComposeRule()

    private fun show(offerServerTrash: Boolean, log: MutableList<String>) {
        composeRule.setContent {
            DeleteChoiceButtons(
                enabled = true,
                offerServerTrash = offerServerTrash,
                onPhoneOnly = { log += "here" },
                onAlsoServer = { log += "everywhere" },
            )
        }
    }

    @Test
    fun phoneOnlyButtonChoosesHere() {
        val log = mutableListOf<String>()
        show(true, log)
        composeRule.onNodeWithTag(DELETE_PHONE_ONLY_TAG).performClick()
        assertEquals(listOf("here"), log)
    }

    @Test
    fun alsoServerButtonChoosesEverywhere() {
        val log = mutableListOf<String>()
        show(true, log)
        composeRule.onNodeWithTag(DELETE_ALSO_SERVER_TAG).performClick()
        assertEquals(listOf("everywhere"), log)
    }

    @Test
    fun notBackedUpOffersOnlyThePhoneAction() {
        show(false, mutableListOf())
        composeRule.onNodeWithTag(DELETE_PHONE_ONLY_TAG).assertExists()
        composeRule.onNodeWithTag(DELETE_ALSO_SERVER_TAG).assertDoesNotExist()
    }
}
