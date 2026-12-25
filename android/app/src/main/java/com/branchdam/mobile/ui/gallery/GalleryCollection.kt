package com.branchdam.mobile.ui.gallery

import java.time.OffsetDateTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale
import org.json.JSONArray

/**
 * A branchDAM collection (saved search) as `BindingListServerCollections`
 * reports it. [capturedFrom]/[capturedTo] are the server's RFC 3339 instants of
 * its half-open capture-date range, verbatim, "" when that bound is open.
 */
data class ServerCollection(
    val id: Long,
    val name: String,
    val shared: Boolean,
    val capturedFrom: String,
    val capturedTo: String,
    val hasOtherFilters: Boolean,
    val queryValid: Boolean,
) {
    /**
     * The collection's dates as a Gallery range, or null when it has none the
     * phone can use: an invalid query, neither bound set, a bound that does not
     * parse, or an empty/inverted range. A missing bound is open-ended.
     */
    fun toDateRange(): GalleryDateRange? {
        if (!queryValid) return null
        if (capturedFrom.isBlank() && capturedTo.isBlank()) return null
        val from = if (capturedFrom.isBlank()) Long.MIN_VALUE else parseInstantMillis(capturedFrom) ?: return null
        val to = if (capturedTo.isBlank()) Long.MAX_VALUE else parseInstantMillis(capturedTo) ?: return null
        return if (to > from) GalleryDateRange(from, to) else null
    }

    /** True when the collection can be picked (it has a usable date range). */
    val hasDateRange: Boolean get() = toDateRange() != null

    private fun parseInstantMillis(value: String): Long? = try {
        OffsetDateTime.parse(value.trim()).toInstant().toEpochMilli()
    } catch (_: java.time.format.DateTimeParseException) {
        null
    }
}

/** The collection the Gallery is scoped to; kept with the other filters. */
data class SelectedCollection(val id: Long, val name: String, val datesOnly: Boolean)

/** Parses `BindingListServerCollections`'s JSON array. */
fun parseServerCollections(json: String?): List<ServerCollection> {
    if (json.isNullOrBlank()) return emptyList()
    val array = JSONArray(json)
    val out = ArrayList<ServerCollection>(array.length())
    for (i in 0 until array.length()) {
        val obj = array.optJSONObject(i) ?: continue
        out += ServerCollection(
            id = obj.optLong("id", 0L),
            name = obj.optString("name", ""),
            shared = obj.optBoolean("shared", false),
            capturedFrom = obj.optString("capturedFrom", ""),
            capturedTo = obj.optString("capturedTo", ""),
            hasOtherFilters = obj.optBoolean("hasOtherFilters", false),
            queryValid = obj.optBoolean("queryValid", true),
        )
    }
    return out
}

/** What the filter sheet's "Server collection" section shows. */
sealed interface CollectionsState {
    data object Idle : CollectionsState
    data object Loading : CollectionsState
    data class Loaded(val collections: List<ServerCollection>) : CollectionsState
    /** The server has no collections route: it needs an update. */
    data object Unsupported : CollectionsState
    /** The server rejected the device's credentials: re-pair. */
    data object AuthFailed : CollectionsState
    /** The account that paired the device is disabled. */
    data object AccountDisabled : CollectionsState
    data class Failed(val message: String) : CollectionsState
}

/** What the banner above the grid shows while a collection is active. */
data class CollectionBanner(
    val range: GalleryDateRange,
    /** Items in range that are NOT_ENQUEUED or FAILED. */
    val missing: List<GalleryItem>,
    /** The Gallery's selected folders the list was narrowed to; empty when none. */
    val folders: List<String> = emptyList(),
) {
    val count: Int get() = missing.size
    val totalBytes: Long
        get() = missing.sumOf { it.primaryMediaItem.sizeBytes + (it.companionMediaItem?.sizeBytes ?: 0L) }
}

/** True for the two states "Upload all" picks up. */
fun GalleryItem.isMissingFromServer(): Boolean =
    !isOffloaded && !isTrashedOnServer && (backupStatus == "NOT_ENQUEUED" || backupStatus == "FAILED")

/**
 * "Aug 10 – 24" for a range inside one month, "Aug 28 – Sep 3" inside one
 * year, with the year added across years. An open end reads "From Aug 10" /
 * "Until Aug 24" through [from]/[until].
 */
fun formatCollectionDates(
    range: GalleryDateRange,
    zone: ZoneId,
    locale: Locale,
    from: (String) -> String,
    until: (String) -> String,
): String {
    val monthDay = DateTimeFormatter.ofPattern("MMM d", locale)
    val full = DateTimeFormatter.ofPattern("MMM d, yyyy", locale)
    val startOpen = range.fromMillis == Long.MIN_VALUE
    val endOpen = range.toMillisExclusive == Long.MAX_VALUE
    if (startOpen && endOpen) return ""
    if (startOpen) return until(full.format(range.lastLocalDay(zone)))
    if (endOpen) return from(full.format(range.firstLocalDay(zone)))
    val first = range.firstLocalDay(zone)
    val last = range.lastLocalDay(zone)
    return when {
        first == last -> monthDay.format(first)
        first.year != last.year -> "${full.format(first)} – ${full.format(last)}"
        first.month != last.month -> "${monthDay.format(first)} – ${monthDay.format(last)}"
        else -> "${monthDay.format(first)} – ${last.dayOfMonth}"
    }
}
