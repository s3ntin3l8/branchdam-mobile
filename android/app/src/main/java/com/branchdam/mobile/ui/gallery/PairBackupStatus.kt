package com.branchdam.mobile.ui.gallery

/**
 * One status for two files shown as a single card (a RAW+JPEG pair): done
 * only when both are, cloud-only only when both are, otherwise the worse
 * state. Mirrors iOS `GalleryViewModel.combinedBackupStatus`.
 */
internal fun combinedBackupStatus(primary: String, alternate: String): String {
    fun isDone(status: String) = status == "COMPLETED" || status == "OFFLOADED"
    return when {
        primary == "OFFLOADED" && alternate == "OFFLOADED" -> "OFFLOADED"
        isDone(primary) && isDone(alternate) -> "COMPLETED"
        primary == "FAILED" || alternate == "FAILED" -> "FAILED"
        primary == "IN_PROGRESS" || alternate == "IN_PROGRESS" -> "IN_PROGRESS"
        primary == "PENDING" || alternate == "PENDING" -> "PENDING"
        else -> "NOT_ENQUEUED"
    }
}
