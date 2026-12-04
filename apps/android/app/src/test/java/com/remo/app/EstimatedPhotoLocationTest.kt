package com.remo.app

import org.junit.Assert.assertEquals
import org.junit.Test

class EstimatedPhotoLocationTest {
    private fun photo(id: String, latitude: Double?, source: PhotoLocationSource?) =
        LogEntry(id = id, startedAt = 60_000L, latitude = latitude, longitude = latitude?.let { 130.3 }, originalLatitude = latitude, originalLongitude = latitude?.let { 130.3 }, locationSource = source, source = EventSource.PHOTO, mediaType = MediaType.PHOTO, photoCount = 1)

    @Test fun marksPlacedAndInferredPhotosOnly() {
        val track = LogEntry(id = "track", startedAt = 60_000L, latitude = 33.6, longitude = 130.4, accuracyMeters = 10.0)
        val logs = listOf(
            track,
            photo("placed", 33.5, PhotoLocationSource.EXIF),
            photo("without-gps", null, null),
            photo("inferred", 33.5, PhotoLocationSource.INFERRED),
            photo("manual", 33.5, PhotoLocationSource.MANUAL),
            photo("exif-kept", 33.5, PhotoLocationSource.EXIF).copy(photoLocationAutoPlacementDisabled = true),
        )

        assertEquals(setOf("placed", "without-gps", "inferred"), prepareTimeline(logs).estimatedPhotoIds)
    }

    @Test fun aPhotoWithoutANearbyLogKeepsItsOwnLocation() {
        assertEquals(emptySet<String>(), prepareTimeline(listOf(photo("own", 33.5, PhotoLocationSource.EXIF))).estimatedPhotoIds)
    }
}
