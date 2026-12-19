package com.branchdam.mobile.observer

import java.time.DateTimeException
import java.time.LocalDate
import java.time.LocalDateTime
import java.time.ZoneId

/**
 * Fallback capture time for media whose MediaStore `DATE_TAKEN` is 0 (WhatsApp
 * images, screenshots, anything without EXIF). Pure, so the Gallery and the
 * upload agree on one date.
 */
object CaptureTime {
    // IMG-20260817-WA0002.jpg, VID-20260817-WA0001.mp4 (date only -> 12:00 local).
    private val WHATSAPP = Regex("""^(?:IMG|VID)-(\d{4})(\d{2})(\d{2})-WA\d+(?:\.[A-Za-z0-9]+)?$""")

    // Screenshot_20260817-153045.png, Screenshot_20260817-153045_Chrome.png
    private val SCREENSHOT_COMPACT =
        Regex("""^Screenshot_(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})(?:[_.].*)?$""")

    // Screenshot_2026-08-17-15-30-45.png, Screenshot_2026-08-17-15-30-45-123_com.app.png
    private val SCREENSHOT_DASHED =
        Regex("""^Screenshot_(\d{4})-(\d{2})-(\d{2})-(\d{2})-(\d{2})-(\d{2})(?:-\d+)?(?:[_.].*)?$""")

    /** Unix seconds parsed from [displayName] in [zone], or null if the name carries no date. */
    fun fromFilename(displayName: String, zone: ZoneId = ZoneId.systemDefault()): Long? {
        WHATSAPP.matchEntire(displayName)?.let { m ->
            val (y, mo, d) = m.destructured
            return toUnix(zone, y, mo, d, "12", "00", "00")
        }
        val m = SCREENSHOT_COMPACT.matchEntire(displayName) ?: SCREENSHOT_DASHED.matchEntire(displayName)
            ?: return null
        val (y, mo, d, h, mi, s) = m.destructured
        return toUnix(zone, y, mo, d, h, mi, s)
    }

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

    private fun toUnix(zone: ZoneId, y: String, mo: String, d: String, h: String, mi: String, s: String): Long? =
        try {
            // LocalDate.of validates the day against the month; LocalDateTime validates the time.
            val date = LocalDate.of(y.toInt(), mo.toInt(), d.toInt())
            LocalDateTime.of(date, java.time.LocalTime.of(h.toInt(), mi.toInt(), s.toInt()))
                .atZone(zone).toEpochSecond()
        } catch (_: DateTimeException) {
            null
        }
}
