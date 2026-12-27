package com.remo.app

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import java.io.File
import java.io.IOException

private const val CLIP_CACHE_BYTES = 120L * 1024 * 1024

/** The files to delete, oldest first, until [files] fit in [limit]. [keep] is the one just written. */
internal fun <T> cacheEvictions(files: List<T>, limit: Long, keep: T, size: (T) -> Long, modified: (T) -> Long): List<T> {
    var total = files.sumOf(size)
    return files.filter { it != keep }.sortedBy(modified).takeWhile { file ->
        (total > limit).also { if (it) total -= size(file) }
    }
}

/**
 * Backed-up videos downloaded for playback, named by their poster: the server
 * keeps the first clip of a poster, so a cached one never goes stale.
 */
internal object VideoCache {
    private fun directory(context: Context) = File(context.cacheDir, "video-backup")

    fun clear(context: Context) { directory(context).deleteRecursively() }

    fun cached(context: Context, poster: String): File? =
        File(directory(context), "$poster.mp4").takeIf(File::isFile)?.also { it.setLastModified(System.currentTimeMillis()) }

    /** Null when the clip cannot be had now. Blocking. */
    fun download(context: Context, eventId: String, poster: String, clip: RemoteClip, token: String): File? {
        cached(context, poster)?.let { return it }
        val directory = directory(context).apply { mkdirs() }
        val partial = File.createTempFile("download", ".part", directory)
        val request = PhotoBackup.connection("$eventId/$poster/clip/${clip.digest}", token)
        return try {
            if (request.responseCode != 200) return null
            request.inputStream.use { input ->
                partial.outputStream().use { output ->
                    val buffer = ByteArray(64 * 1024)
                    var total = 0L
                    while (true) {
                        val count = input.read(buffer)
                        if (count < 0) break
                        total += count
                        if (total > CLIP_MAX_BYTES) throw IOException("clip too large")
                        output.write(buffer, 0, count)
                    }
                }
            }
            val file = File(directory, "$poster.mp4")
            if (sha256(partial) != clip.digest || !partial.renameTo(file)) return null
            val files = directory.listFiles { candidate -> candidate.name.endsWith(".mp4") }.orEmpty().toList()
            cacheEvictions(files, CLIP_CACHE_BYTES, file, File::length, File::lastModified).forEach { it.delete() }
            file
        } catch (_: IOException) {
            null
        } finally {
            request.disconnect()
            partial.delete()
        }
    }

    /** Null when the frame cannot be had now. Blocking. */
    fun frame(eventId: String, poster: String, frame: RemoteFrame, token: String): Bitmap? = runCatching {
        val request = PhotoBackup.connection("$eventId/$poster/frames/${frame.positionMs}/${frame.digest}", token)
        try {
            if (request.responseCode != 200) null else request.inputStream.use { BitmapFactory.decodeStream(it) }
        } finally { request.disconnect() }
    }.getOrNull()
}
