package com.branchdam.mobile

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.otg.OtgIngestManager
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.Locale

/**
 * [OtgIngestManager] built without a Context (as the JVM tests build it)
 * reports its per-file and folder errors with English fallbacks instead
 * of the R.string.otg_error_* resources. Each fallback must be exactly
 * its resource's text, so a reworded resource cannot leave the fallback
 * (and the tests that assert it) saying something else.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class OtgIngestManagerFallbackTest {

    private fun context(): Context = ApplicationProvider.getApplicationContext()

    @Test
    fun noMediaInFolderFallbackMatchesItsResource() {
        assertEquals(
            context().getString(R.string.otg_error_no_media_in_folder),
            OtgIngestManager.NO_MEDIA_IN_FOLDER,
        )
    }

    @Test
    fun enqueueFailedFallbackMatchesItsResource() {
        assertEquals(context().getString(R.string.otg_error_enqueue_failed), OtgIngestManager.ENQUEUE_FAILED)
    }

    @Test
    fun unsafePathFallbackMatchesItsResource() {
        // The unformatted text, placeholder included, and the formatted one.
        assertEquals(context().getString(R.string.otg_error_unsafe_path), OtgIngestManager.UNSAFE_PATH)
        val path = "../DCIM/IMG_0001.JPG"
        assertEquals(
            context().getString(R.string.otg_error_unsafe_path, path),
            String.format(Locale.ROOT, OtgIngestManager.UNSAFE_PATH, path),
        )
    }

    @Test
    fun finishCopyFailedFallbackMatchesItsResource() {
        assertEquals(
            context().getString(R.string.otg_error_finish_copy_failed),
            OtgIngestManager.FINISH_COPY_FAILED,
        )
    }

    @Test
    fun remainingFallbacksMatchTheirResources() {
        // getString without format arguments returns the placeholders as written.
        listOf(
            R.string.otg_default_device_label to OtgIngestManager.DEFAULT_DEVICE_LABEL,
            R.string.otg_error_unknown to OtgIngestManager.UNKNOWN_ERROR,
            R.string.otg_error_import_failed to OtgIngestManager.IMPORT_FAILED,
            R.string.otg_error_file_too_large to OtgIngestManager.FILE_TOO_LARGE,
            R.string.otg_error_invalid_size to OtgIngestManager.INVALID_SIZE,
            R.string.otg_error_open_stream to OtgIngestManager.OPEN_STREAM_FAILED,
            R.string.otg_error_copy_truncated to OtgIngestManager.COPY_TRUNCATED,
            R.string.otg_error_size_mismatch to OtgIngestManager.SIZE_MISMATCH,
            R.string.otg_error_hash_mismatch to OtgIngestManager.HASH_MISMATCH,
            R.string.otg_error_copy_failed to OtgIngestManager.COPY_FAILED,
        ).forEach { (id, fallback) -> assertEquals(context().getString(id), fallback) }
    }
}
