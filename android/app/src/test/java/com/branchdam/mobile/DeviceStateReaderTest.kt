package com.branchdam.mobile

import org.junit.Assert.assertEquals
import org.junit.Test

class DeviceStateReaderTest {
    @Test
    fun batteryPercentScalesLevel() {
        assertEquals(50, DeviceStateReader.batteryPercent(50, 100))
        assertEquals(25, DeviceStateReader.batteryPercent(1, 4))
    }

    @Test
    fun batteryPercentIsZeroWhenUnknown() {
        assertEquals(0, DeviceStateReader.batteryPercent(-1, 100))
        assertEquals(0, DeviceStateReader.batteryPercent(50, 0))
    }

    @Test
    fun batteryPercentIsClamped() {
        assertEquals(100, DeviceStateReader.batteryPercent(300, 100))
    }
}
