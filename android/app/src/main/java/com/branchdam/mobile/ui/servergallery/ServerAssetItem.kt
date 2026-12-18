package com.branchdam.mobile.ui.servergallery

import android.net.Uri
import com.branchdam.mobile.ui.components.ServerThumbnail

/**
 * Filter mode for the Server Gallery screen.
 */
enum class ServerGalleryFilter {
    ALL,
    OFFLOADED_ONLY,
    ON_DEVICE_ONLY,
    SERVER_ONLY,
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
    val mimeType: String = "",
    val verified: Boolean = false,
    val tier: String = "",
    val lifecycleState: String = "",
    val serverOnly: Boolean = false,
)

/**
 * What the Gallery loads for [item]'s picture: the local MediaStore URI when
 * this phone has the file, else the server's thumbnail, else null (the cloud
 * icon alone).
 */
fun thumbnailModel(item: ServerAssetItem): Any? =
    item.contentUri ?: item.nodeUuid.takeIf { it.isNotBlank() }?.let { ServerThumbnail(it) }
