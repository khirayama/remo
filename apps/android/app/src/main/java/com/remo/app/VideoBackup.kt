package com.remo.app

import java.io.File
import java.net.HttpURLConnection
import java.security.MessageDigest
import kotlinx.coroutines.ensureActive
import org.json.JSONObject
import kotlin.coroutines.coroutineContext

// The rules of docs/VIDEO-BACKUP.md that need no device, and the requests both
// the frame upload and the low resolution clip use.

internal const val MAX_VIDEO_FRAMES = 6
internal const val CLIP_MAX_DURATION_MS = 60_000L
internal const val CLIP_MAX_BYTES = 12_000_000L
private const val CLIP_SHORT_SIDE = 480

/** Where the frames of a video of [durationMs] are taken, in the original video. */
fun videoFramePositions(durationMs: Long): List<Long> {
    if (durationMs <= 0L) return emptyList()
    val count = if (durationMs >= CLIP_MAX_DURATION_MS) MAX_VIDEO_FRAMES.toLong() else (durationMs / 2_000L).coerceIn(1L, 4L)
    return (0L until count).map { durationMs * (2 * it + 1) / (2 * count) }
}

/** The clip's size for a video shown as [width] x [height]: short side at most 480, never upscaled, both even. */
internal fun clipSize(width: Int, height: Int): Pair<Int, Int> {
    val scale = minOf(1.0, CLIP_SHORT_SIDE.toDouble() / minOf(width, height))
    fun even(side: Int) = ((side * scale).toInt() / 2 * 2).coerceAtLeast(2)
    return even(width) to even(height)
}

internal enum class VideoResponse { ACCEPTED, SKIP, STOP, SESSION_REJECTED }

/** The same handling as a preview upload: 4xx and 507 skip this video, everything else ends the pass. */
internal fun classifyVideoResponse(code: Int): VideoResponse = when {
    code in 200..299 -> VideoResponse.ACCEPTED
    code == 401 -> VideoResponse.SESSION_REJECTED
    code == 507 || (code in 400..499 && code != 429) -> VideoResponse.SKIP
    else -> VideoResponse.STOP
}

internal data class RemoteFrame(val positionMs: Long, val digest: String)
internal data class RemoteClip(val digest: String, val sizeBytes: Long, val durationMs: Long)
internal data class RemoteVideo(val poster: String, val frames: List<RemoteFrame>, val clip: RemoteClip?)

private val DIGEST = Regex("[0-9a-f]{64}")

/** The body of GET /photos/:eventId/videos. Digests become file names, so anything else is dropped. */
internal fun parseRemoteVideos(body: String): List<RemoteVideo> {
    val array = JSONObject(body).getJSONArray("data")
    return (0 until array.length()).mapNotNull { index ->
        val item = array.getJSONObject(index)
        val poster = item.optString("poster").takeIf(DIGEST::matches) ?: return@mapNotNull null
        val frames = item.optJSONArray("frames")?.let { list ->
            (0 until list.length()).mapNotNull { position ->
                val frame = list.getJSONObject(position)
                val digest = frame.optString("digest").takeIf(DIGEST::matches) ?: return@mapNotNull null
                RemoteFrame(frame.getLong("positionMs"), digest)
            }
        }.orEmpty()
        val clip = item.optJSONObject("clip")?.let { value ->
            val digest = value.optString("digest").takeIf(DIGEST::matches) ?: return@let null
            RemoteClip(digest, value.optLong("sizeBytes"), value.optLong("durationMs"))
        }
        RemoteVideo(poster, frames.sortedBy(RemoteFrame::positionMs), clip)
    }
}

/** The positions the server still needs; a video holds six frames at most. */
internal fun missingFramePositions(positions: List<Long>, remote: RemoteVideo?): List<Long> {
    val stored = remote?.frames?.mapTo(HashSet(), RemoteFrame::positionMs) ?: return positions
    return if (stored.size >= MAX_VIDEO_FRAMES) emptyList() else positions.filterNot(stored::contains)
}

/** The stored preview digest of [video] in [eventId], or null while it is unknown. */
internal fun posterDigest(markers: Map<String, String?>, video: LibraryPhoto, eventId: String): String? =
    markers["${video.id}:${video.modifiedAt}:${video.size}:$eventId"]?.takeIf(String::isNotEmpty)

/** Changes with the asset's content, its record and its poster, so any of them is uploaded again. */
internal fun videoMarker(video: LibraryPhoto, eventId: String, poster: String): String =
    "${video.id}:${video.modifiedAt}:${video.size}:$eventId:$poster"

internal fun sha256(bytes: ByteArray): String = MessageDigest.getInstance("SHA-256").digest(bytes).toHex()

internal fun sha256(file: File): String {
    val digest = MessageDigest.getInstance("SHA-256")
    file.inputStream().use { input ->
        val buffer = ByteArray(64 * 1024)
        while (true) {
            val count = input.read(buffer)
            if (count < 0) break
            digest.update(buffer, 0, count)
        }
    }
    return digest.digest().toHex()
}

private fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }

/** The answer of the list request; [videos] is only set when it was accepted. */
internal data class RemoteVideos(val response: VideoResponse, val videos: List<RemoteVideo> = emptyList())

/** Network failures and unreadable answers count as [VideoResponse.STOP]: try again later. */
internal fun fetchRemoteVideos(eventId: String, token: String): RemoteVideos = runCatching {
    val request = PhotoBackup.connection("$eventId/videos", token)
    try {
        val response = classifyVideoResponse(request.responseCode)
        if (response != VideoResponse.ACCEPTED) RemoteVideos(response)
        else RemoteVideos(response, parseRemoteVideos(request.inputStream.bufferedReader().use { it.readText() }))
    } finally { request.disconnect() }
}.getOrElse { RemoteVideos(VideoResponse.STOP) }

private inline fun put(path: String, token: String, type: String, length: Long, write: (HttpURLConnection) -> Unit): VideoResponse {
    val request = PhotoBackup.connection(path, token)
    return try {
        request.requestMethod = "PUT"
        request.setRequestProperty("Content-Type", type)
        request.setFixedLengthStreamingMode(length)
        request.doOutput = true
        try {
            write(request)
        } catch (error: java.io.IOException) {
            // The server may refuse before it has taken the whole body; its answer still counts.
            if (runCatching { request.responseCode }.getOrDefault(-1) < 0) throw error
        }
        classifyVideoResponse(request.responseCode)
    } catch (cancelled: kotlinx.coroutines.CancellationException) {
        throw cancelled
    } catch (_: java.io.IOException) {
        VideoResponse.STOP
    } finally { request.disconnect() }
}

internal fun uploadVideoFrame(eventId: String, poster: String, positionMs: Long, jpeg: ByteArray, token: String): VideoResponse =
    put("$eventId/$poster/frames/$positionMs/${sha256(jpeg)}", token, "image/jpeg", jpeg.size.toLong()) { request ->
        request.outputStream.use { it.write(jpeg) }
    }

/** Streamed from the file in pieces, so a cancelled upload stops between two of them. */
internal suspend fun uploadVideoClip(eventId: String, poster: String, file: File, durationMs: Long, token: String): VideoResponse {
    val context = coroutineContext
    return put("$eventId/$poster/clip/${sha256(file)}?durationMs=$durationMs", token, "video/mp4", file.length()) { request ->
        request.outputStream.use { output ->
            file.inputStream().use { input ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    context.ensureActive()
                    val count = input.read(buffer)
                    if (count < 0) break
                    output.write(buffer, 0, count)
                }
            }
        }
    }
}
