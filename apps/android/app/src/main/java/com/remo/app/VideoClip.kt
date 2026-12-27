// Transformer and its settings are marked unstable as a whole.
@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package com.remo.app

import android.content.Context
import android.net.ConnectivityManager
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.core.content.edit
import androidx.media3.common.MediaItem
import androidx.media3.common.Metadata
import androidx.media3.common.MimeTypes
import androidx.media3.container.Mp4LocationData
import androidx.media3.effect.Presentation
import androidx.media3.transformer.AudioEncoderSettings
import androidx.media3.transformer.Composition
import androidx.media3.transformer.DefaultEncoderFactory
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.InAppMp4Muxer
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import java.io.File
import java.util.Collections
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.coroutineContext

/** "Back videos up in low resolution", off unless this account turned it on on this device. */
internal object VideoClipSetting {
    private fun preferences(context: Context) = context.getSharedPreferences("rem_video_backup", Context.MODE_PRIVATE)

    fun isEnabled(context: Context, account: String? = SecureTokenStore.accountId()): Boolean =
        account != null && preferences(context).getBoolean("clip_$account", false)

    fun setEnabled(context: Context, enabled: Boolean, account: String? = SecureTokenStore.accountId()) {
        if (account != null) preferences(context).edit { putBoolean("clip_$account", enabled) }
        if (enabled) ClipBackupWorker.enqueue(context) else ClipBackupWorker.cancel(context)
    }
}

/**
 * Writes the first minute of [source] to [output] as H.264 and AAC, [width] x
 * [height] as shown, SDR, with the index in front so it plays while loading.
 */
internal suspend fun transcodeClip(context: Context, source: Uri, output: File, width: Int, height: Int) = withContext(Dispatchers.Main) {
    // Transformer is driven from one thread with a Looper; its work runs on its own threads.
    suspendCancellableCoroutine { continuation ->
        val item = EditedMediaItem.Builder(
            MediaItem.Builder()
                .setUri(source)
                .setClippingConfiguration(MediaItem.ClippingConfiguration.Builder().setEndPositionMs(CLIP_MAX_DURATION_MS).build())
                .build(),
        ).setEffects(Effects(emptyList(), listOf(Presentation.createForWidthAndHeight(width, height, Presentation.LAYOUT_SCALE_TO_FIT)))).build()
        val composition = Composition.Builder(EditedMediaItemSequence.Builder(item).build())
            .setHdrMode(Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL)
            .build()
        val encoders = DefaultEncoderFactory.Builder(context)
            .setRequestedVideoEncoderSettings(VideoEncoderSettings.Builder().setBitrate(1_000_000).build())
            .setRequestedAudioEncoderSettings(AudioEncoderSettings.Builder().setBitrate(96_000).build())
            .build()
        val transformer = Transformer.Builder(context)
            .setVideoMimeType(MimeTypes.VIDEO_H264)
            .setAudioMimeType(MimeTypes.AUDIO_AAC)
            .setEncoderFactory(encoders)
            // The camera's GPS position stays on the device: the user may have corrected or removed it.
            .setMuxerFactory(InAppMp4Muxer.Factory { entries: MutableSet<Metadata.Entry> -> entries.removeAll { it is Mp4LocationData } }.setAttemptStreamableOutputEnabled(true))
            .addListener(object : Transformer.Listener {
                override fun onCompleted(composition: Composition, exportResult: ExportResult) {
                    if (continuation.isActive) continuation.resume(Unit)
                }
                override fun onError(composition: Composition, exportResult: ExportResult, exportException: ExportException) {
                    if (continuation.isActive) continuation.resumeWithException(exportException)
                }
            })
            .build()
        val handler = Handler(Looper.getMainLooper())
        continuation.invokeOnCancellation { handler.post { transformer.cancel() } }
        transformer.start(composition, output.absolutePath)
    }
}

/** The video itself is at fault, so trying again cannot help. Busy codecs, a full disk and the like pass. */
internal fun isUndecodable(errorCode: Int): Boolean =
    errorCode == ExportException.ERROR_CODE_DECODING_FAILED || errorCode == ExportException.ERROR_CODE_DECODING_FORMAT_UNSUPPORTED

/**
 * Makes and uploads low resolution copies, one at a time, apart from the normal
 * sync so that neither location capture nor the records wait for it.
 */
class ClipBackupWorker(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result = try {
        // WorkManager stops a worker after ten minutes.
        withTimeoutOrNull(9 * 60_000L) { backUp() } ?: Result.retry()
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        Result.retry()
    }

    private suspend fun backUp(): Result = withContext(Dispatchers.IO) {
        val context = applicationContext
        // Whatever a killed process left behind.
        val directory = File(context.cacheDir, "video-clip-work").apply { deleteRecursively(); mkdirs() }
        val account = SecureTokenStore.accountId() ?: return@withContext Result.success()
        val token = SecureTokenStore.get() ?: return@withContext Result.success()
        val store = LogStore.get(context)
        fun allowed() = VideoClipSetting.isEnabled(context, account) && SecureTokenStore.accountId() == account && SecureTokenStore.get() == token
        suspend fun active(eventId: String) = store.photoEntries().any { it.id == eventId } && eventId !in store.rejectedPhotoIds()
        if (!allowed() || store.owner() != account) return@withContext Result.success()

        val index = PhotoIndexStore.get(context)
        val markers = index.uploadedMarkers(account)
        val done = index.finishedVideos(account, PhotoIndexStore.VIDEO_CLIP)
        val events = store.photoEntries().mapTo(HashSet(), LogEntry::id).apply { removeAll(store.rejectedPhotoIds()) }
        val remote = HashMap<String, RemoteVideos>()
        val started = SystemClock.elapsedRealtime()
        var handled = 0
        for (video in PhotoLibrary.queryAll(context).filter { it.mediaType == MediaType.VIDEO }) {
            coroutineContext.ensureActive()
            if (!allowed()) break
            val eventId = PhotoLibrary.eventIdFor(context, video)?.takeIf(events::contains) ?: continue
            val poster = posterDigest(markers, video, eventId) ?: continue
            val marker = videoMarker(video, eventId, poster)
            if (marker in done || marker in skipped) continue
            // Leaves room for one more conversion and upload within the limit.
            if (SystemClock.elapsedRealtime() - started > 4 * 60_000L) {
                if (handled > 0) enqueue(context, ExistingWorkPolicy.APPEND_OR_REPLACE)
                break
            }
            if (isMetered(context)) return@withContext Result.retry()
            val stored = remote.getOrPut(eventId) { fetchRemoteVideos(eventId, token) }
            when (stored.response) {
                VideoResponse.ACCEPTED -> Unit
                VideoResponse.SKIP -> { skipped += marker; continue }
                VideoResponse.STOP -> return@withContext Result.retry()
                VideoResponse.SESSION_REJECTED -> return@withContext Result.success()
            }
            fun finish() = index.finishVideo(account, PhotoIndexStore.VIDEO_CLIP, marker)
            if (stored.videos.find { it.poster == poster }?.clip != null) { finish(); continue }
            var info: VideoInfo? = null
            if (!withVideo(context, video.uri) { _, read -> info = read }) continue
            val shown = info
            if (shown == null) { finish(); continue }
            handled++
            val output = File.createTempFile("clip", ".mp4", directory)
            try {
                val (width, height) = clipSize(shown.width, shown.height)
                val converted = try {
                    withTimeoutOrNull(4 * 60_000L) { transcodeClip(context, video.uri, output, width, height) } != null
                } catch (error: ExportException) {
                    if (isUndecodable(error.errorCode)) finish() else skipped += marker
                    android.util.Log.w(TAG, "Unable to convert a video: ${error.errorCodeName}", error)
                    continue
                }
                if (!converted) { skipped += marker; continue }
                if (output.length() > CLIP_MAX_BYTES) { finish(); continue }
                var duration = 0L
                withVideo(context, Uri.fromFile(output)) { _, read -> duration = read?.durationMs ?: 0L }
                if (duration <= 0L) { skipped += marker; continue }
                // Making it took a while: the setting, account, network or record may have changed.
                if (!allowed() || !active(eventId)) continue
                if (isMetered(context)) return@withContext Result.retry()
                when (uploadVideoClip(eventId, poster, output, duration.coerceAtMost(61_000L), token)) {
                    VideoResponse.ACCEPTED -> finish()
                    // Includes a full account: converting it again before the app restarts would be wasted.
                    VideoResponse.SKIP -> skipped += marker
                    VideoResponse.STOP -> return@withContext Result.retry()
                    VideoResponse.SESSION_REJECTED -> return@withContext Result.success()
                }
            } finally { output.delete() }
        }
        Result.success()
    }

    private fun isMetered(context: Context): Boolean =
        context.getSystemService(ConnectivityManager::class.java)?.isActiveNetworkMetered != false

    companion object {
        private const val TAG = "RemoVideoClip"
        private const val WORK_NAME = "remo-video-clips"
        /** Videos that failed for now; converting them on every backup would drain the battery. */
        private val skipped: MutableSet<String> = Collections.synchronizedSet(HashSet())

        fun enqueue(context: Context, policy: ExistingWorkPolicy = ExistingWorkPolicy.KEEP) {
            if (!VideoClipSetting.isEnabled(context)) return
            val request = OneTimeWorkRequestBuilder<ClipBackupWorker>()
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.UNMETERED).setRequiresBatteryNotLow(true).build())
                .build()
            WorkManager.getInstance(context).enqueueUniqueWork(WORK_NAME, policy, request)
        }

        fun cancel(context: Context) {
            WorkManager.getInstance(context).cancelUniqueWork(WORK_NAME)
        }
    }
}
