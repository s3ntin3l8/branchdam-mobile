package com.branchdam.mobile

import com.branchdam.mobile.observer.CaptureTime
import com.branchdam.mobile.observer.MediaItem
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.time.LocalDateTime
import java.time.ZoneId

class CaptureTimeTest {
    private val zone = ZoneId.of("Europe/Berlin")

    private fun at(y: Int, mo: Int, d: Int, h: Int = 12, mi: Int = 0, s: Int = 0): Long =
        LocalDateTime.of(y, mo, d, h, mi, s).atZone(zone).toEpochSecond()

    @Test
    fun parsesDatesFromKnownFilenames() {
        val cases = mapOf(
            "IMG-20260817-WA0002.jpg" to at(2026, 8, 17),
            "VID-20260817-WA0001.mp4" to at(2026, 8, 17),
            "IMG-20260817-WA0002" to at(2026, 8, 17),
            "Screenshot_20260817-153045.png" to at(2026, 8, 17, 15, 30, 45),
            "Screenshot_20260817-153045_Chrome.png" to at(2026, 8, 17, 15, 30, 45),
            "Screenshot_2026-08-17-15-30-45.png" to at(2026, 8, 17, 15, 30, 45),
            "Screenshot_2026-08-17-15-30-45-123_com.android.chrome.jpg" to at(2026, 8, 17, 15, 30, 45),
        )
        for ((name, expected) in cases) assertEquals(name, expected, CaptureTime.fromFilename(name, zone))
    }

    @Test
    fun rejectsNamesThatCarryNoUsableDate() {
        val names = listOf(
            "",
            "IMG_20260817_153045.jpg", // camera-style: not one of the supported shapes
            "PXL_20260817_153045123.jpg",
            "IMG-20260817.jpg", // no WA suffix
            "IMG-20260817-WA.jpg", // no sequence number
            "IMG-20261317-WA0002.jpg", // month 13
            "IMG-20260230-WA0002.jpg", // Feb 30
            "VID-00000000-WA0001.mp4",
            "Screenshot_20260817-256099.png", // time out of range
            "Screenshot_2026-08-17.png",
            "xIMG-20260817-WA0002.jpg",
            "IMG-20260817-WA0002.jpg.bak.zip/evil",
            "photo.jpg",
        )
        for (name in names) assertNull(name, CaptureTime.fromFilename(name, zone))
    }

    @Test
    fun resolvesInOrderTakenFilenameAddedModified() {
        val wa = "IMG-20260817-WA0002.jpg"
        // Real DATE_TAKEN wins, even over a filename date.
        assertEquals(1_700_000_000L, CaptureTime.resolveUnix(1_700_000_000_999L, wa, 5L, 6L, zone))
        // Filename beats DATE_ADDED / DATE_MODIFIED.
        assertEquals(at(2026, 8, 17), CaptureTime.resolveUnix(0L, wa, 1_797_000_000L, 6L, zone))
        // No filename date: DATE_ADDED, then DATE_MODIFIED, then 0.
        assertEquals(5L, CaptureTime.resolveUnix(0L, "photo.jpg", 5L, 6L, zone))
        assertEquals(6L, CaptureTime.resolveUnix(0L, "photo.jpg", 0L, 6L, zone))
        assertEquals(0L, CaptureTime.resolveUnix(0L, "photo.jpg", 0L, 0L, zone))
    }

    @Test
    fun mediaItemUsesTheSameChainForTheGalleryAndTheUpload() {
        fun item(taken: Long, name: String, added: Long, modified: Long) = MediaItem(
            id = 1L, contentUri = "content://x/1", filePath = "", displayName = name,
            mimeType = "image/jpeg", sizeBytes = 1L, dateTakenUnix = taken, isRaw = false,
            dateAddedUnix = added, dateModifiedUnix = modified,
        )
        val real = item(1_700_000_000L, "IMG-20260817-WA0002.jpg", 5L, 6L)
        assertEquals(1_700_000_000L, real.captureUnix)
        assertEquals(1_700_000_000_000L, real.sortDateMillis)

        val noExif = item(0L, "photo.jpg", 0L, 6L)
        assertEquals(6L, noExif.captureUnix)
        assertEquals(6_000L, noExif.sortDateMillis)
    }
}
