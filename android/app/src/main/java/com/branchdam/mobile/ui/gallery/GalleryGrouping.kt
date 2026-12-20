package com.branchdam.mobile.ui.gallery

import java.time.Instant
import java.time.LocalDate
import java.time.YearMonth
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

/** How the Gallery groups items under DATE sort. */
enum class GalleryGrouping { DAY, MONTH }

/** Localized words the pure grouping code cannot look up itself. */
data class GalleryGroupLabels(
    val today: String = "Today",
    val yesterday: String = "Yesterday",
)

/**
 * One group of consecutive gallery items. [key] is a [LocalDate] for
 * [GalleryGrouping.DAY] and a [YearMonth] for [GalleryGrouping.MONTH].
 */
data class GallerySection(
    val key: Any,
    val label: String,
    val items: List<GalleryItem>,
    /** Short month label for the scrubber bubble, e.g. "Aug 2026". */
    val bubbleLabel: String,
    val year: Int,
) {
    val selectableCount: Int = items.count { !it.isOffloaded }

    fun selectedCount(selectedIds: Set<Long>): Int =
        items.count { !it.isOffloaded && it.mediaItem.id in selectedIds }
}

enum class SectionSelection { NONE, PARTIAL, ALL }

fun sectionSelectionState(section: GallerySection, selectedIds: Set<Long>): SectionSelection =
    when (section.selectedCount(selectedIds)) {
        0 -> SectionSelection.NONE
        section.selectableCount -> SectionSelection.ALL
        else -> SectionSelection.PARTIAL
    }

/**
 * Splits [items] (already sorted, either direction) into sections that share a
 * day or month of [MediaItem.sortDateMillis] in [zone]. Order is preserved,
 * so DESC input yields newest-first sections and ASC input oldest-first.
 */
fun groupItems(
    items: List<GalleryItem>,
    grouping: GalleryGrouping,
    zone: ZoneId,
    today: LocalDate = LocalDate.now(zone),
    labels: GalleryGroupLabels = GalleryGroupLabels(),
    locale: Locale = Locale.getDefault(),
): List<GallerySection> {
    // Bucket by key (first-seen order) rather than by run, so an input that is
    // momentarily ordered by another sort still yields unique section keys.
    val buckets = LinkedHashMap<Any, ArrayList<GalleryItem>>()
    for (item in items) {
        val date = Instant.ofEpochMilli(item.primaryMediaItem.sortDateMillis).atZone(zone).toLocalDate()
        val key: Any = if (grouping == GalleryGrouping.DAY) date else YearMonth.from(date)
        buckets.getOrPut(key) { ArrayList() } += item
    }
    return buckets.map { (key, bucket) ->
        val day = if (key is LocalDate) key else (key as YearMonth).atDay(1)
        val label = when (key) {
            is LocalDate -> dayLabel(key, today, labels, locale)
            else -> MONTH_LABEL.withLocale(locale).format(day)
        }
        GallerySection(
            key = key,
            label = label,
            items = bucket,
            bubbleLabel = BUBBLE_LABEL.withLocale(locale).format(day),
            year = day.year,
        )
    }
}

private val MONTH_LABEL = DateTimeFormatter.ofPattern("LLLL yyyy")
private val BUBBLE_LABEL = DateTimeFormatter.ofPattern("LLL yyyy")
private val DAY_LABEL = DateTimeFormatter.ofPattern("EEE, MMM d")
private val DAY_LABEL_WITH_YEAR = DateTimeFormatter.ofPattern("EEE, MMM d, yyyy")

private fun dayLabel(day: LocalDate, today: LocalDate, labels: GalleryGroupLabels, locale: Locale): String = when {
    day == today -> labels.today
    day == today.minusDays(1) -> labels.yesterday
    day.year == today.year -> DAY_LABEL.withLocale(locale).format(day)
    else -> DAY_LABEL_WITH_YEAR.withLocale(locale).format(day)
}

/** One cell of the flattened Gallery grid: a full-width header or a media item. */
sealed interface GalleryGridEntry {
    /** Stable lazy-grid key. Headers are Strings, items are Longs, so they never collide. */
    val key: Any

    /** Text the scrubber bubble shows while this entry is at the top, or null for none. */
    val bubble: String?

    /** Year for the scrubber's tick marks; null when the grid is not date-grouped. */
    val year: Int?

    data class Header(
        val section: GallerySection,
        override val key: Any = "header:${section.key}",
    ) : GalleryGridEntry {
        override val bubble: String get() = section.bubbleLabel
        override val year: Int get() = section.year
    }

    data class Item(
        val item: GalleryItem,
        override val bubble: String?,
        override val year: Int?,
    ) : GalleryGridEntry {
        override val key: Any get() = item.mediaItem.id
    }
}

/**
 * Flattens the displayed [items] into grid entries. Under DATE sort each
 * section gets a header before its items; under SIZE or NAME the grid is
 * flat (the scrubber shows the first letter for NAME and nothing for SIZE).
 */
fun buildGridEntries(
    items: List<GalleryItem>,
    sortProperty: GallerySortProperty,
    grouping: GalleryGrouping,
    zone: ZoneId,
    today: LocalDate = LocalDate.now(zone),
    labels: GalleryGroupLabels = GalleryGroupLabels(),
    locale: Locale = Locale.getDefault(),
): List<GalleryGridEntry> {
    if (sortProperty != GallerySortProperty.DATE) {
        return items.map { item ->
            val bubble = if (sortProperty == GallerySortProperty.NAME) nameInitial(item) else null
            GalleryGridEntry.Item(item, bubble, null)
        }
    }
    val entries = ArrayList<GalleryGridEntry>(items.size + 16)
    for (section in groupItems(items, grouping, zone, today, labels, locale)) {
        entries += GalleryGridEntry.Header(section)
        section.items.mapTo(entries) { GalleryGridEntry.Item(it, section.bubbleLabel, section.year) }
    }
    return entries
}

private fun nameInitial(item: GalleryItem): String {
    val first = item.primaryMediaItem.displayName.firstOrNull() ?: return "#"
    return if (first.isLetter()) first.uppercaseChar().toString() else "#"
}

/** Index of the first entry of each year, for the scrubber's tick marks; empty unless the grid spans several years. */
fun yearTicks(entries: List<GalleryGridEntry>): List<Pair<Int, Int>> {
    val ticks = ArrayList<Pair<Int, Int>>()
    var last: Int? = null
    entries.forEachIndexed { index, entry ->
        val year = entry.year
        if (year != null && year != last) {
            ticks += index to year
            last = year
        }
    }
    return if (ticks.size > 1) ticks else emptyList()
}
