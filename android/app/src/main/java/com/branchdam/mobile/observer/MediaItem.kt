package com.branchdam.mobile.observer

import androidx.compose.runtime.Immutable

@Immutable
data class MediaItem(
    val id: Long,
    val contentUri: String,
    val filePath: String,
    val displayName: String,
    val mimeType: String,
    val sizeBytes: Long,
    val dateTakenUnix: Long,
    val isRaw: Boolean,
    val burstId: String? = null,
    val folderName: String = "Camera",
    val orientationDegrees: Int = 0,
    val dateTakenMillis: Long = dateTakenUnix * 1000L,
    val dateAddedUnix: Long = 0L,
    /** MediaStore `IS_FAVORITE`; always false below API 30 or when not projected. */
    val isFavorite: Boolean = false,
    /** MediaStore `DATE_MODIFIED` (seconds); 0 when not projected. Part of the motion-photo index key. */
    val dateModifiedUnix: Long = 0L,
) {
    /** Capture time in ms, or DATE_ADDED in ms when the item has no capture time. */
    val sortDateMillis: Long
        get() = if (dateTakenMillis > 0L) dateTakenMillis else dateAddedUnix * 1000L

    /** True when the item has no capture time, so [sortDateMillis] is its added date. */
    val isUndated: Boolean
        get() = dateTakenMillis <= 0L

    val isVideo: Boolean
        get() = mimeType.startsWith("video/")

    val isDng: Boolean
        get() = displayName.endsWith(".dng", ignoreCase = true) || mimeType == "image/x-adobe-dng"
}
