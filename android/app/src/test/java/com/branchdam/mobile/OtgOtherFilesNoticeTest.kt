package com.branchdam.mobile

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.otg.OtgOtherFiles
import com.branchdam.mobile.otg.notice
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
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
}
