package com.branchdam.mobile.observer

import io.branchdam.core.branchdam.Branchdam
import androidx.annotation.VisibleForTesting
import java.time.ZoneId

/**
 * Fallback capture time for media whose MediaStore `DATE_TAKEN` is 0 (WhatsApp
 * images, screenshots, anything without EXIF). Pure, so the Gallery and the
 * upload agree on one date.
 */
object CaptureTime {
    /** Unix seconds for a filename in an IANA zone id, or 0 when it carries no date. */
    fun interface FilenameParser {
        fun parse(displayName: String, tzId: String): Long
    }

    /**
     * The shared Go parser (`core/capturetime`, via the gomobile binding), so
     * Android and iOS agree. JVM unit tests have no native library; there the
     * call degrades to "no filename date" and tests can set their own parser.
     */
    @Volatile
    @VisibleForTesting
    internal var filenameParser: FilenameParser = FilenameParser { name, tz ->
        try {
            Branchdam.bindingCaptureTimeFromFilename(name, tz)
        } catch (_: LinkageError) {
            0L
        }
    }

    /** Unix seconds parsed from [displayName] in [zone], or null if the name carries no date. */
    fun fromFilename(displayName: String, zone: ZoneId = ZoneId.systemDefault()): Long? =
        filenameParser.parse(displayName, zone.id).takeIf { it != 0L }

    /**
     * Capture time in unix seconds: `DATE_TAKEN`, else the filename date, else
     * `DATE_ADDED`, else `DATE_MODIFIED`; 0 only when all are unknown.
     */
    fun resolveUnix(
        dateTakenMillis: Long,
        displayName: String,
        dateAddedUnix: Long,
        dateModifiedUnix: Long,
        zone: ZoneId = ZoneId.systemDefault(),
    ): Long {
        if (dateTakenMillis > 0L) return dateTakenMillis / 1000L
        fromFilename(displayName, zone)?.let { return it }
        if (dateAddedUnix > 0L) return dateAddedUnix
        if (dateModifiedUnix > 0L) return dateModifiedUnix
        return 0L
    }
}
