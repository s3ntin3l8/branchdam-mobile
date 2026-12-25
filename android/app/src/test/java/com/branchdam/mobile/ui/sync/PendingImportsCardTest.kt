package com.branchdam.mobile.ui.sync

import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import com.branchdam.mobile.PendingImport
import com.branchdam.mobile.service.ImportConfirmationNotifier
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class PendingImportsCardTest {
    @get:Rule
    val composeRule = createComposeRule()

    private val pending = listOf("a", "b").map {
        PendingImport(it, "/$it.jpg", "$it.jpg", "image/jpeg", 1L, 1L, 1L)
    }
    private val taps = mutableListOf<Pair<String, List<PendingImport>>>()

    private fun show(rows: List<PendingImport>, busy: Boolean = false) {
        composeRule.setContent {
            PendingImportsCard(rows, busy) { action, shown -> taps += action to shown }
        }
    }

    @Test
    fun eachButtonPassesItsActionAndTheShownRows() {
        show(pending)
        composeRule.onNodeWithTag(PENDING_IMPORTS_CARD_TAG).assertExists()
        composeRule.onNodeWithText("2 photos and videos are waiting to be imported").assertExists()

        listOf("Import now", "Later", "Skip").forEach { composeRule.onNodeWithText(it).performClick() }

        assertEquals(
            listOf(
                ImportConfirmationNotifier.ACTION_IMPORT_NOW to pending,
                ImportConfirmationNotifier.ACTION_LATER to pending,
                ImportConfirmationNotifier.ACTION_SKIP to pending,
            ),
            taps,
        )
    }

    @Test
    fun busyDisablesTheButtons() {
        show(pending, busy = true)
        listOf("Import now", "Later", "Skip").forEach { composeRule.onNodeWithText(it).assertIsNotEnabled() }
    }

    @Test
    fun nothingPendingShowsNoCard() {
        show(emptyList())
        composeRule.onNodeWithTag(PENDING_IMPORTS_CARD_TAG).assertDoesNotExist()
    }
}
