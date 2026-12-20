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
    /** MediaStore `DURATION` in ms for videos; 0 when unknown or not projected. */
    val durationMillis: Long = 0L,
) {
    /**
     * Capture time in unix seconds: DATE_TAKEN, else a date in the filename,
     * else DATE_ADDED, else DATE_MODIFIED (see [CaptureTime]). The upload sends
     * this, so the Gallery and the server date the item alike.
     */
    val captureUnix: Long
        get() = CaptureTime.resolveUnix(dateTakenMillis, displayName, dateAddedUnix, dateModifiedUnix)

    /** Gallery sort date in ms; DATE_TAKEN (with its milliseconds) when present, else [captureUnix]. */
    val sortDateMillis: Long
        get() = if (dateTakenMillis > 0L) dateTakenMillis else captureUnix * 1000L

    /** True when the item has no DATE_TAKEN, so [sortDateMillis] is the fallback [captureUnix] (filename date, else added/modified date). */
    val isUndated: Boolean
        get() = dateTakenMillis <= 0L

    val isVideo: Boolean
        get() = mimeType.startsWith("video/")

    val isDng: Boolean
        get() = displayName.endsWith(".dng", ignoreCase = true) || mimeType == "image/x-adobe-dng"
}
