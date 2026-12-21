package com.branchdam.mobile.ui.gallery

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.click
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ApplicationProvider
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
import org.robolectric.annotation.GraphicsMode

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
                selectedIds = emptySet(),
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
    fun sectionHeaderLongPressStartsSelectionAndTapsToggleTheSection() {
        val all = entries(days = 2, perDay = 2)
        val viewModel = GalleryViewModel(ApplicationProvider.getApplicationContext())
        composeRule.setContent {
            val selectedIds by viewModel.selectedItemIds.collectAsState()
            GalleryEntriesGrid(
                entries = all,
                gridState = rememberLazyGridState(),
                selectedIds = selectedIds,
                onHeaderClick = { viewModel.toggleSection(it.items) },
                modifier = Modifier.fillMaxWidth().height(600.dp),
            ) { item ->
                val id = item.mediaItem.id
                Box(
                    Modifier.height(80.dp).testTag("item_$id")
                        .clickable { viewModel.toggleSelection(id) },
                )
            }
        }

        val header = composeRule.onAllNodesWithTag(GALLERY_HEADER_TAG)[0]
        header.performTouchInput { click() }
        header.assert(SemanticsMatcher.keyNotDefined(SemanticsProperties.ToggleableState))
        assertTrue(viewModel.selectedItemIds.value.isEmpty())

        header.performTouchInput { longClick() }
        header.assert(SemanticsMatcher.expectValue(SemanticsProperties.ToggleableState, ToggleableState.On))
        header.assertTextContains("2 of 2", substring = true)
        assertEquals(setOf(1L, 2L), viewModel.selectedItemIds.value)

        // Keep another day selected so the checkbox stays visible after clearing this one.
        composeRule.onNodeWithTag("item_3").performTouchInput { click() }
        header.performTouchInput { click() }
        header.assert(SemanticsMatcher.expectValue(SemanticsProperties.ToggleableState, ToggleableState.Off))
        assertEquals(setOf(3L), viewModel.selectedItemIds.value)

        composeRule.onNodeWithTag("item_1").performTouchInput { click() }
        header.assert(SemanticsMatcher.expectValue(SemanticsProperties.ToggleableState, ToggleableState.Indeterminate))
        header.assertTextContains("1 of 2", substring = true)
        header.performTouchInput { click() }
        header.assert(SemanticsMatcher.expectValue(SemanticsProperties.ToggleableState, ToggleableState.On))
        assertEquals(setOf(1L, 2L, 3L), viewModel.selectedItemIds.value)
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
                    selectedIds = emptySet(),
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

    @Test
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun draggingScrubberShowsSingleLineBubbleAndMeetsMinTouchTargetWidth() {
        val items = (0 until 6).flatMap { m ->
            val at = ZonedDateTime.of(2026, 8, 15, 12, 0, 0, 0, zone).minusMonths(m.toLong())
            (0 until 15).map { n ->
                val id = (m * 15 + n + 1).toLong()
                GalleryItem(
                    MediaItem(
                        id = id, contentUri = "content://media/$id", filePath = "/p/$id",
                        displayName = "IMG_$id.jpg", mimeType = "image/jpeg", sizeBytes = 1L,
                        dateTakenUnix = at.toEpochSecond(), isRaw = false,
                    )
                )
            }
        }
        val all = buildGridEntries(
            items, GallerySortProperty.DATE, GalleryGrouping.DAY, zone,
            LocalDate.of(2026, 8, 15), GalleryGroupLabels(), Locale.US,
        )
        val allBubbles = all.mapNotNull { it.bubble }.toSet()
        var labelLargeLineHeight = 0.dp
        lateinit var state: LazyGridState
        composeRule.setContent {
            val density = LocalDensity.current
            labelLargeLineHeight = with(density) { MaterialTheme.typography.labelLarge.lineHeight.toDp() }
            state = rememberLazyGridState()
            Box(Modifier.fillMaxWidth().height(600.dp).testTag("scrubber_grid")) {
                GalleryEntriesGrid(
                    entries = all,
                    gridState = state,
                    selectedIds = emptySet(),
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

        val gridBounds = composeRule.onNodeWithTag("scrubber_grid").getUnclippedBoundsInRoot()
        val scrubber = composeRule.onNodeWithTag(GALLERY_SCRUBBER_TAG)
        scrubber.assertIsDisplayed()
        val scrubberBounds = scrubber.getUnclippedBoundsInRoot()
        val scrubberWidth = scrubberBounds.right - scrubberBounds.left
        assertTrue(
            "expected scrubber width >= 48.dp, was $scrubberWidth",
            scrubberWidth >= 48.dp,
        )

        fun assertBubble(label: String, checkCentered: Boolean) {
            composeRule.waitForIdle()
            val shownBubble = allBubbles.firstOrNull {
                composeRule.onAllNodesWithText(it).fetchSemanticsNodes().isNotEmpty()
            }
            assertTrue("expected a seeded month bubble while dragging ($label)", shownBubble != null)
            val bubbleNode = composeRule.onNodeWithText(shownBubble!!)
            bubbleNode.assertIsDisplayed()
            val bubbleBounds = bubbleNode.getUnclippedBoundsInRoot()
            val thumbBounds = composeRule.onNodeWithTag(GALLERY_SCRUBBER_THUMB_TAG).getUnclippedBoundsInRoot()
            val bubbleWidth = bubbleBounds.right - bubbleBounds.left
            val bubbleHeight = bubbleBounds.bottom - bubbleBounds.top
            assertTrue(
                "expected bubble '$shownBubble' ($label) height < 2 * $labelLargeLineHeight, was $bubbleHeight",
                bubbleHeight < labelLargeLineHeight * 2,
            )
            assertTrue(
                "expected bubble '$shownBubble' ($label) width > 36.dp, was $bubbleWidth",
                bubbleWidth > 36.dp,
            )
            assertTrue(
                "expected 8.dp gap left of thumb ($label): bubble.right=${bubbleBounds.right}, thumb.left=${thumbBounds.left}",
                bubbleBounds.right <= thumbBounds.left - 8.dp + 1.dp,
            )
            assertTrue(
                "expected bubble top >= grid top ($label): bubble.top=${bubbleBounds.top}, grid.top=${gridBounds.top}",
                bubbleBounds.top >= gridBounds.top,
            )
            assertTrue(
                "expected bubble bottom <= grid bottom ($label): bubble.bottom=${bubbleBounds.bottom}, grid.bottom=${gridBounds.bottom}",
                bubbleBounds.bottom <= gridBounds.bottom,
            )
            if (checkCentered) {
                val bubbleCenterY = (bubbleBounds.top + bubbleBounds.bottom) / 2f
                val thumbCenterY = (thumbBounds.top + thumbBounds.bottom) / 2f
                assertTrue(
                    "expected bubble centered on thumb ($label): bubbleCenterY=$bubbleCenterY, thumbCenterY=$thumbCenterY",
                    kotlin.math.abs((bubbleCenterY - thumbCenterY).value) <= 2f,
                )
            }
        }

        // Top extreme (exercises top clamp).
        scrubber.performTouchInput {
            down(topCenter)
            moveBy(Offset(0f, 40f))
            moveTo(topCenter)
        }
        assertBubble("top", checkCentered = false)
        scrubber.performTouchInput { up() }

        // Middle (checks vertical centering on the thumb).
        scrubber.performTouchInput {
            down(center)
            moveBy(Offset(0f, 100f))
        }
        assertBubble("middle", checkCentered = true)
        scrubber.performTouchInput { up() }

        // Bottom extreme (exercises bottom clamp).
        scrubber.performTouchInput {
            down(bottomCenter)
            moveBy(Offset(0f, -40f))
            moveTo(bottomCenter)
        }
        assertBubble("bottom", checkCentered = false)
        scrubber.performTouchInput { up() }
    }
}
