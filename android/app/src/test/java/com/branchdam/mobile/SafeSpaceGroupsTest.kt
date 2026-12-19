package com.branchdam.mobile

import com.branchdam.mobile.observer.MediaItem
import com.branchdam.mobile.triage.NotYetSafeReason
import com.branchdam.mobile.triage.SafeSpaceVerdict
import com.branchdam.mobile.triage.bucketNotYetSafe
import com.branchdam.mobile.triage.classifyNotYetSafe
import com.branchdam.mobile.triage.groupSafeSpaceByMonth
import com.branchdam.mobile.triage.selectedBytes
import com.branchdam.mobile.triage.selectedItems
import java.time.ZoneId
import java.time.ZonedDateTime
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class SafeSpaceGroupsTest {
    private val utc = ZoneId.of("UTC")

    private fun item(id: Long, size: Long, year: Int, month: Int, video: Boolean = false, undated: Boolean = false) =
        MediaItem(
            id = id,
            contentUri = "content://media/external/images/media/$id",
            filePath = "/x/$id",
            displayName = "f$id",
            mimeType = if (video) "video/mp4" else "image/jpeg",
            sizeBytes = size,
            dateTakenUnix = if (undated) 0L else ZonedDateTime.of(year, month, 15, 12, 0, 0, 0, utc).toEpochSecond(),
            isRaw = false,
        )

    @Test
    fun groupsByMonthNewestFirstWithTypeSplitAndUndatedLast() {
        val items = listOf(
            item(1, 100, 2024, 1),
            item(2, 200, 2024, 3, video = true),
            item(3, 400, 2024, 3),
            item(4, 800, 0, 0, undated = true),
        )
        val groups = groupSafeSpaceByMonth(items, utc)
        assertEquals(listOf("2024-03", "2024-01", "undated"), groups.map { it.key })
        assertEquals(1, groups[0].photoCount)
        assertEquals(1, groups[0].videoCount)
        assertEquals(600L, groups[0].bytes)
        assertEquals(2, groups[0].items.size)
        assertTrue(groups[2].isUndated)
    }

    @Test
    fun selectedTotalEqualsSumOfSelectedGroups() {
        val groups = groupSafeSpaceByMonth(
            listOf(item(1, 100, 2024, 1), item(2, 200, 2024, 2), item(3, 400, 2024, 2)),
            utc,
        )
        val all = groups.map { it.key }.toSet()
        assertEquals(700L, selectedBytes(groups, all))
        assertEquals(100L, selectedBytes(groups, setOf("2024-01")))
        assertEquals(0L, selectedBytes(groups, emptySet()))
        assertEquals(listOf(1L), selectedItems(groups, setOf("2024-01")).map { it.id })
        assertEquals(3, selectedItems(groups, all).size)
    }

    @Test
    fun reasonsMapToBuckets() {
        fun c(r: String?) = classifyNotYetSafe(r)
        assertEquals(NotYetSafeReason.NOT_VERIFIED, c("VERIFIED_REQUIRED: not verified on server"))
        assertEquals(NotYetSafeReason.NOT_VERIFIED, c("VERIFIED_REQUIRED: no-server-hash: server returned no fullHash"))
        assertEquals(NotYetSafeReason.NOT_VERIFIED, c("VERIFIED_REQUIRED: node not found on server"))
        assertEquals(NotYetSafeReason.NOT_VERIFIED, c("VERIFIED_REQUIRED: server has no record of node"))
        assertEquals(NotYetSafeReason.NOT_VERIFIED, c(null))
        assertEquals(NotYetSafeReason.NOT_ARCHIVE_COPY, c("VERIFIED_REQUIRED: tier ineligible: TIER1"))
        assertEquals(NotYetSafeReason.TRASHED_ON_SERVER, c("VERIFIED_REQUIRED: lifecycle ineligible: TRASHED"))
        assertEquals(NotYetSafeReason.CHANGED_ON_PHONE, c("VERIFIED_REQUIRED: hash-mismatch: server fullHash differs from local hash"))
        assertEquals(NotYetSafeReason.CHANGED_ON_PHONE, c("branchdam: VERIFIED_REQUIRED: reclaim ineligible: local-changed: size 1 differs from 2"))
        assertEquals(NotYetSafeReason.CHANGED_ON_PHONE, c("VERIFIED_REQUIRED: no-local-hash: none"))
        assertEquals(NotYetSafeReason.CHANGED_ON_PHONE, c("local state lookup: sql: database is closed"))
        assertEquals(NotYetSafeReason.OTHER, c("VERIFIED_REQUIRED: something new"))
    }

    @Test
    fun bucketsCountOnlyIneligibleItemsAndTreatMissingVerdictAsNotVerified() {
        val a = item(1, 1, 2024, 1)
        val b = item(2, 1, 2024, 1)
        val c = item(3, 1, 2024, 1)
        val d = item(4, 1, 2024, 1)
        val e = item(5, 1, 2024, 1)
        val verdicts = listOf(
            SafeSpaceVerdict(a.contentUri, true),
            SafeSpaceVerdict(b.contentUri, false, "VERIFIED_REQUIRED: lifecycle ineligible: TRASHED"),
            SafeSpaceVerdict(c.contentUri, false, "VERIFIED_REQUIRED: tier ineligible: TIER1"),
            SafeSpaceVerdict(d.contentUri, false, "VERIFIED_REQUIRED: not verified on server"),
        )
        val buckets = bucketNotYetSafe(listOf(a, b, c, d, e), verdicts)
        assertEquals(
            mapOf(
                NotYetSafeReason.NOT_VERIFIED to 2,
                NotYetSafeReason.NOT_ARCHIVE_COPY to 1,
                NotYetSafeReason.TRASHED_ON_SERVER to 1,
            ),
            buckets,
        )
    }
}
