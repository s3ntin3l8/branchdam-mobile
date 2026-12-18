package com.branchdam.mobile.ui.servergallery

import org.junit.Assert.assertEquals
import org.junit.Test

class ServerGalleryStorageStatusTest {

    private fun item(isOffloaded: Boolean, hasLocalCopy: Boolean, serverOnly: Boolean = false) = ServerAssetItem(
        nodeUuid = "node",
        localId = "/staged/photo.jpg",
        blake3Hash = "",
        filename = "photo.jpg",
        sizeBytes = 1L,
        capturedAtUnix = 0L,
        isOffloaded = isOffloaded,
        hasLocalCopy = hasLocalCopy,
        contentUri = null,
        serverOnly = serverOnly,
    )

    @Test
    fun testStorageStatusNeverClaimsOnDeviceWithoutALocalCopy() {
        assertEquals(StorageStatus.CLOUD_ONLY, storageStatus(item(isOffloaded = true, hasLocalCopy = false)))
        assertEquals(StorageStatus.CLOUD_ONLY, storageStatus(item(isOffloaded = true, hasLocalCopy = true)))
        assertEquals(StorageStatus.ON_DEVICE, storageStatus(item(isOffloaded = false, hasLocalCopy = true)))
        assertEquals(StorageStatus.BACKED_UP, storageStatus(item(isOffloaded = false, hasLocalCopy = false)))
    }

    @Test
    fun testServerOnlyIsSeparateFromCloudOnly() {
        assertEquals(StorageStatus.SERVER_ONLY, storageStatus(item(isOffloaded = true, hasLocalCopy = false, serverOnly = true)))
        assertEquals(StorageStatus.CLOUD_ONLY, storageStatus(item(isOffloaded = true, hasLocalCopy = false, serverOnly = false)))
    }
}
