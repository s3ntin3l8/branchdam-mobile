package com.branchdam.mobile

import com.branchdam.mobile.observer.MediaItem
import com.branchdam.mobile.triage.FreeUpKind
import com.branchdam.mobile.triage.FreeUpMode
import com.branchdam.mobile.triage.FreeUpTarget
import com.branchdam.mobile.triage.ReclaimCandidate
import com.branchdam.mobile.triage.ReclaimGateResult
import com.branchdam.mobile.triage.SafeSpaceManager
import com.branchdam.mobile.triage.buildFreeUpMode
import com.branchdam.mobile.triage.formatDuration
import com.branchdam.mobile.triage.groupSafeSpaceByMonth
import com.branchdam.mobile.triage.pairInputs
import com.branchdam.mobile.triage.resolveFreeUp
import com.branchdam.mobile.triage.selectForMode
import java.time.ZoneId
import java.time.ZonedDateTime
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class FreeUpSelectionTest {
    private val utc = ZoneId.of("UTC")
    private val gb = 1024L * 1024L * 1024L
    private val now = ZonedDateTime.of(2026, 6, 15, 12, 0, 0, 0, utc).toInstant().toEpochMilli()

    private fun item(
        id: Long,
        size: Long,
        year: Int,
        month: Int,
        video: Boolean = false,
        name: String = "f$id.${if (video) "mp4" else "jpg"}",
        path: String = "/DCIM/Camera/$name",
    ) = MediaItem(
        id = id,
        contentUri = "content://media/external/images/media/$id",
        filePath = path,
        displayName = name,
        mimeType = if (video) "video/mp4" else "image/jpeg",
        sizeBytes = size,
        dateTakenUnix = ZonedDateTime.of(year, month, 15, 12, 0, 0, 0, utc).toEpochSecond(),
        isRaw = false,
    )

    private val library = listOf(
        item(1, gb, 2022, 1),
        item(2, gb, 2023, 1),
        item(3, 2 * gb, 2024, 1, video = true),
        item(4, 3 * gb, 2025, 1, video = true),
        item(5, gb, 2026, 5),
        item(6, gb / 2, 2026, 6, video = true),
    )

    @Test
    fun oldestFirstStopsOnceTheTargetIsReached() {
        val picked = selectForMode(FreeUpMode.OldestByBytes(2 * gb), library, nowMillis = now, zone = utc)
        assertEquals(listOf(1L, 2L), picked.map { it.id })
        // The item that crosses the target is included, the next one is not.
        val over = selectForMode(FreeUpMode.OldestByBytes(gb + 1), library, nowMillis = now, zone = utc)
        assertEquals(listOf(1L, 2L), over.map { it.id })
        assertTrue(selectForMode(FreeUpMode.OldestByBytes(0), library, nowMillis = now).isEmpty())
    }

    @Test
    fun olderThanMonthsKeepsRecentItems() {
        val picked = selectForMode(FreeUpMode.OlderThanMonths(12), library, nowMillis = now, zone = utc)
        // cutoff 2025-06-15: 2022, 2023, 2024, 2025-01
        assertEquals(listOf(1L, 2L, 3L, 4L), picked.map { it.id })
        assertTrue(selectForMode(FreeUpMode.OlderThanMonths(0), library, nowMillis = now).isEmpty())
    }

    @Test
    fun largestVideosPicksOnlyVideosBiggestFirstAndStops() {
        val bytes = selectForMode(FreeUpMode.LargestVideosByBytes(3 * gb), library)
        assertEquals(listOf(4L), bytes.map { it.id })
        val more = selectForMode(FreeUpMode.LargestVideosByBytes(4 * gb), library)
        assertEquals(listOf(4L, 3L), more.map { it.id })
        val top = selectForMode(FreeUpMode.LargestVideosByCount(2), library)
        assertEquals(listOf(4L, 3L), top.map { it.id })
        assertTrue(top.all { it.isVideo })
    }

    @Test
    fun rawModePicksOnlyRawsWithAJpegInTheirFolder() {
        val pairedRaw = item(10, 20, 2024, 1, name = "IMG_1.dng")
        val unpairedRaw = item(11, 20, 2024, 1, name = "IMG_2.dng")
        val verified = listOf(pairedRaw, unpairedRaw, item(12, 10, 2024, 1, name = "IMG_1.jpg"))
        val picked = selectForMode(FreeUpMode.RawOfPairs, verified, rawIdsWithJpeg = setOf(pairedRaw.contentUri))
        assertEquals(listOf(10L), picked.map { it.id })
        assertTrue(selectForMode(FreeUpMode.RawOfPairs, verified, rawIdsWithJpeg = emptySet()).isEmpty())
    }

    @Test
    fun pairInputsUseTheFileFolderAndSkipVideos() {
        val inputs = pairInputs(
            listOf(
                item(1, 1, 2024, 1, name = "A.dng", path = "/storage/DCIM/Camera/A.dng"),
                item(2, 1, 2024, 1, video = true),
            ),
        )
        assertEquals(1, inputs.size)
        assertEquals("/storage/DCIM/Camera", inputs[0].folder)
        assertEquals("A.dng", inputs[0].name)
    }

    @Test
    fun amountsBuildModesAndRejectNonsense() {
        assertEquals(
            FreeUpMode.OldestByBytes(gb / 2),
            buildFreeUpMode(FreeUpKind.OLDEST, FreeUpTarget.GIGABYTES, "0,5"),
        )
        assertEquals(FreeUpMode.OlderThanMonths(6), buildFreeUpMode(FreeUpKind.OLDEST, FreeUpTarget.MONTHS, "6"))
        assertEquals(FreeUpMode.LargestVideosByCount(3), buildFreeUpMode(FreeUpKind.LARGEST_VIDEOS, FreeUpTarget.COUNT, "3"))
        assertNull(buildFreeUpMode(FreeUpKind.OLDEST, FreeUpTarget.GIGABYTES, ""))
        assertNull(buildFreeUpMode(FreeUpKind.OLDEST, FreeUpTarget.GIGABYTES, "-1"))
        assertNull(buildFreeUpMode(FreeUpKind.OLDEST, FreeUpTarget.MONTHS, "0.4"))
    }

    @Test
    fun previewCountAndSizeEqualWhatIsSentForDeletion() {
        val groups = groupSafeSpaceByMonth(library, utc)
        val mode = FreeUpMode.LargestVideosByCount(2)
        val preview = resolveFreeUp(mode, groups, groups.map { it.key }.toSet(), emptySet(), now, utc)
        val plan = SafeSpaceManager.planReclaim(
            preview.items.map { ReclaimCandidate(it.contentUri, it.sizeBytes) },
        ) { ReclaimGateResult(approved = true) }
        val sent = plan.approved
        assertEquals(preview.count, sent.size)
        assertEquals(preview.bytes, sent.sumOf { it.sizeBytes })
        assertEquals(5 * gb, preview.bytes)
    }

    @Test
    fun anItemThatFailsTheDeleteTimeCheckIsSkippedInEveryMode() {
        val groups = groupSafeSpaceByMonth(library + item(20, 5, 2024, 2, name = "R.dng"), utc)
        val keys = groups.map { it.key }.toSet()
        val raw = groups.flatMap { it.items }.first { it.displayName == "R.dng" }
        val modes = listOf(
            FreeUpMode.Everything,
            FreeUpMode.OldestByBytes(100 * gb),
            FreeUpMode.OlderThanMonths(1),
            FreeUpMode.LargestVideosByBytes(100 * gb),
            FreeUpMode.LargestVideosByCount(10),
            FreeUpMode.RawOfPairs,
        )
        for (mode in modes) {
            val preview = resolveFreeUp(mode, groups, keys, setOf(raw.contentUri), now, utc)
            assertTrue("$mode picks something", preview.count > 0)
            val refused = preview.items.first().contentUri
            val plan = SafeSpaceManager.planReclaim(
                preview.items.map { ReclaimCandidate(it.contentUri, it.sizeBytes) },
            ) { uri -> if (uri == refused) ReclaimGateResult(false, "no-local-hash") else ReclaimGateResult(true) }
            assertTrue("$mode skips the refused item", plan.approved.none { it.uri == refused })
            assertEquals("$mode", preview.count - 1, plan.approved.size)
        }
    }

    @Test
    fun durationsAreFormatted() {
        assertEquals("0:00", formatDuration(0))
        assertEquals("1:05", formatDuration(65_000))
        assertEquals("1:01:01", formatDuration(3_661_000))
    }
}
