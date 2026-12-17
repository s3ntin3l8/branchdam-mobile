package com.branchdam.mobile.ui.navigation

import android.net.Uri

sealed class Screen(val route: String) {
    data object Lineage : Screen("lineage")
    data object Gallery : Screen("gallery")
    data object GalleryDetail : Screen("gallery_detail/{mediaId}") {
        fun createRoute(mediaId: Long): String = "gallery_detail/$mediaId"
    }
    data object ServerGallery : Screen("server_gallery")
    data object ServerGalleryDetail : Screen("server_gallery_detail/{nodeUuid}") {
        fun createRoute(nodeUuid: String): String = "server_gallery_detail/${Uri.encode(nodeUuid)}"
    }
    data object Sync : Screen("sync")
    data object Settings : Screen("settings")
    data object SafeSpace : Screen("safespace")
    data object QrScan : Screen("qrcode")
    data object Connection : Screen("connection")
    data object Onboarding : Screen("onboarding")
}
