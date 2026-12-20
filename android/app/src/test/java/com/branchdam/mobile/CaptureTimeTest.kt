package com.branchdam.mobile

import com.branchdam.mobile.observer.CaptureTime
import com.branchdam.mobile.observer.MediaItem
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test
import java.time.LocalDateTime
import java.time.ZoneId

class CaptureTimeTest {
    private val zone = ZoneId.of("Europe/Berlin")

    private fun at(y: Int, mo: Int, d: Int, h: Int = 12, mi: Int = 0, s: Int = 0): Long =
        LocalDateTime.of(y, mo, d, h, mi, s).atZone(zone).toEpochSecond()

    // The filename grammar itself is tested in Go (core/capturetime); the JVM
    // has no native library, so these tests stand in a fake parser.
    private val original = CaptureTime.filenameParser

    @Before
    fun stubParser() {
        CaptureTime.filenameParser = CaptureTime.FilenameParser { name, tz ->
            // MediaItem resolves in the system zone, so honour whatever zone is passed.
            if (name == "IMG-20260817-WA0002.jpg") {
                LocalDateTime.of(2026, 8, 17, 12, 0, 0).atZone(ZoneId.of(tz)).toEpochSecond()
            } else 0L
        }
    }

    @After
    fun restoreParser() {
        CaptureTime.filenameParser = original
    }

    @Test
    fun fromFilenamePassesTheZoneAndMapsZeroToNull() {
        assertEquals(at(2026, 8, 17), CaptureTime.fromFilename("IMG-20260817-WA0002.jpg", zone))
        assertNull(CaptureTime.fromFilename("photo.jpg", zone))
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
