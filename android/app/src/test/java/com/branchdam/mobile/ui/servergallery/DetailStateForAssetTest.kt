package com.branchdam.mobile.ui.servergallery

import com.branchdam.mobile.servergallery.ServerAssetDetail
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class DetailStateForAssetTest {
    private val a = "11111111-1111-1111-1111-111111111111"
    private val b = "22222222-2222-2222-2222-222222222222"

    @Test
    fun `matching uuid passes every state through`() {
        val loading = ServerAssetDetailState.Loading(a)
        val loaded = ServerAssetDetailState.Loaded(a, ServerAssetDetail(nodeUuid = a))
        val failed = ServerAssetDetailState.Failed(a, "note")
        assertEquals(loading, detailStateForAsset(loading, a))
        assertEquals(loaded, detailStateForAsset(loaded, a))
        assertEquals(failed, detailStateForAsset(failed, a))
    }

    @Test
    fun `another asset's state is hidden`() {
        assertNull(detailStateForAsset(ServerAssetDetailState.Loaded(a, ServerAssetDetail(nodeUuid = a)), b))
        assertNull(detailStateForAsset(ServerAssetDetailState.Loading(a), b))
        assertNull(detailStateForAsset(ServerAssetDetailState.Failed(a, "note"), b))
    }

    @Test
    fun `no uuid or idle renders nothing`() {
        assertNull(detailStateForAsset(ServerAssetDetailState.Loading(a), null))
        assertNull(detailStateForAsset(ServerAssetDetailState.Idle, a))
        assertNull(detailStateForAsset(ServerAssetDetailState.Idle, null))
    }
}
