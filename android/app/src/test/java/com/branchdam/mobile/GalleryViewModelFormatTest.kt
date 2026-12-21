import com.branchdam.mobile.ui.gallery.formatCollectionDates
import com.branchdam.mobile.ui.gallery.GalleryDateRange
import com.branchdam.mobile.ui.gallery.formatDateTaken
import com.branchdam.mobile.ui.gallery.formatFileSize
import kotlinx.coroutines.ExperimentalCoroutinesApi
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
internal class GalleryViewModelFormatTest : GalleryViewModelTestSupport() {

    @Test
    fun testFormatFileSize() {
        assertEquals("0 B", formatFileSize(0L))
        assertEquals("0 B", formatFileSize(-10L))
        assertEquals("500.0 B", formatFileSize(500L))
        assertEquals("1.5 KB", formatFileSize(1536L))
        assertEquals("10.0 MB", formatFileSize(10_485_760L))
        assertEquals("2.5 GB", formatFileSize(2_684_354_560L))
    }
    @Test
    fun testFormatDateTaken() {
        assertEquals("Unknown", formatDateTaken(0L))
        assertEquals("Unknown", formatDateTaken(-1L))

        val formatted = formatDateTaken(1724000000L)
        assertNotNull(formatted)
        assertTrue("Date should start with 2024", formatted.startsWith("2024"))
    }
    @Test
    fun testFormatCollectionDates() {
        val us = java.util.Locale.US
        fun fmt(range: GalleryDateRange) =
            formatCollectionDates(range, berlinZone, us, { "from $it" }, { "until $it" })
        fun days(a: java.time.LocalDate, b: java.time.LocalDate) = GalleryDateRange.ofLocalDays(a, b, berlinZone)
        fun d(m: Int, day: Int, y: Int = 2026) = java.time.LocalDate.of(y, m, day)

        assertEquals("Aug 10 – 24", fmt(collection().toDateRange()!!))
        assertEquals("Aug 28 – Sep 3", fmt(days(d(8, 28), d(9, 3))))
        assertEquals("Dec 30, 2026 – Jan 2, 2027", fmt(days(d(12, 30), d(1, 2, 2027))))
        assertEquals("Aug 10", fmt(days(d(8, 10), d(8, 10))))
        assertEquals("from Aug 10, 2026", fmt(collection(to = "").toDateRange()!!))
        assertEquals("until Aug 24, 2026", fmt(collection(from = "").toDateRange()!!))
    }
}
