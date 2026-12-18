package com.branchdam.mobile.ui

import android.app.Application
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.onNodeWithTag
import androidx.test.core.app.ApplicationProvider
import coil.decode.VideoFrameDecoder
import com.branchdam.mobile.ui.components.VIDEO_PLAY_AFFORDANCE_TAG
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AuditVideoPreviewTest {
    @get:Rule
    val composeRule = createComposeRule()

    private val context: Application = ApplicationProvider.getApplicationContext()

    @Test
    fun videoMimeAddsVideoFrameDecoder() {
        val request = buildAuditImageRequest(context, "content://media/1", "clip.mp4", "video/mp4")
        assertTrue(request.decoderFactory is VideoFrameDecoder.Factory)
    }

    @Test
    fun videoMimeWithOpaqueFilenameAddsVideoFrameDecoder() {
        val request = buildAuditImageRequest(context, "content://media/1", "1234", "video/quicktime", fullSize = true)
        assertTrue(request.decoderFactory is VideoFrameDecoder.Factory)
    }

    @Test
    fun jpegDoesNotAddVideoFrameDecoder() {
        val request = buildAuditImageRequest(context, "content://media/2", "photo.jpg", "image/jpeg")
        assertNull(request.decoderFactory)
    }

    @Test
    fun isVideoSideRecognisesMimeAndBadge() {
        assertTrue(isVideoSide("a.bin", "video/mp4"))
        assertTrue(isVideoSide("a.mov", null))
        assertFalse(isVideoSide("a.jpg", "image/jpeg"))
    }

    @Test
    fun videoCandidateShowsPlayAffordance() {
        composeRule.setContent {
            AuditCard(
                candidate = AuditCandidate(
                    edgeId = "content://media/1|content://media/2",
                    masterFilename = "clip.mp4",
                    childFilename = "clip-edited.mp4",
                    confidence = 0.95,
                    resolver = "in_phone_edit",
                    masterMimeType = "video/mp4",
                    childMimeType = "video/mp4",
                ),
                onConfirm = {},
                onReject = {},
            )
        }
        // The clickable card merges its descendants, so look in the unmerged tree.
        composeRule.onAllNodesWithTag(VIDEO_PLAY_AFFORDANCE_TAG, useUnmergedTree = true).onFirst().assertExists()
    }

    @Test
    fun dialogRendersErrorSlotWhenLoadFails() {
        composeRule.setContent {
            AuditComparisonMedia(
                uri = "file:///nonexistent/missing.jpg",
                filename = "missing.jpg",
                mimeType = "image/jpeg",
            )
        }
        composeRule.waitUntil(5_000) {
            composeRule.onAllNodesWithTag(AUDIT_PREVIEW_ERROR_TAG).fetchSemanticsNodes().isNotEmpty()
        }
        composeRule.onNodeWithTag(AUDIT_PREVIEW_ERROR_TAG).assertIsDisplayed()
    }
}
