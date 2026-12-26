package com.branchdam.mobile.ui.gallery

import com.branchdam.mobile.observer.MediaItem

/** The local ID a motion photo's video is uploaded under. */
internal fun microVideoLocalId(item: MediaItem): String = "${item.contentUri}/microvideo"

/**
 * One file's status including its motion photo video, if one was recorded.
 * With no entry for the video the photo's status stands: whether there is a
 * video is only known after the background motion scan.
 */
internal fun backupStatusWithVideo(statuses: Map<String, String>, item: MediaItem): String {
    val photo = statuses[item.contentUri] ?: statuses[item.filePath] ?: "NOT_ENQUEUED"
    val video = statuses[microVideoLocalId(item)] ?: return photo
    // The video is inside the photo's file, so it left the phone with it.
    if (photo == "OFFLOADED" && video == "COMPLETED") return photo
    return combinedBackupStatus(photo, video)
}

/**
 * One status for two uploads shown as a single card (a RAW+JPEG pair, or a
 * photo and its motion video): done only when both are, cloud-only only when
 * both are, otherwise the worse state. Mirrors iOS
 * `GalleryViewModel.combinedBackupStatus`.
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
