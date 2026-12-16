package com.branchdam.mobile.ui.servergallery

import android.net.Uri

/**
 * Filter mode for the Server Gallery screen.
 */
enum class ServerGalleryFilter {
    ALL,
    OFFLOADED_ONLY,
    ON_DEVICE_ONLY,
}

/**
 * Display model for a server asset item in the Server Gallery UI.
 */
data class ServerAssetItem(
    val nodeUuid: String,
    val localId: String,
    val blake3Hash: String,
    val filename: String,
    val sizeBytes: Long,
    val capturedAtUnix: Long,
    val isOffloaded: Boolean,
    val hasLocalCopy: Boolean,
    val contentUri: Uri? = null,
)
