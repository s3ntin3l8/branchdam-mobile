package com.branchdam.mobile.ui.gallery

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.material3.Text
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.dp
import com.branchdam.mobile.observer.MediaItem
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZonedDateTime
import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w360dp-h640dp")
class GalleryScrubberTest {
    @get:Rule
    val composeRule = createComposeRule()

    private val zone = ZoneId.of("Europe/Berlin")

    /** [perDay] items on each of [days] consecutive days, newest first. */
    private fun entries(days: Int, perDay: Int): List<GalleryGridEntry> {
        val items = (0 until days).flatMap { d ->
            (0 until perDay).map { n ->
                val id = (d * perDay + n + 1).toLong()
                val at = ZonedDateTime.of(2026, 8, 12, 12, 0, 0, 0, zone).minusDays(d.toLong())
                GalleryItem(
                    MediaItem(
                        id = id, contentUri = "content://media/$id", filePath = "/p/$id",
                        displayName = "IMG_$id.jpg", mimeType = "image/jpeg", sizeBytes = 1L,
                        dateTakenUnix = at.toEpochSecond(), isRaw = false,
                    )
                )
            }
        }
        return buildGridEntries(
            items, GallerySortProperty.DATE, GalleryGrouping.DAY, zone,
            LocalDate.of(2026, 8, 12), GalleryGroupLabels(), Locale.US,
        )
    }

    @Test
    fun gridRendersHeaderBeforeFirstItemOfEachDay() {
        val all = entries(days = 2, perDay = 2)
        composeRule.setContent {
            GalleryEntriesGrid(
                entries = all,
                gridState = rememberLazyGridState(),
                isSelectionMode = false,
                onHeaderClick = {},
                modifier = Modifier.fillMaxWidth().height(600.dp),
            ) { item ->
                Box(Modifier.height(80.dp).testTag("item_${item.mediaItem.id}")) { Text("x") }
            }
        }
        val headers = composeRule.onAllNodesWithTag(GALLERY_HEADER_TAG)
        headers.assertCountEquals(2)
        val firstHeaderBottom = headers[0].getUnclippedBoundsInRoot().bottom
        val firstItemTop = composeRule.onNodeWithTag("item_1").getUnclippedBoundsInRoot().top
        assertTrue("header sits above the first item of the day", firstHeaderBottom <= firstItemTop)
        val secondHeaderBottom = headers[1].getUnclippedBoundsInRoot().bottom
        val thirdItemTop = composeRule.onNodeWithTag("item_3").getUnclippedBoundsInRoot().top
        assertTrue("second header sits above the first item of day two", secondHeaderBottom <= thirdItemTop)
        // The full-width header spans the whole row; items share the row below it.
        assertEquals(
            composeRule.onNodeWithTag("item_1").getUnclippedBoundsInRoot().top,
            composeRule.onNodeWithTag("item_2").getUnclippedBoundsInRoot().top,
        )
    }

    @Test
    fun draggingScrubberToBottomJumpsToLastIndex() {
        val all = entries(days = 40, perDay = 5)
        lateinit var state: LazyGridState
        composeRule.setContent {
            state = rememberLazyGridState()
            Box(Modifier.fillMaxWidth().height(600.dp)) {
                GalleryEntriesGrid(
                    entries = all,
                    gridState = state,
                    isSelectionMode = false,
                    onHeaderClick = {},
                    modifier = Modifier.fillMaxWidth().height(600.dp),
                ) { item ->
                    Box(Modifier.height(80.dp).testTag("item_${item.mediaItem.id}")) { Text("x") }
                }
                GalleryDateScrubber(
                    gridState = state,
                    entries = all,
                    modifier = Modifier.align(Alignment.CenterEnd),
                    autoHide = false,
                )
            }
        }
        composeRule.onNodeWithTag(GALLERY_SCRUBBER_TAG).assertIsDisplayed()
        assertEquals(0, state.firstVisibleItemIndex)

        composeRule.onNodeWithTag(GALLERY_SCRUBBER_TAG).performTouchInput {
            down(topCenter)
            moveTo(bottomCenter)
            up()
        }
        composeRule.waitForIdle()
        // scrollToItem clamps so the last page stays full: the first visible
        // item is near the end, well past the middle.
        assertTrue(
            "expected near the end, was ${state.firstVisibleItemIndex} of ${all.size}",
            state.firstVisibleItemIndex > all.size * 3 / 4,
        )
    }
}
