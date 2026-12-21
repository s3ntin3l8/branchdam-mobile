package com.branchdam.mobile.ui.gallery

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.wrapContentWidth
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.UnfoldMore
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import com.branchdam.mobile.R
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

const val GALLERY_SCRUBBER_TAG = "gallery_date_scrubber"
internal const val GALLERY_SCRUBBER_THUMB_TAG = "gallery_date_scrubber_thumb"

private const val HIDE_DELAY_MS = 1_500L
private val SCRUBBER_STRIP_WIDTH = 48.dp
private val THUMB_WIDTH = 32.dp
private val THUMB_HEIGHT = 56.dp
private val THUMB_DRAG_SCALE = 1.1f
private val BUBBLE_GAP = 8.dp
private val THUMB_SHAPE = RoundedCornerShape(
    topStart = THUMB_HEIGHT / 2,
    bottomStart = THUMB_HEIGHT / 2,
    topEnd = 0.dp,
    bottomEnd = 0.dp,
)

/**
 * Draggable fast scroller on the right edge of the Gallery grid. Dragging maps
 * the finger position linearly to an entry index, jumps there with
 * [LazyGridState.scrollToItem] (no animation) and shows the current entry's
 * [GalleryGridEntry.bubble]. Visible while the grid scrolls and for 1.5 s
 * afterwards (set [autoHide] to false to keep it up).
 *
 * Only the narrow track listens for vertical drags, so horizontal gestures and
 * pull-to-refresh on the rest of the grid are untouched.
 */
@Composable
fun GalleryDateScrubber(
    gridState: LazyGridState,
    entries: List<GalleryGridEntry>,
    modifier: Modifier = Modifier,
    autoHide: Boolean = true,
) {
    val scope = rememberCoroutineScope()
    val lastIndex = (entries.size - 1).coerceAtLeast(0)
    val currentLastIndex by rememberUpdatedState(lastIndex)
    var dragging by remember { mutableStateOf(false) }
    var dragIndex by remember { mutableStateOf(0) }
    var recentlyScrolled by remember { mutableStateOf(false) }

    val scrolling = gridState.isScrollInProgress
    LaunchedEffect(scrolling, dragging) {
        if (scrolling || dragging) {
            recentlyScrolled = true
        } else {
            delay(HIDE_DELAY_MS)
            recentlyScrolled = false
        }
    }
    val visible = entries.size > 1 && (!autoHide || scrolling || dragging || recentlyScrolled)

    val ticks = remember(entries) { yearTicks(entries) }
    val shownIndex = if (dragging) dragIndex else gridState.firstVisibleItemIndex.coerceIn(0, lastIndex)
    val bubble = entries.getOrNull(shownIndex)?.bubble
    val description = stringResource(R.string.gallery_scrubber_description)

    AnimatedVisibility(
        visible = visible,
        enter = fadeIn(),
        exit = fadeOut(),
        modifier = modifier.fillMaxHeight(),
    ) {
        val density = LocalDensity.current
        var heightPx by remember { mutableStateOf(0) }
        var bubbleHeightPx by remember { mutableStateOf(0) }
        val thumbScale by animateFloatAsState(
            targetValue = if (dragging) THUMB_DRAG_SCALE else 1f,
        )
        Box(
            modifier = Modifier
                .fillMaxHeight()
                .width(SCRUBBER_STRIP_WIDTH)
                .testTag(GALLERY_SCRUBBER_TAG)
                .semantics {
                    contentDescription = description
                    bubble?.let { stateDescription = it }
                }
                .pointerInput(Unit) {
                    try {
                        detectVerticalDragGestures(
                            onDragStart = { offset ->
                                dragging = true
                                dragIndex = indexForY(offset.y, size.height.toFloat(), currentLastIndex)
                                scope.launch { gridState.scrollToItem(dragIndex) }
                            },
                            onDragEnd = { dragging = false },
                            onDragCancel = { dragging = false },
                            onVerticalDrag = { change, _ ->
                                change.consume()
                                val index = indexForY(change.position.y, size.height.toFloat(), currentLastIndex)
                                if (index != dragIndex) {
                                    dragIndex = index
                                    scope.launch { gridState.scrollToItem(index) }
                                }
                            },
                        )
                    } finally {
                        dragging = false
                    }
                }
                .onSizeChanged { heightPx = it.height },
        ) {
            val track = MaterialTheme.colorScheme.outline.copy(alpha = 0.35f)
            Box(
                Modifier
                    .align(Alignment.CenterEnd)
                    .padding(end = THUMB_WIDTH + 4.dp)
                    .width(3.dp)
                    .fillMaxHeight()
                    .background(track, RoundedCornerShape(2.dp)),
            )
            for ((index, _) in ticks) {
                val y = if (lastIndex == 0) 0f else heightPx * index / lastIndex.toFloat()
                Box(
                    Modifier
                        .align(Alignment.TopEnd)
                        .offset { IntOffset(0, y.roundToInt()) }
                        .padding(end = THUMB_WIDTH + 4.dp)
                        .size(width = 9.dp, height = 2.dp)
                        .background(MaterialTheme.colorScheme.onSurfaceVariant),
                )
            }
            val thumbHeightPx = with(density) { THUMB_HEIGHT.toPx() }
            val thumbY = if (lastIndex == 0) {
                0f
            } else {
                (heightPx - thumbHeightPx).coerceAtLeast(0f) * shownIndex / lastIndex.toFloat()
            }
            Box(
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .offset { IntOffset(0, thumbY.roundToInt().coerceAtLeast(0)) }
                    .size(width = THUMB_WIDTH, height = THUMB_HEIGHT)
                    .testTag(GALLERY_SCRUBBER_THUMB_TAG)
                    .graphicsLayer {
                        scaleX = thumbScale
                        scaleY = thumbScale
                        transformOrigin = TransformOrigin(1f, 0.5f)
                    }
                    .background(MaterialTheme.colorScheme.primaryContainer, THUMB_SHAPE),
                contentAlignment = Alignment.Center,
            ) {
                Icon(
                    imageVector = Icons.Default.UnfoldMore,
                    contentDescription = null,
                    tint = MaterialTheme.colorScheme.onPrimaryContainer,
                    modifier = Modifier.size(20.dp),
                )
            }
            if (dragging && bubble != null) {
                Surface(
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .offset {
                            val rightGapPx = with(density) {
                                (THUMB_WIDTH * thumbScale + BUBBLE_GAP).roundToPx()
                            }
                            val bubbleTopPx = (thumbY + thumbHeightPx / 2f - bubbleHeightPx / 2f)
                                .roundToInt()
                                .coerceIn(0, (heightPx - bubbleHeightPx).coerceAtLeast(0))
                            IntOffset(-rightGapPx, bubbleTopPx)
                        }
                        .wrapContentWidth(align = Alignment.End, unbounded = true)
                        .onSizeChanged { bubbleHeightPx = it.height },
                    shape = RoundedCornerShape(16.dp),
                    color = MaterialTheme.colorScheme.inverseSurface,
                    contentColor = MaterialTheme.colorScheme.inverseOnSurface,
                ) {
                    Text(
                        text = bubble,
                        style = MaterialTheme.typography.labelLarge,
                        maxLines = 1,
                        softWrap = false,
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
                    )
                }
            }
        }
    }
}

/** Linear map of a drag position on a track of [heightPx] to an entry index in `0..lastIndex`. */
internal fun indexForY(y: Float, heightPx: Float, lastIndex: Int): Int {
    if (heightPx <= 0f || lastIndex <= 0) return 0
    return (y / heightPx * lastIndex).roundToInt().coerceIn(0, lastIndex)
}
