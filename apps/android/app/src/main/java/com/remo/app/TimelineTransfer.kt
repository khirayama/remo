package com.remo.app

import android.util.JsonReader
import android.util.JsonToken
import android.util.MalformedJsonException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import org.json.JSONArray
import org.json.JSONObject
import java.io.EOFException
import java.io.InputStream
import java.text.ParsePosition
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone
import kotlin.math.abs

private const val TIMELINE_SCHEMA_VERSION = 1
private val NOT_REMO_JSON: String get() = tr("RemoのJSONファイルではありません")
private val UNSUPPORTED_VERSION: String get() = tr("RemoのJSONバージョンが対応していません")
private const val IMPORT_BATCH = 2_000

/** Everything a Remo JSON document carries. */
data class TimelineArchive(
    val entries: List<LogEntry>,
    val places: List<NamedPlace> = emptyList(),
    val corrections: List<TimelineCorrection> = emptyList(),
)

internal data class ImportedTimeline(val count: Int, val latestAt: Long?)

/**
 * Stores a Remo timeline export from any client, including its named places and
 * corrections. Read record by record, so a document of any length fits in memory.
 */
internal suspend fun importTimeline(store: LogStore, importedAt: Long = System.currentTimeMillis(), open: () -> InputStream): ImportedTimeline {
    // Read to its end first: a damaged document must not leave half of its records here.
    open().use { input -> TimelineArchiveReader(input, importedAt).entries().forEach { currentCoroutineContext().ensureActive() } }
    return open().use { input ->
        val reader = TimelineArchiveReader(input, importedAt)
        var count = 0
        var latestAt: Long? = null
        for (batch in reader.entries().chunked(IMPORT_BATCH)) {
            store.importAll(batch)
            count += batch.size
            latestAt = maxOf(latestAt ?: Long.MIN_VALUE, batch.maxOf(LogEntry::startedAt))
        }
        store.importPlaces(reader.places)
        store.importCorrections(reader.corrections)
        ImportedTimeline(count, latestAt)
    }
}

/** Reads one Remo JSON document. Invalid records are skipped. */
internal class TimelineArchiveReader(private val input: InputStream, private val importedAt: Long) {
    /** Complete once [entries] has been read to its end. */
    val places = mutableListOf<NamedPlace>()
    val corrections = mutableListOf<TimelineCorrection>()

    /** Can be iterated once. Fails with a message for the user when the document is not a Remo export. */
    fun entries(): Sequence<LogEntry> = sequence {
        var hasVersion = false
        var hasEvents = false
        var read = 0
        var decoded = 0
        try {
            val reader = JsonReader(input.bufferedReader())
            reader.beginObject()
            while (reader.hasNext()) {
                when (reader.nextName()) {
                    "schemaVersion" -> {
                        if ((readValue(reader) as? Number)?.toInt() != TIMELINE_SCHEMA_VERSION) throw IllegalArgumentException(UNSUPPORTED_VERSION)
                        hasVersion = true
                    }
                    "events" -> {
                        hasEvents = true
                        reader.beginArray()
                        while (reader.hasNext()) {
                            read += 1
                            decodeTimelineEvent(readValue(reader) as? JSONObject, importedAt)?.let { decoded += 1; yield(it) }
                        }
                        reader.endArray()
                    }
                    "places" -> forEachObject(reader) { value -> decodeTimelinePlace(value, importedAt)?.let(places::add) }
                    "corrections" -> forEachObject(reader) { value -> decodeTimelineCorrection(value)?.let(corrections::add) }
                    else -> reader.skipValue()
                }
            }
            reader.endObject()
        } catch (_: MalformedJsonException) {
            throw IllegalArgumentException(NOT_REMO_JSON)
        } catch (_: EOFException) {
            throw IllegalArgumentException(NOT_REMO_JSON)
        } catch (_: IllegalStateException) {
            // Another kind of value than the one expected here.
            throw IllegalArgumentException(NOT_REMO_JSON)
        }
        if (!hasVersion) throw IllegalArgumentException(UNSUPPORTED_VERSION)
        if (!hasEvents) throw IllegalArgumentException(NOT_REMO_JSON)
        if (read > 0 && decoded == 0) throw IllegalArgumentException(tr("読み込めるタイムライン記録がありません"))
    }

    private inline fun forEachObject(reader: JsonReader, use: (JSONObject?) -> Unit) {
        if (reader.peek() != JsonToken.BEGIN_ARRAY) return reader.skipValue()
        reader.beginArray()
        while (reader.hasNext()) use(readValue(reader) as? JSONObject)
        reader.endArray()
    }

    private fun readValue(reader: JsonReader): Any = when (reader.peek()) {
        JsonToken.BEGIN_OBJECT -> JSONObject().also { value ->
            reader.beginObject()
            while (reader.hasNext()) value.put(reader.nextName(), readValue(reader))
            reader.endObject()
        }
        JsonToken.BEGIN_ARRAY -> JSONArray().also { value ->
            reader.beginArray()
            while (reader.hasNext()) value.put(readValue(reader))
            reader.endArray()
        }
        JsonToken.NUMBER -> reader.nextString().let { text -> text.toLongOrNull() ?: text.toDoubleOrNull()?.takeIf(Double::isFinite) ?: JSONObject.NULL }
        JsonToken.BOOLEAN -> reader.nextBoolean()
        JsonToken.NULL -> { reader.nextNull(); JSONObject.NULL }
        else -> reader.nextString()
    }
}

/** Decodes a document held in memory. */
fun decodeTimelineArchive(payload: String, importedAt: Long = System.currentTimeMillis()): TimelineArchive {
    val reader = TimelineArchiveReader(payload.byteInputStream(), importedAt)
    val entries = reader.entries().sortedByDescending(LogEntry::startedAt).toList()
    return TimelineArchive(entries, reader.places, reader.corrections)
}

/** Decode the records of a Remo timeline export from any client. Invalid records are skipped. */
fun decodeTimelineImport(payload: String, importedAt: Long = System.currentTimeMillis()): List<LogEntry> =
    decodeTimelineArchive(payload, importedAt).entries

private fun decodeTimelineEvent(value: JSONObject?, importedAt: Long): LogEntry? {
    if (value == null) return null
    // The server refuses an id longer than 120 characters; truncating it could
    // merge two records into one, so such a record is skipped instead.
    val id = value.optString("id").trim().takeIf { it.isNotEmpty() && it.length <= 120 } ?: return null
    val startedAt = parseTimelineTimestamp(value.opt("startedAt")) ?: return null
    val updatedAt = parseTimelineTimestamp(value.opt("updatedAt")) ?: startedAt
    val latitude = number(value, "latitude")?.toDouble()
    val longitude = number(value, "longitude")?.toDouble()
    val coordinates = if (hasUsableCoordinates(latitude, longitude)) latitude to longitude else null
    val originalLatitude = number(value, "originalLatitude")?.toDouble()
    val originalLongitude = number(value, "originalLongitude")?.toDouble()
    val originalCoordinates = if (hasUsableCoordinates(originalLatitude, originalLongitude)) originalLatitude to originalLongitude else null
    val source = eventSource(value.optString("source"))
    val mediaType = mediaType(value.optString("mediaType")) ?: if (source == EventSource.PHOTO) MediaType.PHOTO else null
    val photoCount = number(value, "photoCount")?.toInt()?.coerceAtLeast(0) ?: 0
    val accuracyMeters = number(value, "accuracyMeters")?.toDouble()?.takeIf { it.isFinite() && it in 0.0..1_000_000.0 }

    return LogEntry(
        id = id,
        startedAt = startedAt,
        latitude = coordinates?.first,
        longitude = coordinates?.second,
        originalLatitude = originalCoordinates?.first,
        originalLongitude = originalCoordinates?.second,
        locationSource = photoLocationSource(value.optString("locationSource")),
        photoLocationAutoPlacementDisabled = value.optBoolean("photoLocationAutoPlacementDisabled", false),
        accuracyMeters = accuracyMeters,
        mediaType = mediaType,
        photoCount = photoCount,
        source = source,
        // Imported records must be treated as new local changes so they are
        // uploaded even when the export came from another account/device.
        updatedAt = maxOf(importedAt, updatedAt),
        deviceStartedAt = parseTimelineTimestamp(value.opt("deviceStartedAt")),
    )
}

private fun parseTimelineTimestamp(value: Any?): Long? = when (value) {
    is Number -> value.toDouble().takeIf { it.isFinite() }?.let { numeric ->
        val milliseconds = if (abs(numeric) < 10_000_000_000.0) numeric * 1_000.0 else numeric
        milliseconds.toLong()
    }
    is String -> parseIsoTimestamp(value)
    else -> null
}

/** Kept per thread: a long import parses three timestamps per record. */
private val isoFormats = object : ThreadLocal<List<SimpleDateFormat>>() {
    override fun initialValue() = listOf(
        "yyyy-MM-dd'T'HH:mm:ss.SSSXXX",
        "yyyy-MM-dd'T'HH:mm:ssXXX",
        "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",
        "yyyy-MM-dd'T'HH:mm:ss'Z'",
    ).map { pattern -> SimpleDateFormat(pattern, Locale.US).apply { isLenient = false; timeZone = TimeZone.getTimeZone("UTC") } }
}

private fun parseIsoTimestamp(value: String): Long? {
    val text = value.trim()
    if (text.isEmpty()) return null
    return checkNotNull(isoFormats.get()).firstNotNullOfOrNull { formatter ->
        val position = ParsePosition(0)
        formatter.parse(text, position)?.takeIf { position.index == text.length }?.time
    }
}

private fun decodeTimelinePlace(value: JSONObject?, importedAt: Long): NamedPlace? {
    if (value == null) return null
    val id = value.optString("id").trim().takeIf { it.isNotEmpty() } ?: return null
    val latitude = number(value, "latitude")?.toDouble() ?: return null
    val longitude = number(value, "longitude")?.toDouble() ?: return null
    if (!hasUsableCoordinates(latitude, longitude)) return null
    val radius = number(value, "radiusMeters")?.toDouble()?.takeIf(Double::isFinite)?.coerceIn(MIN_PLACE_RADIUS_METERS, MAX_PLACE_RADIUS_METERS)
    val anchors = value.optJSONArray("anchors")?.let { array ->
        (0 until array.length()).mapNotNull { index ->
            val anchor = array.optJSONObject(index) ?: return@mapNotNull null
            val anchorLatitude = number(anchor, "latitude")?.toDouble() ?: return@mapNotNull null
            val anchorLongitude = number(anchor, "longitude")?.toDouble() ?: return@mapNotNull null
            if (!hasUsableCoordinates(anchorLatitude, anchorLongitude)) return@mapNotNull null
            val anchorRadius = number(anchor, "radiusMeters")?.toDouble()?.takeIf(Double::isFinite) ?: DEFAULT_PLACE_RADIUS_METERS
            PlaceAnchor(anchorLatitude, anchorLongitude, anchorRadius.coerceIn(MIN_PLACE_RADIUS_METERS, MAX_PLACE_RADIUS_METERS))
        }
    }.orEmpty().take(MAX_PLACE_ANCHORS)
    return NamedPlace(
        id = id,
        name = value.optString("name"),
        latitude = latitude,
        longitude = longitude,
        updatedAt = parseTimelineTimestamp(value.opt("updatedAt")) ?: importedAt,
        deleted = value.optBoolean("deleted", false),
        radiusMeters = radius,
        anchors = anchors,
        mergedInto = value.optString("mergedInto").takeIf(String::isNotBlank),
    )
}

private fun decodeTimelineCorrection(value: JSONObject?): TimelineCorrection? {
    if (value == null) return null
    val id = value.optString("id").trim().takeIf { it.isNotEmpty() } ?: return null
    val kind = timelineCorrectionKind(value.optString("kind")) ?: return null
    val startedAt = parseTimelineTimestamp(value.opt("startedAt")) ?: return null
    val parsedEnd = parseTimelineTimestamp(value.opt("endedAt")) ?: return null
    if (value.optBoolean("deleted", false)) return null
    val endedAt = parsedEnd.coerceIn(startedAt, startedAt + MAX_CORRECTION_SPAN_MS)
    return TimelineCorrection(
        id = id,
        kind = kind,
        startedAt = startedAt,
        endedAt = endedAt,
        createdAt = parseTimelineTimestamp(value.opt("createdAt")) ?: startedAt,
        source = correctionSource(value.optString("source")),
    )
}

private fun number(value: JSONObject, name: String): Number? = value.opt(name).let { it as? Number }
