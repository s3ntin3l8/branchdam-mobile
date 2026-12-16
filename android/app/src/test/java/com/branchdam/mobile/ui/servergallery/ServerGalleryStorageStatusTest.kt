package com.branchdam.mobile.ui.servergallery

import com.branchdam.mobile.R
import org.junit.Assert.assertEquals
import org.junit.Test

class ServerGalleryStorageStatusTest {

    private fun item(isOffloaded: Boolean, hasLocalCopy: Boolean) = ServerAssetItem(
        nodeUuid = "node",
        localId = "/staged/photo.jpg",
        blake3Hash = "",
        filename = "photo.jpg",
        sizeBytes = 1L,
        capturedAtUnix = 0L,
        isOffloaded = isOffloaded,
        hasLocalCopy = hasLocalCopy,
        contentUri = null,
    )

    @Test
    fun testStorageStatusNeverClaimsOnDeviceWithoutALocalCopy() {
        assertEquals(R.string.server_gallery_status_cloud, storageStatusRes(item(isOffloaded = true, hasLocalCopy = false)))
        assertEquals(R.string.server_gallery_status_local, storageStatusRes(item(isOffloaded = false, hasLocalCopy = true)))
        assertEquals(R.string.server_gallery_status_backed_up, storageStatusRes(item(isOffloaded = false, hasLocalCopy = false)))
    }
}
