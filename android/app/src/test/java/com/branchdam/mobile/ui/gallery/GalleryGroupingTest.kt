package com.branchdam.mobile.ui.gallery

import com.branchdam.mobile.observer.MediaItem
import java.time.LocalDate
import java.time.YearMonth
import java.time.ZoneId
import java.time.ZonedDateTime
import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class GalleryGroupingTest {
    private val berlin = ZoneId.of("Europe/Berlin")
    private val today = LocalDate.of(2026, 8, 12)

    private fun item(id: Long, at: ZonedDateTime? = null, addedAt: ZonedDateTime? = null, name: String = "IMG_$id.jpg") =
        GalleryItem(
            MediaItem(
                id = id,
                contentUri = "content://media/$id",
                filePath = "/p/$id",
                displayName = name,
                mimeType = "image/jpeg",
                sizeBytes = 1L,
                dateTakenUnix = at?.toEpochSecond() ?: 0L,
                isRaw = false,
                dateAddedUnix = addedAt?.toEpochSecond() ?: 0L,
            )
        )

    private fun berlinTime(y: Int, m: Int, d: Int, h: Int = 12, min: Int = 0) =
        ZonedDateTime.of(y, m, d, h, min, 0, 0, berlin)

    private fun group(items: List<GalleryItem>, grouping: GalleryGrouping) =
        groupItems(items, grouping, berlin, today, GalleryGroupLabels(), Locale.US)

    @Test
    fun sectionSelectionCountsOnlySelectableItems() {
        val offloaded = item(3).copy(isOffloaded = true)
        val section = group(listOf(item(1), item(2), offloaded), GalleryGrouping.DAY).single()

        assertEquals(SectionSelection.NONE, sectionSelectionState(section, emptySet()))
        assertEquals(SectionSelection.NONE, sectionSelectionState(section, setOf(3L)))
        assertEquals(SectionSelection.PARTIAL, sectionSelectionState(section, setOf(1L, 3L)))
        assertEquals(SectionSelection.ALL, sectionSelectionState(section, setOf(1L, 2L)))

        val offloadedSection = section.copy(items = listOf(offloaded))
        assertEquals(SectionSelection.NONE, sectionSelectionState(offloadedSection, setOf(3L)))
    }

    @Test
    fun dayGroupingSplitsAtLocalMidnight() {
        // 23:59 and 00:01 Berlin are 21:59/22:01 UTC the previous day / same day.
        val items = listOf(
            item(1, berlinTime(2026, 8, 10, 0, 1)),
            item(2, berlinTime(2026, 8, 9, 23, 59)),
            item(3, berlinTime(2026, 8, 9, 8)),
        )
        val sections = group(items, GalleryGrouping.DAY)
        assertEquals(listOf(LocalDate.of(2026, 8, 10), LocalDate.of(2026, 8, 9)), sections.map { it.key })
        assertEquals(listOf(1L), sections[0].items.map { it.mediaItem.id })
        assertEquals(listOf(2L, 3L), sections[1].items.map { it.mediaItem.id })
    }

    @Test
    fun itemsOrderedByAnotherSortStillYieldUniqueSectionKeys() {
        // A list still sorted by size/name while the sort flips to DATE.
        val items = listOf(
            item(1, berlinTime(2026, 8, 10, 9)),
            item(2, berlinTime(2026, 8, 9, 9)),
            item(3, berlinTime(2026, 8, 10, 18)),
        )
        val sections = group(items, GalleryGrouping.DAY)
        assertEquals(listOf(LocalDate.of(2026, 8, 10), LocalDate.of(2026, 8, 9)), sections.map { it.key })
        assertEquals(listOf(1L, 3L), sections[0].items.map { it.mediaItem.id })
    }

    @Test
    fun monthGroupingSplitsAtMonthBoundary() {
        val items = listOf(
            item(1, berlinTime(2026, 9, 1, 0, 30)),
            item(2, berlinTime(2026, 8, 31, 23, 30)),
            item(3, berlinTime(2026, 8, 1, 0, 30)),
        )
        val sections = group(items, GalleryGrouping.MONTH)
        assertEquals(listOf(YearMonth.of(2026, 9), YearMonth.of(2026, 8)), sections.map { it.key })
        assertEquals(listOf(1, 2), sections.map { it.items.size })
        assertEquals("September 2026", sections[0].label)
        assertEquals("August 2026", sections[1].label)
        assertEquals("Aug 2026", sections[1].bubbleLabel)
    }

    @Test
    fun dstDayStaysOneSection() {
        // 2026-03-29 is 23 hours long in Berlin.
        val items = listOf(
            item(1, berlinTime(2026, 3, 29, 23, 30)),
            item(2, berlinTime(2026, 3, 29, 3, 30)),
            item(3, berlinTime(2026, 3, 29, 0, 10)),
            item(4, berlinTime(2026, 3, 28, 23, 50)),
        )
        val sections = group(items, GalleryGrouping.DAY)
        assertEquals(2, sections.size)
        assertEquals(3, sections[0].items.size)
        assertEquals(LocalDate.of(2026, 3, 29), sections[0].key)
    }

    @Test
    fun undatedItemGroupsByDateAdded() {
        val items = listOf(
            item(1, addedAt = berlinTime(2026, 8, 11, 9)),
            item(2, berlinTime(2026, 8, 11, 20)),
        )
        val sections = group(items, GalleryGrouping.DAY)
        assertEquals(1, sections.size)
        assertEquals(LocalDate.of(2026, 8, 11), sections[0].key)
    }

    @Test
    fun ascendingInputKeepsOldestFirst() {
        val items = listOf(
            item(1, berlinTime(2026, 8, 9)),
            item(2, berlinTime(2026, 8, 9, 18)),
            item(3, berlinTime(2026, 8, 10)),
        )
        val sections = group(items, GalleryGrouping.DAY)
        assertEquals(listOf(LocalDate.of(2026, 8, 9), LocalDate.of(2026, 8, 10)), sections.map { it.key })
        assertEquals(listOf(1L, 2L), sections[0].items.map { it.mediaItem.id })
    }

    @Test
    fun dayLabelsForTodayYesterdayThisYearAndOtherYear() {
        val items = listOf(
            item(1, berlinTime(2026, 8, 12)),
            item(2, berlinTime(2026, 8, 11)),
            item(3, berlinTime(2026, 8, 10)),
            item(4, berlinTime(2025, 12, 24)),
        )
        val labels = group(items, GalleryGrouping.DAY).map { it.label }
        assertEquals(listOf("Today", "Yesterday", "Mon, Aug 10", "Wed, Dec 24, 2025"), labels)
    }

    @Test
    fun emptyInputHasNoSections() {
        assertTrue(group(emptyList(), GalleryGrouping.MONTH).isEmpty())
    }

    @Test
    fun dateSortGetsHeadersAndOtherSortsAreFlat() {
        val items = listOf(item(1, berlinTime(2026, 8, 12), name = "b.jpg"), item(2, berlinTime(2026, 8, 10), name = "a.jpg"))
        val dated = buildGridEntries(items, GallerySortProperty.DATE, GalleryGrouping.DAY, berlin, today, GalleryGroupLabels(), Locale.US)
        assertEquals(
            listOf(true, false, true, false),
            dated.map { it is GalleryGridEntry.Header },
        )
        assertEquals(listOf<Any>("header:2026-08-12", 1L, "header:2026-08-10", 2L), dated.map { it.key })

        val byName = buildGridEntries(items, GallerySortProperty.NAME, GalleryGrouping.DAY, berlin, today, GalleryGroupLabels(), Locale.US)
        assertEquals(listOf("B", "A"), byName.map { it.bubble })
        assertTrue(byName.none { it is GalleryGridEntry.Header })

        val bySize = buildGridEntries(items, GallerySortProperty.SIZE, GalleryGrouping.DAY, berlin, today, GalleryGroupLabels(), Locale.US)
        assertTrue(bySize.all { it.bubble == null })
    }

    @Test
    fun yearTicksOnlyForMultiYearLibraries() {
        val sameYear = buildGridEntries(
            listOf(item(1, berlinTime(2026, 8, 12)), item(2, berlinTime(2026, 2, 1))),
            GallerySortProperty.DATE, GalleryGrouping.MONTH, berlin, today, GalleryGroupLabels(), Locale.US,
        )
        assertTrue(yearTicks(sameYear).isEmpty())

        val multi = buildGridEntries(
            listOf(item(1, berlinTime(2026, 8, 12)), item(2, berlinTime(2025, 2, 1))),
            GallerySortProperty.DATE, GalleryGrouping.MONTH, berlin, today, GalleryGroupLabels(), Locale.US,
        )
        assertEquals(listOf(0 to 2026, 2 to 2025), yearTicks(multi))
    }

    @Test
    fun indexForYMapsLinearly() {
        assertEquals(0, indexForY(-5f, 100f, 9))
        assertEquals(9, indexForY(500f, 100f, 9))
        assertEquals(5, indexForY(50f, 100f, 9)) // round(4.5) = 5
        assertEquals(0, indexForY(10f, 100f, 0))
    }
}
