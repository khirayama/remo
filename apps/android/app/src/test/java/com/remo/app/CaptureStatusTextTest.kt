package com.remo.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test
import java.util.Locale

class CaptureStatusTextTest {
    @Test
    fun settingsSubtitleDistinguishesOfflineFromStopped() {
        assertEquals("移動中は10秒、静止時は5分ごとに記録", CaptureStatusText.settingsSubtitle(capturing = true, online = true))
        assertEquals("GPSのみで記録中（場所名はオンライン復帰後に表示）", CaptureStatusText.settingsSubtitle(capturing = true, online = false))
        assertEquals("停止中", CaptureStatusText.settingsSubtitle(capturing = false, online = true))
        assertEquals("停止中", CaptureStatusText.settingsSubtitle(capturing = false, online = false))
    }

    @Test
    fun pillSaysWhenRecordingRunsOnGpsAlone() {
        assertEquals("記録中", CaptureStatusText.pill(recording = true, online = true))
        assertEquals("記録中（GPS）", CaptureStatusText.pill(recording = true, online = false))
        assertEquals("記録を停止中", CaptureStatusText.pill(recording = false, online = true))
    }

    @Test
    fun cacheKeySharesLabelsWithinAboutElevenMeters() {
        val japanese = Locale.JAPANESE
        assertEquals(
            placeLabelCacheKey(japanese, 35.681234, 139.767123),
            placeLabelCacheKey(japanese, 35.681239, 139.767124),
        )
        assertNotEquals(
            placeLabelCacheKey(japanese, 35.6812, 139.7671),
            placeLabelCacheKey(japanese, 35.6900, 139.7671),
        )
        // The geocoder language changes the label, so it is part of the key.
        assertNotEquals(
            placeLabelCacheKey(Locale.JAPANESE, 35.6812, 139.7671),
            placeLabelCacheKey(Locale.ENGLISH, 35.6812, 139.7671),
        )
    }
}
