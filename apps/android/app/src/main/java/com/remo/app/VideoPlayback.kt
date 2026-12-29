package com.remo.app

import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import android.view.Gravity
import android.widget.FrameLayout
import android.widget.VideoView
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Pause
import androidx.compose.material.icons.outlined.PlayArrow
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import java.util.Locale
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext

/** In the order the viewer prefers them. */
internal enum class VideoSource { LOCAL, CLIP, FRAMES }

internal fun videoSource(hasLocal: Boolean, hasClip: Boolean, hasFrames: Boolean, failed: Set<VideoSource>): VideoSource? = when {
    hasLocal && VideoSource.LOCAL !in failed -> VideoSource.LOCAL
    hasClip && VideoSource.CLIP !in failed -> VideoSource.CLIP
    hasFrames && VideoSource.FRAMES !in failed -> VideoSource.FRAMES
    else -> null
}

/**
 * The asset on this device that the tapped item stands for: the one whose poster
 * is [digest], or any video of the record when the item is not a backed-up one.
 */
private fun localVideo(context: Context, entry: LogEntry, digest: String?, preferred: LibraryPhoto?, library: List<LibraryPhoto>): LibraryPhoto? {
    val videos = library.filter { it.mediaType == MediaType.VIDEO }
    if (digest != null) {
        val digests = PhotoIndexStore.get(context).uploadedDigests()
        return videos.find { digests[it.id to entry.id] == digest }
    }
    val own = videos.filter { PhotoLibrary.eventIdFor(context, it) == entry.id }
    return own.find { it.id == preferred?.id } ?: own.firstOrNull()
}

private sealed interface Playing {
    data class Video(val uri: Uri, val source: VideoSource) : Playing
    data class Frames(val images: List<Bitmap>) : Playing
}

/**
 * Sits over the viewer's poster. Nothing plays before the play button is
 * tapped; a source that fails gives way to the next one.
 */
@Composable
internal fun VideoOverlay(entry: LogEntry, digest: String?, libraryPhoto: LibraryPhoto?, library: List<LibraryPhoto>, poster: Bitmap?, modifier: Modifier = Modifier) {
    val context = LocalContext.current
    var local by remember(entry.id, digest) { mutableStateOf<LibraryPhoto?>(null) }
    var backup by remember(entry.id, digest) { mutableStateOf<RemoteVideo?>(null) }
    var posterKey by remember(entry.id, digest) { mutableStateOf(digest) }
    var failed by remember(entry.id, digest) { mutableStateOf(emptySet<VideoSource>()) }
    var requested by remember(entry.id, digest) { mutableStateOf(false) }
    var playing by remember(entry.id, digest) { mutableStateOf<Playing?>(null) }
    var looked by remember(entry.id, digest) { mutableStateOf(false) }

    LaunchedEffect(entry.id, digest, libraryPhoto) {
        withContext(Dispatchers.IO) {
            local = runCatching { localVideo(context, entry, digest, libraryPhoto, library) }.getOrNull()
            posterKey = digest ?: runCatching { PhotoBackup.remoteIDs(entry.id).firstOrNull() }.getOrNull()
            val token = SecureTokenStore.get()
            backup = if (token == null) null else fetchRemoteVideos(entry.id, token).videos.find { it.poster == posterKey }
        }
        looked = true
    }

    // A clip downloaded before plays without a connection.
    val cached = remember(posterKey, looked) { posterKey?.let { VideoCache.cached(context, it) } }
    val source = videoSource(local != null, cached != null || backup?.clip != null, backup?.frames?.isNotEmpty() == true, failed)

    LaunchedEffect(requested, source) {
        if (!requested || playing != null) return@LaunchedEffect
        when (source) {
            VideoSource.LOCAL -> playing = Playing.Video(local!!.uri, source)
            VideoSource.CLIP -> {
                val file = withContext(Dispatchers.IO) {
                    cached ?: backup?.clip?.let { clip -> SecureTokenStore.get()?.let { VideoCache.download(context, entry.id, posterKey!!, clip, it) } }
                }
                if (file == null) failed = failed + source else playing = Playing.Video(Uri.fromFile(file), source)
            }
            VideoSource.FRAMES -> {
                val images = withContext(Dispatchers.IO) {
                    val token = SecureTokenStore.get() ?: return@withContext emptyList()
                    backup?.frames.orEmpty().mapNotNull { VideoCache.frame(entry.id, posterKey!!, it, token) }
                }
                if (images.isEmpty()) failed = failed + source else playing = Playing.Frames(listOfNotNull(poster) + images)
            }
            null -> requested = false
        }
    }

    Box(modifier) {
        when (val current = playing) {
            is Playing.Video -> VideoPlayer(current.uri) {
                // A download that cannot be played is not worth keeping.
                if (current.source == VideoSource.CLIP) current.uri.path?.let { java.io.File(it).delete() }
                playing = null
                failed = failed + current.source
            }
            is Playing.Frames -> FramePlayer(current.images)
            null -> when {
                requested && source != null -> CircularProgressIndicator(Modifier.align(Alignment.Center).size(40.dp), color = Color.White, strokeWidth = 3.dp)
                source != null -> IconButton(
                    onClick = { requested = true },
                    modifier = Modifier.align(Alignment.Center).size(72.dp).background(Color.Black.copy(alpha = 0.55f), CircleShape),
                ) { Icon(Icons.Outlined.PlayArrow, tr("再生"), tint = Color.White, modifier = Modifier.size(44.dp)) }
                looked && failed.isNotEmpty() -> Text(tr("再生できませんでした"), style = MaterialTheme.typography.bodyMedium, color = Color.White, modifier = Modifier.align(Alignment.Center).semantics { liveRegion = LiveRegionMode.Polite })
            }
        }
    }
}

private fun playbackTime(milliseconds: Int): String = "%d:%02d".format(Locale.US, milliseconds / 60_000, milliseconds / 1_000 % 60)

@Composable
private fun PlayerControls(playing: Boolean, onToggle: () -> Unit, modifier: Modifier, content: @Composable androidx.compose.foundation.layout.RowScope.() -> Unit) {
    val toggle = remember { FocusRequester() }
    val focusLater = rememberKeyboardFocus()
    // The play button these replace is gone.
    LaunchedEffect(Unit) { focusLater(toggle) }
    Row(
        modifier.fillMaxWidth().navigationBarsPadding().padding(bottom = 80.dp).background(Color.Black.copy(alpha = 0.55f)).padding(horizontal = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        IconButton(onClick = onToggle, modifier = Modifier.focusRequester(toggle)) { Icon(if (playing) Icons.Outlined.Pause else Icons.Outlined.PlayArrow, if (playing) tr("一時停止") else tr("再生"), tint = Color.White) }
        content()
    }
}

/** The platform player: enough for local files and the clips, and adds nothing to the app. */
@Composable
private fun VideoPlayer(uri: Uri, onError: () -> Unit) {
    var view by remember(uri) { mutableStateOf<VideoView?>(null) }
    var playing by remember(uri) { mutableStateOf(true) }
    var position by remember(uri) { mutableIntStateOf(0) }
    var duration by remember(uri) { mutableIntStateOf(0) }
    LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) {
        playing = false
        view?.pause()
    }
    LaunchedEffect(view, playing) {
        while (isActive && playing) {
            view?.takeIf { it.isPlaying }?.let { position = it.currentPosition }
            delay(250)
        }
    }
    DisposableEffect(uri) { onDispose { view?.stopPlayback() } }
    Box(Modifier.fillMaxSize().background(Color.Black)) {
        AndroidView(
            factory = { context ->
                val video = VideoView(context).apply {
                    // The controls drawn over it take the keyboard.
                    isFocusable = false
                    isFocusableInTouchMode = false
                    setOnPreparedListener {
                        duration = it.duration.coerceAtLeast(0)
                        // Prepared again after returning from the background.
                        seekTo(position)
                        if (playing) start()
                    }
                    setOnCompletionListener { playing = false; position = duration }
                    setOnErrorListener { _, _, _ -> onError(); true }
                    setVideoURI(uri)
                }
                view = video
                // Filling the frame makes VideoView scale up to it, keeping the aspect
                // ratio; by itself a low resolution copy is shown at its own small size.
                FrameLayout(context).apply {
                    addView(video, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT, Gravity.CENTER))
                }
            },
            modifier = Modifier.fillMaxSize(),
        )
        PlayerControls(playing, {
            view?.let {
                if (playing) it.pause()
                else {
                    if (duration > 0 && position >= duration) { position = 0; it.seekTo(0) }
                    it.start()
                }
                playing = !playing
            }
        }, Modifier.align(Alignment.BottomCenter)) {
            Text(playbackTime(position), style = MaterialTheme.typography.labelMedium.tabular, color = Color.White)
            val seek = tr("再生位置")
            val at = playbackTime(position)
            Slider(
                value = position.toFloat(),
                onValueChange = { position = it.toInt(); view?.seekTo(it.toInt()) },
                valueRange = 0f..duration.coerceAtLeast(1).toFloat(),
                modifier = Modifier.weight(1f).padding(horizontal = 12.dp).semantics {
                    contentDescription = seek
                    stateDescription = at
                },
            )
            Text(playbackTime(duration), style = MaterialTheme.typography.labelMedium.tabular, color = Color.White)
        }
    }
}

/** The stand-in when there is no video: the poster, then each frame. */
@Composable
private fun FramePlayer(images: List<Bitmap>) {
    var playing by remember(images) { mutableStateOf(true) }
    var index by remember(images) { mutableIntStateOf(0) }
    LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) { playing = false }
    LaunchedEffect(images, playing) {
        while (playing) {
            delay(1_200)
            index = (index + 1) % images.size
        }
    }
    Box(Modifier.fillMaxSize().background(Color.Black)) {
        Image(images[index].asImageBitmap(), tr("動画のコマ"), Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
        PlayerControls(playing, { playing = !playing }, Modifier.align(Alignment.BottomCenter)) {
            Text(tr("コマ {0} / {1}", index + 1, images.size), style = MaterialTheme.typography.labelMedium.tabular, color = Color.White)
        }
    }
}
