package com.remo.app

import android.content.Context
import android.util.AtomicFile
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.TimeZone

/**
 * The stay index as one JSON string in the app's files directory. Writes go
 * through [AtomicFile], so a crash mid-write leaves the previous index; a
 * missing or unreadable file only means every past day is recomputed.
 */
internal object StayIndexStorage {
    private const val FILE_NAME = "stay-index.json"

    private fun file(context: Context) = AtomicFile(File(context.filesDir, FILE_NAME))

    fun load(context: Context, timeZone: String): StayIndexCache =
        runCatching { decode(String(file(context).readFully(), Charsets.UTF_8)) }.getOrNull().usableFor(timeZone)

    /** False when the index could not be written; the previous one is still there. */
    fun save(context: Context, cache: StayIndexCache): Boolean {
        val file = file(context)
        val output = runCatching { file.startWrite() }.getOrNull() ?: return false
        return runCatching {
            output.write(encode(cache).toByteArray(Charsets.UTF_8))
            file.finishWrite(output)
        }.onFailure { file.failWrite(output) }.isSuccess
    }

    fun delete(context: Context) {
        file(context).delete()
    }

    private fun encode(cache: StayIndexCache): String {
        val days = JSONObject()
        cache.days.forEach { (day, stays) ->
            days.put(day, JSONArray().apply {
                stays.forEach { stay ->
                    put(JSONObject()
                        .put("id", stay.id)
                        .put("latitude", stay.latitude)
                        .put("longitude", stay.longitude)
                        .put("startedAt", stay.startedAt)
                        .put("endedAt", stay.endedAt)
                        .put("durationMs", stay.durationMs))
                }
            })
        }
        return JSONObject().put("version", cache.version).put("timeZone", cache.timeZone).put("complete", cache.complete).put("days", days).toString()
    }

    private fun decode(value: String): StayIndexCache {
        val json = JSONObject(value)
        // A cache from another layout is discarded by `usableFor`; do not parse its days.
        if (json.getInt("version") != STAY_INDEX_VERSION) return StayIndexCache(json.getInt("version"), json.getString("timeZone"))
        val days = json.getJSONObject("days")
        val decoded = mutableMapOf<String, List<StaySummary>>()
        days.keys().forEach { day ->
            val stays = days.getJSONArray(day)
            decoded[day] = (0 until stays.length()).map { index ->
                val stay = stays.getJSONObject(index)
                StaySummary(
                    id = stay.getString("id"),
                    latitude = stay.getDouble("latitude"),
                    longitude = stay.getDouble("longitude"),
                    startedAt = stay.getLong("startedAt"),
                    endedAt = stay.getLong("endedAt"),
                    durationMs = stay.getLong("durationMs"),
                )
            }
        }
        return StayIndexCache(json.getInt("version"), json.getString("timeZone"), json.optBoolean("complete", false), decoded)
    }
}

internal data class StayIndexProgress(val done: Int, val total: Int)

internal data class StayIndexState(val stays: List<StaySummary>? = null, val progress: StayIndexProgress? = null, val error: Boolean = false)

/** Continuous capture changes today's records every few seconds; batch those updates. */
private const val STAY_INDEX_DEBOUNCE_MS = 1_000L

/**
 * Every stay across all days. Past days come from the device-local cache; the
 * store records which days had a record written or removed, and only those are
 * detected again. Today is always fresh.
 */
@Composable
internal fun rememberStayIndex(context: Context, store: LogStore): StayIndexState {
    var state by remember { mutableStateOf(StayIndexState()) }
    val holder = remember { StayIndexHolder() }
    LaunchedEffect(store.revision, store.generation) {
        // Clear-all and account replacement bump the generation and delete the
        // stored index. Drop the in-memory copy too, or the すべて view keeps
        // showing the removed records' stays.
        if (holder.generation != store.generation) {
            holder.generation = store.generation
            holder.cache = null
        }
        if (holder.cache != null) delay(STAY_INDEX_DEBOUNCE_MS)
        try {
            // A superseded update may still be finishing a day; it stops before the next one.
            holder.mutex.withLock {
                // Re-check: an earlier update may have filled the holder while
                // this one waited for the lock.
                if (holder.generation != store.generation) {
                    holder.generation = store.generation
                    holder.cache = null
                }
                val generation = store.generation
                val stays = withContext(Dispatchers.Default) {
                    val timeZone = TimeZone.getDefault().id
                    val cache = holder.cache?.takeIf { it.timeZone == timeZone }
                        ?: StayIndexStorage.load(context, timeZone).also { holder.cache = it }
                    val today = dayKey(System.currentTimeMillis())
                    val dirty = store.dirtyDays()
                    // Places are left out of the cache; the views match them when shown.
                    val corrections = store.corrections()
                    // The first pass covers every recorded day; an interrupted pass
                    // continues with the days it has not reached.
                    val days = if (cache.complete) dirty.map(DirtyDay::day)
                        else store.recordedDays().filter { it !in cache.days } + dirty.map(DirtyDay::day)
                    val tokens = dirty.associateBy(DirtyDay::day)
                    var unsaved = 0
                    val finished = mutableListOf<DirtyDay>()
                    // A day stays marked until its stays are on disk.
                    suspend fun save() {
                        if (StayIndexStorage.save(context, cache)) store.clearDirtyDays(finished)
                    }
                    try {
                        val result = refreshStayIndex(
                            cache, days, today,
                            loadDay = { day -> store.entriesOfDay(day) },
                            onDay = { day ->
                                tokens[day]?.let(finished::add)
                                unsaved += 1
                            },
                            onProgress = { done, total -> withContext(Dispatchers.Main) {
                                if (store.generation == generation) state = state.copy(progress = StayIndexProgress(done, total))
                            } },
                            corrections = corrections,
                        )
                        // A clear that landed during the pass must not be undone
                        // by writing the old days back.
                        if (store.generation == generation) {
                            if (!cache.complete) cache.complete = true
                            if (result.changed || unsaved > 0) save()
                        }
                    } catch (cancelled: kotlinx.coroutines.CancellationException) {
                        // Keep the days that were finished before the update was superseded.
                        if (unsaved > 0 && store.generation == generation) withContext(NonCancellable) { save() }
                        throw cancelled
                    }
                    // Today (and any record dated later) is detected on every update.
                    val openDays = (listOf(today) + dirty.map(DirtyDay::day).filter { it > today }).distinct()
                    allStays(cache, openDays.flatMap { day -> detectDayStays(store.entriesOfDay(day), corrections) })
                }
                if (store.generation == generation) state = StayIndexState(stays)
            }
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // A database that cannot be read must not take the app down; the
            // sheet says the stays could not be worked out.
            state = state.copy(progress = null, error = true)
        }
    }
    return state
}

private class StayIndexHolder {
    val mutex = Mutex()
    var cache: StayIndexCache? = null
    /** The store generation the cache was built from; a clear drops it. */
    var generation: Long = 0
}
