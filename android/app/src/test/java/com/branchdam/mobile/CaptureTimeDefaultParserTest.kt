package com.branchdam.mobile

import com.branchdam.mobile.observer.CaptureTime
import org.junit.Assert.assertNull
import org.junit.Test

class CaptureTimeDefaultParserTest {
    // The JVM has no native library: the default parser must degrade to "no
    // filename date" rather than throw a LinkageError.
    @Test
    fun defaultParserDegradesToNullWithoutNativeLibrary() {
        assertNull(CaptureTime.fromFilename("IMG-20260817-WA0002.jpg"))
    }
}
