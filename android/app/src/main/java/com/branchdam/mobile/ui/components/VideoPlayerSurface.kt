package com.branchdam.mobile.ui.components

import android.net.Uri
import androidx.annotation.OptIn
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.media3.common.MediaItem as Media3Item
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.ui.PlayerView
import coil.compose.SubcomposeAsyncImage
import coil.decode.VideoFrameDecoder
import coil.request.ImageRequest
import com.branchdam.mobile.R

/** Test tag for the play affordance drawn over a video poster frame. */
const val VIDEO_PLAY_AFFORDANCE_TAG = "video_play_affordance"

/**
 * A video's poster frame with a play button; tapping it swaps in an
 * ExoPlayer [PlayerView]. The player is released when this leaves the
 * composition (e.g. the dialog hosting it closes) and paused on ON_PAUSE.
 */
@OptIn(UnstableApi::class)
@Composable
fun VideoPlayerSurface(
    contentUri: String,
    contentDescription: String,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    var isPlaying by remember(contentUri) { mutableStateOf(false) }

    if (isPlaying) {
        val exoPlayer = remember(context, contentUri) {
            ExoPlayer.Builder(context).build().apply {
                setMediaItem(Media3Item.fromUri(Uri.parse(contentUri)))
                prepare()
                playWhenReady = true
            }
        }
        val lifecycleOwner = LocalLifecycleOwner.current
        DisposableEffect(exoPlayer, lifecycleOwner) {
            val observer = LifecycleEventObserver { _, event ->
                if (event == Lifecycle.Event.ON_PAUSE) {
                    exoPlayer.playWhenReady = false
                }
            }
            lifecycleOwner.lifecycle.addObserver(observer)
            onDispose {
                lifecycleOwner.lifecycle.removeObserver(observer)
                exoPlayer.playWhenReady = false
                exoPlayer.release()
            }
        }
        AndroidView(
            factory = { ctx ->
                PlayerView(ctx).apply {
                    player = exoPlayer
                    useController = true
                    setShowNextButton(false)
                    setShowPreviousButton(false)
                    setShowFastForwardButton(false)
                    setShowRewindButton(false)
                }
            },
            modifier = modifier.fillMaxSize()
        )
    } else {
        val posterRequest = remember(contentUri) {
            ImageRequest.Builder(context)
                .data(Uri.parse(contentUri))
                .decoderFactory(VideoFrameDecoder.Factory())
                .crossfade(true)
                .build()
        }
        Box(
            modifier = modifier
                .fillMaxSize()
                .clickable { isPlaying = true },
            contentAlignment = Alignment.Center
        ) {
            SubcomposeAsyncImage(
                model = posterRequest,
                contentDescription = contentDescription,
                contentScale = ContentScale.Fit,
                modifier = Modifier.fillMaxSize(),
                loading = {
                    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(32.dp),
                            strokeWidth = 3.dp
                        )
                    }
                },
                error = {
                    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        Text(
                            text = stringResource(R.string.audit_no_preview, contentDescription),
                            color = Color.White,
                            textAlign = TextAlign.Center,
                            modifier = Modifier.padding(16.dp)
                        )
                    }
                }
            )
            PlayAffordance(Modifier.size(64.dp))
        }
    }
}

/** The round play badge drawn over a video poster. */
@Composable
fun PlayAffordance(modifier: Modifier = Modifier, iconSize: Dp = 40.dp) {
    Surface(
        shape = CircleShape,
        color = Color.Black.copy(alpha = 0.6f),
        modifier = modifier.testTag(VIDEO_PLAY_AFFORDANCE_TAG)
    ) {
        Box(contentAlignment = Alignment.Center) {
            Icon(
                imageVector = Icons.Default.PlayArrow,
                contentDescription = stringResource(R.string.gallery_detail_play_video),
                tint = Color.White,
                modifier = Modifier.size(iconSize)
            )
        }
    }
}
