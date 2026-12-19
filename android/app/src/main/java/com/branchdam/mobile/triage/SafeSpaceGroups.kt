package com.branchdam.mobile.triage

import com.branchdam.mobile.observer.MediaItem
import java.time.Instant
import java.time.ZoneId

/** Eligible items from one calendar month ([year] and [month] are 0 for undated items). */
data class SafeSpaceGroup(
    val key: String,
    val year: Int,
    val month: Int,
    val items: List<MediaItem>,
) {
    val photoCount: Int get() = items.count { !it.isVideo }
    val videoCount: Int get() = items.count { it.isVideo }
    val bytes: Long get() = items.sumOf { it.sizeBytes }
    val isUndated: Boolean get() = year == 0
}

private val MediaItem.isVideo: Boolean
    get() = mimeType.startsWith("video/", ignoreCase = true)

/** Groups [items] by the month they were taken (else added), newest month first; undated items last. */
fun groupSafeSpaceByMonth(items: List<MediaItem>, zone: ZoneId = ZoneId.systemDefault()): List<SafeSpaceGroup> {
    val byKey = LinkedHashMap<String, MutableList<MediaItem>>()
    val ym = HashMap<String, Pair<Int, Int>>()
    for (item in items.sortedByDescending { it.sortDateMillis }) {
        val millis = item.sortDateMillis
        val key: String
        if (millis <= 0L) {
            key = "undated"
            ym[key] = 0 to 0
        } else {
            val date = Instant.ofEpochMilli(millis).atZone(zone)
            key = "%04d-%02d".format(date.year, date.monthValue)
            ym[key] = date.year to date.monthValue
        }
        byKey.getOrPut(key) { mutableListOf() } += item
    }
    return byKey.map { (key, list) -> SafeSpaceGroup(key, ym.getValue(key).first, ym.getValue(key).second, list) }
        .sortedWith(compareBy({ it.isUndated }, { -it.year }, { -it.month }))
}

/** The groups whose key is in [selectedKeys]. */
fun selectedGroups(groups: List<SafeSpaceGroup>, selectedKeys: Set<String>): List<SafeSpaceGroup> =
    groups.filter { it.key in selectedKeys }

/** What "Free Up" frees: the sum of the selected groups' sizes. */
fun selectedBytes(groups: List<SafeSpaceGroup>, selectedKeys: Set<String>): Long =
    selectedGroups(groups, selectedKeys).sumOf { it.bytes }

fun selectedItems(groups: List<SafeSpaceGroup>, selectedKeys: Set<String>): List<MediaItem> =
    selectedGroups(groups, selectedKeys).flatMap { it.items }

/** Why an item is not yet safe to free, bucketed from the engine's reason text. */
enum class NotYetSafeReason {
    /** The server has not confirmed the hash yet (or does not know the item). */
    NOT_VERIFIED,

    /** The server holds the item, but not as the Tier-3 archive copy. */
    NOT_ARCHIVE_COPY,

    /** The server asset is trashed (or otherwise not live). */
    TRASHED_ON_SERVER,

    /** The phone's copy no longer matches what was uploaded, or cannot be compared. */
    CHANGED_ON_PHONE,

    /** A reason this app version does not know. */
    OTHER,
}

/**
 * Maps a verdict reason (e.g. `VERIFIED_REQUIRED: lifecycle ineligible: TRASHED`)
 * to its bucket. The text after the last known gate prefix is matched, so the
 * `VERIFIED_REQUIRED:` / `reclaim ineligible:` wrappers do not matter. A missing
 * reason means no verdict reached us, which is treated as not verified.
 */
fun classifyNotYetSafe(reason: String?): NotYetSafeReason {
    val text = reason.orEmpty().substringAfter("reclaim ineligible: ").substringAfter("VERIFIED_REQUIRED:").trim()
    return when {
        text.isEmpty() -> NotYetSafeReason.NOT_VERIFIED
        text.startsWith("not verified") ||
            text.startsWith("node not found") ||
            text.startsWith("server has no record") ||
            text.startsWith("localID not found") ||
            text.startsWith("no-server-hash") -> NotYetSafeReason.NOT_VERIFIED
        text.startsWith("tier ineligible") -> NotYetSafeReason.NOT_ARCHIVE_COPY
        text.startsWith("lifecycle ineligible") -> NotYetSafeReason.TRASHED_ON_SERVER
        text.startsWith("local-changed") ||
            text.startsWith("no-local-baseline") ||
            text.startsWith("no-local-hash") ||
            text.startsWith("hash-mismatch") -> NotYetSafeReason.CHANGED_ON_PHONE
        else -> NotYetSafeReason.OTHER
    }
}

/**
 * Counts the checked [candidates] that are not eligible, per reason bucket.
 * Buckets with no items are left out; order follows [NotYetSafeReason].
 */
fun bucketNotYetSafe(
    candidates: List<MediaItem>,
    verdicts: List<SafeSpaceVerdict>,
): Map<NotYetSafeReason, Int> {
    val byId = verdicts.associateBy { it.localId }
    val counts = HashMap<NotYetSafeReason, Int>()
    for (item in candidates) {
        val verdict = byId[item.contentUri]
        if (verdict?.eligible == true) continue
        val bucket = classifyNotYetSafe(verdict?.reason)
        counts[bucket] = (counts[bucket] ?: 0) + 1
    }
    return NotYetSafeReason.entries.filter { it in counts }.associateWith { counts.getValue(it) }
}
