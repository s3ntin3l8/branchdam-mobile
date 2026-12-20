package com.branchdam.mobile.triage

import com.branchdam.mobile.observer.MediaItem
import java.time.Instant
import java.time.ZoneId

/** One photo handed to the core's RAW+JPEG pairing rule (`BindingRawJpegPairs`). */
data class PairInput(val id: String, val folder: String, val name: String)

/** The pairing input for [items]: images only, folder = the file's directory. */
fun pairInputs(items: List<MediaItem>): List<PairInput> =
    items.filter { !it.isVideo }.map {
        val folder = it.filePath.substringBeforeLast('/', "").ifEmpty { it.folderName }
        PairInput(it.contentUri, folder, it.displayName)
    }

/** How "Free up" chooses among the items the server has verified. */
sealed interface FreeUpMode {
    /** Every verified item in the selected month groups (the original behaviour). */
    data object Everything : FreeUpMode

    /** The oldest items until [targetBytes] are reached. */
    data class OldestByBytes(val targetBytes: Long) : FreeUpMode

    /** Every item taken more than [months] months before now. */
    data class OlderThanMonths(val months: Int) : FreeUpMode

    /** The biggest videos until [targetBytes] are reached. */
    data class LargestVideosByBytes(val targetBytes: Long) : FreeUpMode

    /** The [count] biggest videos. */
    data class LargestVideosByCount(val count: Int) : FreeUpMode

    /** The RAW of RAW+JPEG pairs; the JPEG stays on the phone. */
    data object RawOfPairs : FreeUpMode
}

/**
 * What a mode would free, and the exact items [FreeUpPreview.items] that are
 * then sent to the reclaim gate: the preview and the delete share one list.
 */
data class FreeUpPreview(val items: List<MediaItem>) {
    val count: Int get() = items.size
    val bytes: Long get() = items.sumOf { it.sizeBytes }
    val videoCount: Int get() = items.count { it.isVideo }
    val oldestMillis: Long? get() = items.map { it.sortDateMillis }.filter { it > 0L }.minOrNull()
    val newestMillis: Long? get() = items.map { it.sortDateMillis }.filter { it > 0L }.maxOrNull()
}

/**
 * The items [mode] picks from [verified] (items the server reports verified
 * on a live Tier-3 master). Pure: it never decides safety, only which
 * verified items to offer, and the reclaim gate re-checks each at delete time.
 *
 * [rawIdsWithJpeg] holds the content URIs of the RAWs that have a same-folder
 * JPEG; it only matters to [FreeUpMode.RawOfPairs]. [Everything] is handled
 * by the month-group selection and returns all of [verified] here.
 */
fun selectForMode(
    mode: FreeUpMode,
    verified: List<MediaItem>,
    rawIdsWithJpeg: Set<String> = emptySet(),
    nowMillis: Long = System.currentTimeMillis(),
    zone: ZoneId = ZoneId.systemDefault(),
): List<MediaItem> = when (mode) {
    FreeUpMode.Everything -> verified
    is FreeUpMode.OldestByBytes ->
        takeUntilBytes(verified.filter { it.sortDateMillis > 0L }.sortedWith(oldestFirst), mode.targetBytes)
    is FreeUpMode.OlderThanMonths -> {
        val cutoff = Instant.ofEpochMilli(nowMillis).atZone(zone).minusMonths(mode.months.toLong()).toInstant().toEpochMilli()
        if (mode.months <= 0) emptyList()
        else verified.filter { it.sortDateMillis in 1 until cutoff }.sortedWith(oldestFirst)
    }
    is FreeUpMode.LargestVideosByBytes ->
        takeUntilBytes(verified.filter { it.isVideo }.sortedWith(largestFirst), mode.targetBytes)
    is FreeUpMode.LargestVideosByCount ->
        verified.filter { it.isVideo }.sortedWith(largestFirst).take(mode.count.coerceAtLeast(0))
    FreeUpMode.RawOfPairs -> verified.filter { it.contentUri in rawIdsWithJpeg }
}

private val oldestFirst = compareBy<MediaItem>({ it.sortDateMillis }, { it.contentUri })
private val largestFirst = compareByDescending<MediaItem> { it.sizeBytes }.thenBy { it.contentUri }

/** Items in order until their sizes add up to at least [targetBytes] (the one that crosses it included). */
private fun takeUntilBytes(sorted: List<MediaItem>, targetBytes: Long): List<MediaItem> {
    if (targetBytes <= 0L) return emptyList()
    val out = ArrayList<MediaItem>()
    var total = 0L
    for (item in sorted) {
        if (total >= targetBytes) break
        out += item
        total += item.sizeBytes
    }
    return out
}

enum class FreeUpKind { EVERYTHING, OLDEST, LARGEST_VIDEOS, RAW_PAIRS }

/** What the amount field of the Oldest and Largest modes means. */
enum class FreeUpTarget { GIGABYTES, MONTHS, COUNT }

private const val BYTES_PER_GB = 1024L * 1024L * 1024L

/**
 * The mode the picker's choices describe, or null while the amount is not a
 * positive number (the preview is then empty).
 */
fun buildFreeUpMode(kind: FreeUpKind, target: FreeUpTarget, amount: String): FreeUpMode? {
    val number = amount.trim().replace(',', '.').toDoubleOrNull()?.takeIf { it > 0.0 && it.isFinite() }
    return when (kind) {
        FreeUpKind.EVERYTHING -> FreeUpMode.Everything
        FreeUpKind.RAW_PAIRS -> FreeUpMode.RawOfPairs
        FreeUpKind.OLDEST -> when (target) {
            FreeUpTarget.MONTHS -> number?.toInt()?.takeIf { it > 0 }?.let { FreeUpMode.OlderThanMonths(it) }
            else -> number?.let { FreeUpMode.OldestByBytes((it * BYTES_PER_GB).toLong()) }
        }
        FreeUpKind.LARGEST_VIDEOS -> when (target) {
            FreeUpTarget.COUNT -> number?.toInt()?.takeIf { it > 0 }?.let { FreeUpMode.LargestVideosByCount(it) }
            else -> number?.let { FreeUpMode.LargestVideosByBytes((it * BYTES_PER_GB).toLong()) }
        }
    }
}

/**
 * The preview for [mode] (null: nothing). "Everything" keeps the month-group
 * selection; every other mode picks among all verified [groups] items.
 */
fun resolveFreeUp(
    mode: FreeUpMode?,
    groups: List<SafeSpaceGroup>,
    selectedKeys: Set<String>,
    rawIdsWithJpeg: Set<String>,
    nowMillis: Long = System.currentTimeMillis(),
    zone: ZoneId = ZoneId.systemDefault(),
): FreeUpPreview = when (mode) {
    null -> FreeUpPreview(emptyList())
    FreeUpMode.Everything -> FreeUpPreview(selectedItems(groups, selectedKeys))
    else -> FreeUpPreview(selectForMode(mode, groups.flatMap { it.items }, rawIdsWithJpeg, nowMillis, zone))
}

/** `m:ss`, or `h:mm:ss` from one hour; `0:00` for an unknown duration. */
fun formatDuration(millis: Long): String {
    val total = (millis.coerceAtLeast(0L) / 1000L)
    val h = total / 3600
    val m = (total % 3600) / 60
    val s = total % 60
    return if (h > 0) "%d:%02d:%02d".format(h, m, s) else "%d:%02d".format(m, s)
}
