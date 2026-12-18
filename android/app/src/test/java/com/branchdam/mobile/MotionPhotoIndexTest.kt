package com.branchdam.mobile

import com.branchdam.mobile.lineage.MotionPhotoIndex
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class MotionPhotoIndexTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private val calls = mutableListOf<String>()

    private fun index(file: File, answer: (String) -> Boolean = { true }) =
        MotionPhotoIndex(file) { uri -> calls += uri; answer(uri) }

    @Test
    fun hitIsReusedWithoutReading() {
        val idx = index(File(tmp.root, "i.tsv"))
        assertTrue(idx.resolve("content://a/1", "image/jpeg", 10, 100))
        assertTrue(idx.resolve("content://a/1", "image/jpeg", 10, 100))
        assertEquals(1, calls.size)
    }

    @Test
    fun hitSurvivesRestartViaFile() {
        val f = File(tmp.root, "i.tsv")
        val first = index(f)
        first.resolve("content://a/1", "image/jpeg", 10, 100)
        first.flush()
        calls.clear()
        val second = index(f) { false }
        assertTrue(second.resolve("content://a/1", "image/jpeg", 10, 100))
        assertTrue(calls.isEmpty())
    }

    @Test
    fun changedModifiedTriggersRecompute() {
        val idx = index(File(tmp.root, "i.tsv")) { calls.size >= 2 }
        assertFalse(idx.resolve("content://a/1", "image/jpeg", 10, 100))
        assertTrue(idx.resolve("content://a/1", "image/jpeg", 11, 100))
        assertEquals(2, calls.size)
    }

    @Test
    fun changedSizeTriggersRecompute() {
        val idx = index(File(tmp.root, "i.tsv"))
        idx.resolve("content://a/1", "image/heic", 10, 100)
        assertNull(idx.cached("content://a/1", 10, 101))
        idx.resolve("content://a/1", "image/heic", 10, 101)
        assertEquals(2, calls.size)
    }

    @Test
    fun videoAndRawAreNeverRead() {
        val idx = index(File(tmp.root, "i.tsv"))
        assertFalse(idx.resolve("content://v/1", "video/mp4", 10, 100))
        assertFalse(idx.resolve("content://r/1", "image/x-adobe-dng", 10, 100))
        assertTrue(calls.isEmpty())
    }
}
