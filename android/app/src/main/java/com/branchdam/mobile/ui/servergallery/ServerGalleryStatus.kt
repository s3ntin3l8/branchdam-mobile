package com.branchdam.mobile.ui.servergallery

import androidx.annotation.StringRes
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Cloud
import androidx.compose.material.icons.filled.CloudDone
import androidx.compose.material.icons.filled.CloudQueue
import androidx.compose.material.icons.outlined.CloudQueue as OutlinedCloudQueue
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import com.branchdam.mobile.R

/** Storage status of a server asset, shared by the grid badge and the detail screen. */
internal enum class StorageStatus(@StringRes val labelRes: Int, val icon: ImageVector) {
    SERVER_ONLY(R.string.server_gallery_status_server_only, Icons.Outlined.OutlinedCloudQueue),
    CLOUD_ONLY(R.string.server_gallery_status_cloud, Icons.Default.Cloud),
    ON_DEVICE(R.string.server_gallery_status_local, Icons.Default.CloudDone),
    BACKED_UP(R.string.server_gallery_status_backed_up, Icons.Default.CloudQueue),
}

/**
 * No local copy found does not mean offloaded: an upload-queue row is keyed by a file path,
 * so whether the original is still on the device is unknown.
 */
internal fun storageStatus(item: ServerAssetItem): StorageStatus = when {
    item.serverOnly -> StorageStatus.SERVER_ONLY
    item.isOffloaded -> StorageStatus.CLOUD_ONLY
    item.hasLocalCopy -> StorageStatus.ON_DEVICE
    else -> StorageStatus.BACKED_UP
}

@Composable
internal fun StorageStatus.tint(): Color = when (this) {
    StorageStatus.SERVER_ONLY -> MaterialTheme.colorScheme.secondary
    StorageStatus.CLOUD_ONLY -> MaterialTheme.colorScheme.primary
    StorageStatus.ON_DEVICE -> MaterialTheme.colorScheme.tertiary
    StorageStatus.BACKED_UP -> MaterialTheme.colorScheme.onSurfaceVariant
}
