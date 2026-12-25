package com.branchdam.mobile

import android.content.Context
import android.net.Uri
import androidx.documentfile.provider.DocumentFile
import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.otg.OtgIngestManager
import com.branchdam.mobile.otg.OtgOtherFiles
import com.branchdam.mobile.otg.OtgState
import com.branchdam.mobile.otg.notice
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.Mockito.mockStatic
import org.mockito.kotlin.doReturn
import org.mockito.kotlin.mock
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class OtgOtherFilesNoticeTest {

    private fun notice(files: OtgOtherFiles) =
        files.notice(ApplicationProvider.getApplicationContext<Context>().resources)

    @Test
    fun noticeNamesTheCountAndTypes() {
        assertNull(notice(OtgOtherFiles()))
        assertEquals("1 other file is not imported (.wav)", notice(OtgOtherFiles(1, listOf("wav"))))
        assertEquals("3 other files are not imported (.abc, .xyz)", notice(OtgOtherFiles(3, listOf("abc", "xyz"))))
        assertEquals("2 other files are not imported", notice(OtgOtherFiles(2)))
    }

    @OptIn(ExperimentalCoroutinesApi::class, ExperimentalStdlibApi::class)
    @Test
    fun emptyPickedFolderErrorNamesTheFilesLeftBehind() = runTest(UnconfinedTestDispatcher()) {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val treeUri = Uri.parse("content://card/tree/root")
        val audio = mock<DocumentFile> { on { name } doReturn "a.wav" }
        val root = mock<DocumentFile> { on { listFiles() } doReturn arrayOf(audio) }
        val dispatcher = coroutineContext[CoroutineDispatcher]!!

        // The static mock is per thread; the unconfined dispatcher keeps the scan on this one.
        mockStatic(DocumentFile::class.java).use { documents ->
            documents.`when`<DocumentFile?> { DocumentFile.fromTreeUri(context, treeUri) }.thenReturn(root)
            val manager = OtgIngestManager(context = context, scope = this, ioDispatcher = dispatcher)

            manager.onDocumentTreeSelected(treeUri)

            val state = manager.state.value
            assertTrue("expected Error, got $state", state is OtgState.Error)
            assertEquals(
                context.getString(R.string.otg_error_no_media_in_folder) +
                    "\n\n1 other file is not imported (.wav)",
                (state as OtgState.Error).message,
            )
        }
    }
}
