// Transformer and its settings are marked unstable as a whole.
@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package com.remo.app

import android.net.Uri
import androidx.media3.transformer.ExportException
import org.json.JSONArray
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class VideoBackupTest {
    private fun fixture(): File {
        var directory: File? = File("").absoluteFile
        while (directory != null) {
            val candidate = File(directory, "shared/fixtures/video/frame-positions.expected.json")
            if (candidate.isFile) return candidate
            directory = directory.parentFile
        }
        error("frame-positions.expected.json not found")
    }

    @Test fun framePositionsMatchTheSharedFixture() {
        val cases = JSONArray(fixture().readText())
        assertTrue(cases.length() > 0)
        for (index in 0 until cases.length()) {
            val case = cases.getJSONObject(index)
            val expected = case.getJSONArray("positionsMs").let { list -> (0 until list.length()).map(list::getLong) }
            assertEquals("${case.getLong("durationMs")}", expected, videoFramePositions(case.getLong("durationMs")))
        }
    }

    @Test fun clipSizeLimitsTheShortSideWithoutUpscaling() {
        assertEquals(852 to 480, clipSize(1920, 1080))
        assertEquals(480 to 852, clipSize(1080, 1920))
        assertEquals(640 to 480, clipSize(1440, 1080))
        assertEquals(480 to 480, clipSize(2160, 2160))
        assertEquals(320 to 240, clipSize(320, 240))
        assertEquals(320 to 240, clipSize(321, 241))
        assertEquals(2 to 2, clipSize(1, 1))
    }

    @Test fun responsesAreClassifiedLikeThePreviewUpload() {
        assertEquals(VideoResponse.ACCEPTED, classifyVideoResponse(204))
        assertEquals(VideoResponse.SESSION_REJECTED, classifyVideoResponse(401))
        for (code in listOf(400, 404, 409, 413, 507)) assertEquals("$code", VideoResponse.SKIP, classifyVideoResponse(code))
        for (code in listOf(302, 429, 500, 503)) assertEquals("$code", VideoResponse.STOP, classifyVideoResponse(code))
    }

    private val poster = "a".repeat(64)
    private val digest = "b".repeat(64)

    @Test fun theVideoListIsParsed() {
        val videos = parseRemoteVideos(
            """{"data":[
              {"poster":"$poster","frames":[{"positionMs":3000,"digest":"$digest"},{"positionMs":1000,"digest":"$digest"}],"clip":{"digest":"$digest","sizeBytes":10,"durationMs":4000}},
              {"poster":"$digest","frames":[],"clip":null},
              {"poster":"../../escape","frames":[],"clip":null}
            ]}""",
        )
        assertEquals(listOf(poster, digest), videos.map(RemoteVideo::poster))
        assertEquals(listOf(1000L, 3000L), videos[0].frames.map(RemoteFrame::positionMs))
        assertEquals(RemoteClip(digest, 10, 4000), videos[0].clip)
        assertNull(videos[1].clip)
        assertTrue(parseRemoteVideos("""{"data":[]}""").isEmpty())
    }

    @Test fun onlyFramesTheServerLacksAreMade() {
        val positions = listOf(1000L, 3000L)
        fun video(vararg stored: Long) = RemoteVideo(poster, stored.map { RemoteFrame(it, digest) }, null)
        assertEquals(positions, missingFramePositions(positions, null))
        assertEquals(listOf(3000L), missingFramePositions(positions, video(1000)))
        assertTrue(missingFramePositions(positions, video(1000, 3000)).isEmpty())
        // A full video takes no more, even at other positions.
        assertTrue(missingFramePositions(positions, video(1, 2, 3, 4, 5, 6)).isEmpty())
    }

    @Test fun markersNeedAKnownPosterAndChangeWithTheAsset() {
        val video = LibraryPhoto(7, Uri.EMPTY, 100, MediaType.VIDEO, modifiedAt = 5, size = 9)
        assertEquals(poster, posterDigest(mapOf("7:5:9:event" to poster), video, "event"))
        assertNull(posterDigest(mapOf("7:5:9:event" to null), video, "event"))
        assertNull(posterDigest(mapOf("7:5:9:event" to ""), video, "event"))
        assertNull(posterDigest(mapOf("7:4:9:event" to poster), video, "event"))
        val marker = videoMarker(video, "event", poster)
        assertTrue(marker != videoMarker(video.copy(modifiedAt = 6), "event", poster))
        assertTrue(marker != videoMarker(video, "other", poster))
        assertTrue(marker != videoMarker(video, "event", digest))
    }

    @Test fun theViewerFallsBackInOrder() {
        assertEquals(VideoSource.LOCAL, videoSource(true, true, true, emptySet()))
        assertEquals(VideoSource.CLIP, videoSource(true, true, true, setOf(VideoSource.LOCAL)))
        assertEquals(VideoSource.FRAMES, videoSource(false, false, true, emptySet()))
        assertNull(videoSource(false, false, false, emptySet()))
    }

    @Test fun theClipCacheDropsTheOldestFirstAndKeepsTheNewFile() {
        // Each entry is (modified, size).
        val files = listOf(3L to 40L, 1L to 40L, 2L to 40L)
        assertEquals(listOf(1L to 40L), cacheEvictions(files, 80, files[0], { it.second }, { it.first }))
        assertEquals(listOf(2L to 40L, 3L to 40L), cacheEvictions(files, 40, files[1], { it.second }, { it.first }))
        assertTrue(cacheEvictions(files, 120, files[0], { it.second }, { it.first }).isEmpty())
    }

    @Test fun onlyFaultsOfTheVideoItselfArePermanent() {
        assertTrue(isUndecodable(ExportException.ERROR_CODE_DECODING_FAILED))
        assertTrue(isUndecodable(ExportException.ERROR_CODE_DECODING_FORMAT_UNSUPPORTED))
        assertTrue(!isUndecodable(ExportException.ERROR_CODE_ENCODER_INIT_FAILED))
        assertTrue(!isUndecodable(ExportException.ERROR_CODE_MUXING_FAILED))
    }
}
