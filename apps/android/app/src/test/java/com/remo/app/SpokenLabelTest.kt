package com.remo.app

import org.junit.Assert.assertEquals
import org.junit.Test

class SpokenLabelTest {
    @Test
    fun aRowIsReadAsOneLineWithoutItsMissingParts() {
        assertEquals("滞在、自宅、1時間", spokenLabel("滞在", null, "自宅", "", "1時間"))
    }

    @Test
    fun aRangeWithinOneMinuteIsOneTime() {
        assertEquals(formatTime(0), spokenTimeRange(0, 30_000))
        assertEquals(formatTime(0), spokenTimeRange(0, null))
        assertEquals("${formatTime(0)}から${formatTime(3_600_000)}まで", spokenTimeRange(0, 3_600_000))
    }
}
