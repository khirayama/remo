package com.remo.app

import android.content.Context
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import java.util.Collections
import kotlinx.coroutines.ensureActive
import kotlin.coroutines.coroutineContext

/** Videos handled by one pass; each one costs up to six decodes and uploads. */
private const val MAX_VIDEOS_PER_PASS = 10
private const val FRAME_SIDE = 640

/** How a video is shown: width and height already turned by its rotation. */
internal data class VideoInfo(val width: Int, val height: Int, val durationMs: Long)

/**
 * Runs [block] with a retriever on [uri]. Returns false without calling it when
 * the asset cannot be opened now (worth another try); [block] gets a null info
 * when it opened but is not a video that can be decoded.
 */
internal inline fun withVideo(context: Context, uri: Uri, block: (MediaMetadataRetriever, VideoInfo?) -> Unit): Boolean {
    val descriptor: ParcelFileDescriptor = runCatching { context.contentResolver.openFileDescriptor(uri, "r") }.getOrNull() ?: return false
    descriptor.use {
        val retriever = MediaMetadataRetriever()
        try {
            val info = runCatching { retriever.setDataSource(it.fileDescriptor); videoInfo(retriever) }.getOrNull()
            block(retriever, info)
        } finally { retriever.release() }
    }
    return true
}

internal fun videoInfo(retriever: MediaMetadataRetriever): VideoInfo? {
    fun number(key: Int) = retriever.extractMetadata(key)?.toLongOrNull()
    val width = number(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toInt()?.takeIf { it > 0 } ?: return null
    val height = number(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toInt()?.takeIf { it > 0 } ?: return null
    val turned = (number(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION) ?: 0L) % 180L != 0L
    val duration = number(MediaMetadataRetriever.METADATA_KEY_DURATION) ?: 0L
    return if (turned) VideoInfo(height, width, duration) else VideoInfo(width, height, duration)
}

/** The frame at [positionMs], or the nearest key frame where the exact one cannot be decoded. */
private fun frameAt(retriever: MediaMetadataRetriever, info: VideoInfo, positionMs: Long): Bitmap? =
    listOf(MediaMetadataRetriever.OPTION_CLOSEST, MediaMetadataRetriever.OPTION_CLOSEST_SYNC).firstNotNullOfOrNull { option ->
        runCatching {
            // The square box keeps the aspect ratio whichever way the video is turned. Older
            // releases return the full frame, which the JPEG encoder scales down.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                val side = minOf(FRAME_SIDE, maxOf(info.width, info.height))
                retriever.getScaledFrameAtTime(positionMs * 1000, option, side, side)
            } else retriever.getFrameAtTime(positionMs * 1000, option)
        }.getOrNull()
    }

internal object VideoFrames {
    /** Refused by the server: decoding them on every backup would drain the battery for the same answer. */
    private val refused: MutableSet<String> = Collections.synchronizedSet(HashSet())

    /**
     * Uploads the frames of videos whose poster is in the backup. Returns true
     * while some are still unfinished. Only a rejected session is thrown: the
     * frames must not turn a finished photo backup into a failed one.
     */
    suspend fun uploadPending(context: Context, token: String, account: String, active: Set<String>, videos: List<LibraryPhoto>): Boolean {
        val index = PhotoIndexStore.get(context)
        val markers = index.uploadedMarkers(account)
        val done = index.finishedVideos(account, PhotoIndexStore.VIDEO_FRAMES)
        /** What the server already has, asked once per record. */
        val remote = HashMap<String, RemoteVideos>()
        var handled = 0
        var remaining = false
        for (video in videos) {
            coroutineContext.ensureActive()
            val eventId = PhotoLibrary.eventIdFor(context, video)?.takeIf(active::contains) ?: continue
            val poster = posterDigest(markers, video, eventId) ?: continue
            val marker = videoMarker(video, eventId, poster)
            if (marker in done || "$account:$marker" in refused) continue
            if (handled >= MAX_VIDEOS_PER_PASS) return true
            val stored = remote.getOrPut(eventId) { fetchRemoteVideos(eventId, token) }
            when (stored.response) {
                VideoResponse.ACCEPTED -> Unit
                VideoResponse.SKIP -> { refused += "$account:$marker"; continue }
                VideoResponse.STOP -> return true
                VideoResponse.SESSION_REJECTED -> throw sessionRejected()
            }
            var skipped = false
            val opened = withVideo(context, video.uri) { retriever, info ->
                // A video that cannot be decoded has no positions and is finished as it is.
                val positions = info?.let { videoFramePositions(it.durationMs) }.orEmpty()
                for (position in missingFramePositions(positions, stored.videos.find { it.poster == poster })) {
                    coroutineContext.ensureActive()
                    val jpeg = frameAt(retriever, info!!, position)?.let(PhotoBackup::jpeg) ?: continue
                    when (uploadVideoFrame(eventId, poster, position, jpeg, token)) {
                        VideoResponse.ACCEPTED -> Unit
                        VideoResponse.SKIP -> { skipped = true; break }
                        VideoResponse.STOP -> return true
                        VideoResponse.SESSION_REJECTED -> throw sessionRejected()
                    }
                }
            }
            when {
                !opened -> remaining = true
                skipped -> { refused += "$account:$marker"; handled++ }
                else -> { index.finishVideo(account, PhotoIndexStore.VIDEO_FRAMES, marker); handled++ }
            }
        }
        return remaining
    }
}

internal fun sessionRejected() = ApiException(401, "Authentication required", "unauthorized")
