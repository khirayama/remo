package com.remo.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class WeekStripTest {
    @Test
    fun weeksStartOnSundayAndCoverSevenDays() {
        val week = weekDays(weekIndex("2026-12-05"))
        assertEquals("2026-11-29", week.first())
        assertEquals("2026-12-05", week.last())
        assertEquals(7, week.size)
        assertEquals(weekIndex("2026-12-05") + 1, weekIndex("2026-12-06"))
        assertEquals("2026-12-27", weekDays(weekIndex("2027-01-01")).first())
    }

    @Test
    fun coverIsTheEarliestPhotoBeforeAnyVideo() {
        fun media(id: String, at: Long, type: MediaType) = LogEntry(id = id, startedAt = at, source = EventSource.PHOTO, mediaType = type, photoCount = 1, updatedAt = at)
        val video = media("video", 0, MediaType.VIDEO)
        assertEquals("early", coverEntry(listOf(media("late", 120, MediaType.PHOTO), video, media("early", 60, MediaType.PHOTO)))?.id)
        assertEquals("video", coverEntry(listOf(video))?.id)
        assertNull(coverEntry(emptyList()))
    }
}
