package com.remo.app

import com.google.android.gms.maps.model.LatLng
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.sqrt
import java.util.PriorityQueue

const val PHOTO_CLUSTER_RADIUS_METERS = 50.0
const val PHOTO_LOCATION_SUGGESTION_WINDOW_MS = 15 * 60 * 1000L
private const val MAX_DISPLAY_ACCURACY_METERS = 100.0

data class PhotoCluster(
    val id: String,
    val latitude: Double,
    val longitude: Double,
    val entries: List<LogEntry>,
) {
    val photoCount: Int get() = entries.filter { it.mediaType != MediaType.VIDEO }.sumOf { it.photoCount }
    val videoCount: Int get() = entries.filter { it.mediaType == MediaType.VIDEO }.sumOf { it.photoCount }
}

/** [startOpacity] and [opacity] are the line's opacity at [from] and [to]. [endedAt] is when [to] was recorded. */
data class RouteSegment(
    val from: LatLng,
    val to: LatLng,
    val gapMs: Long,
    val opacity: Float,
    val startOpacity: Float = opacity,
    val endedAt: Long = 0L,
)

data class RawRouteSegment(
    val from: LatLng,
    val to: LatLng,
)

data class StayCluster(
    val id: String,
    val coordinate: LatLng,
    val startedAt: Long,
    val endedAt: Long,
    val durationMs: Long,
    val entries: List<CorrectedLocation>,
    /** The named place the stay matched, when places were given. */
    val placeId: String? = null,
    /** Whether a correction made or reshaped this stay. */
    val corrected: Boolean = false,
)

data class StayPlace(
    val id: String,
    val coordinate: LatLng,
    val visits: List<StayCluster>,
    /** The named place the stays matched, when they matched one. */
    val placeId: String? = null,
) {
    val visitCount: Int get() = visits.size
    val totalDurationMs: Long get() = visits.sumOf(StayCluster::durationMs)
}

enum class TimelineActivityKind { STAY, MOVEMENT }

data class TimelineActivity(
    val id: String,
    val kind: TimelineActivityKind,
    val startedAt: Long,
    val endedAt: Long,
    val durationMs: Long,
    val photos: List<LogEntry> = emptyList(),
    val coordinate: LatLng? = null,
    val from: LatLng? = null,
    val to: LatLng? = null,
    val path: List<LatLng> = emptyList(),
    val distanceMeters: Double? = null,
    val entries: List<CorrectedLocation> = emptyList(),
    /** Time inside a movement during which nothing was recorded. */
    val untrackedMs: Long = 0L,
    /** The named place the stay matched, when places were given. */
    val placeId: String? = null,
    /** Whether a correction made or reshaped this stay. */
    val corrected: Boolean = false,
) {
    /** Whether a movement is a hole in the record rather than a recorded trip. */
    val isMostlyUntracked: Boolean get() = untrackedMs > 0L && untrackedMs * 2 >= durationMs
}

data class CorrectedLocation(
    val entry: LogEntry,
    val latitude: Double,
    val longitude: Double,
    val corrected: Boolean,
)

data class PhotoLocationSuggestion(
    val latitude: Double,
    val longitude: Double,
    val timeDistanceMs: Long,
    val distanceFromOriginalMeters: Double?,
    val previousId: String?,
    val nextId: String?,
)

/** One point of a named place: stays within its radius belong to the place. */
data class PlaceAnchor(
    val latitude: Double,
    val longitude: Double,
    val radiusMeters: Double,
)

enum class TimelineCorrectionKind(val wireValue: String) {
    EXCLUDE("exclude"),
    JOIN_STAY("join_stay"),
    NOT_STAY("not_stay"),
}

fun timelineCorrectionKind(value: String?): TimelineCorrectionKind? =
    TimelineCorrectionKind.entries.firstOrNull { it.wireValue == value }

enum class CorrectionSource(val wireValue: String) {
    APP("app"),
    MCP("mcp"),
}

fun correctionSource(value: String?): CorrectionSource = when (value) {
    CorrectionSource.MCP.wireValue -> CorrectionSource.MCP
    else -> CorrectionSource.APP
}

/**
 * A correction the user (or an AI tool on their behalf) laid over the records.
 * It never changes a record. Times are milliseconds, both ends included:
 * [TimelineCorrectionKind.EXCLUDE] ignores the location samples in the range,
 * [TimelineCorrectionKind.JOIN_STAY] makes the range one stay,
 * [TimelineCorrectionKind.NOT_STAY] turns the stays in it into movement.
 * Corrections are applied oldest first ([createdAt]), so a newer one wins where
 * they overlap. Only [deleted] ever changes after a correction is created.
 */
data class TimelineCorrection(
    val id: String,
    val kind: TimelineCorrectionKind,
    val startedAt: Long,
    val endedAt: Long,
    val createdAt: Long,
    val source: CorrectionSource = CorrectionSource.APP,
    val deleted: Boolean = false,
)

/** What the user laid over the records of a day. */
data class TimelineAdjustments(
    val corrections: List<TimelineCorrection> = emptyList(),
    /** Stays at a named place take the coordinate of the anchor they matched. */
    val places: List<NamedPlace> = emptyList(),
)

/** A run of fixes that left the route and came back, offered to be excluded. */
data class OutlierCandidate(
    /** Milliseconds, both ends included: an `exclude` correction for this range removes the run. */
    val startedAt: Long,
    val endedAt: Long,
    val eventIds: List<String>,
    /** The fix of the run farthest from the route. */
    val latitude: Double,
    val longitude: Double,
    /** How far that fix lies from the nearer of the fixes around the run. */
    val distanceMeters: Double,
)

private const val MAX_CORRECTION_GAP_MS = 15 * 60 * 1000L
private const val MAX_REASONABLE_SPEED_MPS = 80.0
private const val MIN_SPIKE_DISTANCE_METERS = 250.0
private const val LOCAL_OUTLIER_WINDOW = 2
private const val LOCAL_NEIGHBOR_RADIUS_METERS = 100.0
private const val MIN_LOCAL_SPIKE_DISTANCE_METERS = 35.0
private const val MAX_SPIKE_RUN_SAMPLES = 2
// While moving, a stale fix can snap back to where the device was a moment
// ago. Such a fix lies far off the line between its neighbors.
private const val MOVING_SPIKE_MAX_SPAN_MS = 2 * 60 * 1000L
private const val MIN_MOVING_SPIKE_DISTANCE_METERS = 200.0
// A coarse fix (cell tower / Wi-Fi) between two clearly better fixes adds
// nothing but error: its position is taken from the better fixes around it.
private const val COARSE_FIX_MIN_ACCURACY_METERS = 50.0
private const val COARSE_FIX_NEIGHBOR_WINDOW_MS = 45 * 1000L
// Positioning can flip to a second source that reports a place the device
// left a moment ago, with a confident accuracy. The jump there is far faster
// than the device was actually travelling.
private const val MIN_SPEED_SPIKE_DISTANCE_METERS = 60.0
private const val SPEED_SPIKE_RATIO = 3.0
private const val SPEED_SPIKE_MARGIN_MPS = 3.0
// On foot the same flip lands only a few dozen meters away, every half minute
// or so: one fix behind the fix before it or beyond the fix after it, where
// walking on would not have taken the device. Coarse fixes are left to the
// rules above; indoors they are often the correct ones.
private const val WALKING_SPIKE_MAX_SPEED_MPS = 3.0
private const val MIN_WALKING_SPIKE_DISTANCE_METERS = 30.0
private const val WALKING_SPIKE_RATIO = 2.0
private const val WALKING_SPIKE_MARGIN_MPS = 1.5
// Walks are drawn through the weighted average of five fixes. Ten seconds
// apart, the fixes of seven recorded walks turned by more than 60 degrees at a
// quarter to half of them and made the line 17 to 43% longer than its average.
private const val WALK_SMOOTHING_REACH = 2
private const val WALK_SMOOTHING_MAX_GAP_MS = 30 * 1000L
private const val WALK_SMOOTHING_MAX_SPEED_MPS = 3.0
private const val WALK_SMOOTHING_MIN_ACCURACY_METERS = 5.0
private const val WALK_SMOOTHING_DEFAULT_ACCURACY_METERS = 20.0
const val STAY_CLUSTER_RADIUS_METERS = 80.0
// Keep detection strict, but tolerate building/station-sized GPS drift when
// grouping separate visits into a recurring place.
const val STAY_PLACE_RADIUS_METERS = 100.0
private const val MAX_STAY_GAP_MS = 15 * 60 * 1000L
private const val MIN_STAY_SAMPLES = 3
private const val MIN_STAY_DURATION_MS = 5 * 60 * 1000L
// Stationary capture can stop delivering samples for a long time (iOS only
// reports after 50m of movement). A gap that ends where it started is a stay.
private const val MAX_STAY_BRIDGE_GAP_MS = 12 * 60 * 60 * 1000L
// Any brief departure that returns to the same place is treated as GPS noise.
private const val MAX_STAY_EXCURSION_MS = 3 * 60 * 1000L
// Longer interruptions are kept inside the stay while they stay nearby.
private const val STAY_DRIFT_RADIUS_METERS = 200.0
// Indoor positioning often flips between two fixes a couple hundred meters
// apart (Wi-Fi vs. GPS). Neighboring stays without a real trip between them
// are one stay; the fixes are not precise enough to tell them apart.
private const val STAY_MERGE_RADIUS_METERS = 200.0
private const val STAY_MERGE_DRIFT_RADIUS_METERS = 300.0
// Between neighboring stays, a few far fixes among nearby ones are noise; a
// real trip spends most of its samples away.
private const val STAY_MERGE_MAX_FAR_SHARE = 0.3
// A stay's coordinate is where its samples are densest, so a minority of
// flipped fixes does not pull it between two places.
private const val STAY_CENTER_RADIUS_METERS = 50.0
private const val STAY_CENTER_CANDIDATES = 64
// A walk that turns around within the cluster radius is not a stay: 30m or
// more of headway (the fixes' own error at least) over 45 seconds to 2 minutes,
// in 70% of the fixes. In 85 recorded stays the share reached 65% once and
// stayed under 55% otherwise; the two walks taken for stays had 78% and 100%.
private const val STAY_HEADWAY_MIN_WINDOW_MS = 45 * 1000L
private const val STAY_HEADWAY_MAX_WINDOW_MS = 2 * 60 * 1000L
private const val STAY_HEADWAY_METERS = 30.0
private const val STAY_HEADWAY_MAX_SHARE = 0.7
private const val STAY_HEADWAY_MIN_WINDOWS = 8
// A "stay" whose own samples keep landing back at the neighboring stay never
// really left it: the device was flipping between fixes.
private const val STAY_FLIP_RADIUS_METERS = 500.0
private const val STAY_FLIP_SHARE = 0.2
// The noise rules above exist for indoor fixes. A run of confident fixes
// that stays away from the place is the device actually leaving it.
private const val DEPARTURE_MAX_ACCURACY_METERS = 30.0
private const val DEPARTURE_MIN_SAMPLES = 6
private const val DEPARTURE_MIN_DURATION_MS = 2 * 60 * 1000L
// The detector takes in samples as far as its radius, so a stay would begin
// while the device is still walking up to the place and end after it left.
// Samples at either edge that are away from the final coordinate are movement.
private const val STAY_EDGE_RADIUS_METERS = 50.0
private const val MAX_STAY_EDGE_TRIM_MS = 3 * 60 * 1000L
// A movement with no sample for this long was not recorded during that time.
const val UNTRACKED_GAP_MS = 10 * 60 * 1000L
// Revisit history only analyzes days that came near the place.
private const val STAY_HISTORY_SEARCH_RADIUS_METERS = 1000.0

const val DEFAULT_PLACE_RADIUS_METERS = STAY_PLACE_RADIUS_METERS
const val MIN_PLACE_RADIUS_METERS = 25.0
const val MAX_PLACE_RADIUS_METERS = 500.0
const val MAX_PLACE_ANCHORS = 20
/** The longest range one correction can cover. */
const val MAX_CORRECTION_SPAN_MS = 24 * 60 * 60 * 1000L

// The automatic rules smooth spikes of one or two fixes. A longer run of fixes
// that jumps far away and straight back, faster than any trip, is left on the
// route; it is offered to the user (and AI tools) to exclude.
private const val OUTLIER_MAX_RUN = 5
private const val OUTLIER_MIN_DISTANCE_METERS = 300.0
private const val OUTLIER_MIN_SPEED_MPS = 30.0
private const val OUTLIER_MAX_NEIGHBOR_GAP_MS = 5 * 60 * 1000L
private const val OUTLIER_MAX_RETURN_SHARE = 0.5

private fun distanceMeters(from: LogEntry, to: LogEntry): Double {
    val fromCoordinate = coordinatePair(from.latitude, from.longitude) ?: return Double.POSITIVE_INFINITY
    val toCoordinate = coordinatePair(to.latitude, to.longitude) ?: return Double.POSITIVE_INFINITY
    return distanceMeters(LatLng(fromCoordinate.first, fromCoordinate.second), LatLng(toCoordinate.first, toCoordinate.second))
}

internal fun distanceMeters(from: LatLng, to: LatLng): Double {
    val earthRadius = 6_371_000.0
    val latitudeDelta = Math.toRadians(to.latitude - from.latitude)
    val longitudeDelta = Math.toRadians(to.longitude - from.longitude)
    val fromLatitude = Math.toRadians(from.latitude)
    val toLatitude = Math.toRadians(to.latitude)
    val value = sin(latitudeDelta / 2) * sin(latitudeDelta / 2) + sin(longitudeDelta / 2) * sin(longitudeDelta / 2) * cos(fromLatitude) * cos(toLatitude)
    return earthRadius * 2 * atan2(sqrt(value), sqrt(1 - value))
}

/** Maintains the same upper-median semantics as values.sorted()[size / 2]. */
internal class UpperMedianAccumulator {
    private val lower = PriorityQueue<Double>(compareByDescending { it })
    private val upper = PriorityQueue<Double>()

    fun add(value: Double) {
        if (upper.isEmpty() || value >= upper.peek()!!) upper += value else lower += value
        while (upper.size < lower.size) upper += lower.remove()
        while (upper.size > lower.size + 1) lower += upper.remove()
    }

    fun median(): Double = requireNotNull(upper.peek())
}

private fun median(values: List<Double>): Double = values.sorted()[values.size / 2]

private fun stableLocalAnchor(logs: List<LogEntry>, start: Int, end: Int, position: (Int) -> LatLng): LatLng? {
    if (start < LOCAL_OUTLIER_WINDOW || end + LOCAL_OUTLIER_WINDOW >= logs.size) return null
    val window = logs.subList(start - LOCAL_OUTLIER_WINDOW, end + LOCAL_OUTLIER_WINDOW + 1)
    if (!window.zipWithNext().all { (previous, next) -> next.startedAt - previous.startedAt > 0L && next.startedAt - previous.startedAt <= MAX_CORRECTION_GAP_MS }) return null
    // Neighbors that are spikes themselves count where they were corrected to.
    val anchors = ((start - LOCAL_OUTLIER_WINDOW until start) + (end + 1..end + LOCAL_OUTLIER_WINDOW)).map(position)
    val anchor = LatLng(median(anchors.map { it.latitude }), median(anchors.map { it.longitude }))
    return anchor.takeIf { candidate -> anchors.all { distanceMeters(it, candidate) <= LOCAL_NEIGHBOR_RADIUS_METERS } }
}

private fun spikeThreshold(entry: LogEntry): Double = max(MIN_LOCAL_SPIKE_DISTANCE_METERS, (entry.accuracyMeters ?: 0.0) * 2)

fun locationLogs(logs: List<LogEntry>): List<LogEntry> = logs
    .filter { it.source == EventSource.LOCATION && hasUsableCoordinates(it.latitude, it.longitude) }
    .sortedBy { it.startedAt }

fun positionLogs(logs: List<LogEntry>): List<LogEntry> = logs
    .filter { (it.source == EventSource.LOCATION || it.source == EventSource.PHOTO) && hasUsableCoordinates(it.latitude, it.longitude) }
    .sortedBy { it.startedAt }

fun displayLocationLogs(logs: List<LogEntry>): List<LogEntry> = locationLogs(logs)
    .filter { it.accuracyMeters == null || it.accuracyMeters <= MAX_DISPLAY_ACCURACY_METERS }

fun suggestPhotoLocation(entry: LogEntry, logs: List<LogEntry>): PhotoLocationSuggestion? {
    if (entry.source != EventSource.PHOTO) return null
    return suggestPhotoLocationFromLocations(entry, correctedLocationLogs(logs))
}

private fun suggestPhotoLocationFromLocations(entry: LogEntry, locations: List<CorrectedLocation>): PhotoLocationSuggestion? {
    if (locations.isEmpty()) return null
    // correctedLocationLogs is chronologically sorted. A binary search avoids
    // scanning all location samples for every photo in a large library.
    var low = 0
    var high = locations.size
    while (low < high) {
        val middle = (low + high) ushr 1
        if (locations[middle].entry.startedAt < entry.startedAt) low = middle + 1 else high = middle
    }
    val nextIndex = low
    val previous = when {
        nextIndex == 0 -> null
        else -> locations[nextIndex - 1]
    }
    val next = locations.getOrNull(nextIndex)
    val previousDistance = previous?.let { entry.startedAt - it.entry.startedAt } ?: Long.MAX_VALUE
    val nextDistance = next?.let { it.entry.startedAt - entry.startedAt } ?: Long.MAX_VALUE
    if (previousDistance > PHOTO_LOCATION_SUGGESTION_WINDOW_MS && nextDistance > PHOTO_LOCATION_SUGGESTION_WINDOW_MS) return null

    val latitude: Double
    val longitude: Double
    val timeDistanceMs: Long
    if (previous != null && next != null && previous.entry.id != next.entry.id
        && previousDistance <= PHOTO_LOCATION_SUGGESTION_WINDOW_MS
        && nextDistance <= PHOTO_LOCATION_SUGGESTION_WINDOW_MS) {
        val totalGap = next.entry.startedAt - previous.entry.startedAt
        val ratio = if (totalGap > 0) previousDistance.toDouble() / totalGap else 0.0
        latitude = previous.latitude + (next.latitude - previous.latitude) * ratio
        longitude = previous.longitude + (next.longitude - previous.longitude) * ratio
        timeDistanceMs = minOf(previousDistance, nextDistance)
    } else {
        val nearest = if (previousDistance <= nextDistance) previous else next
        if (nearest == null) return null
        latitude = nearest.latitude
        longitude = nearest.longitude
        timeDistanceMs = minOf(previousDistance, nextDistance)
    }
    val original = coordinatePair(entry.originalLatitude, entry.originalLongitude)
        ?: coordinatePair(entry.latitude, entry.longitude)
    val distanceFromOriginalMeters = original?.let { distanceMeters(LatLng(it.first, it.second), LatLng(latitude, longitude)) }
    return PhotoLocationSuggestion(latitude, longitude, timeDistanceMs, distanceFromOriginalMeters, previous?.entry?.id, next?.entry?.id)
}

private fun displayPositionLogs(logs: List<LogEntry>): List<LogEntry> = positionLogs(logs)
    .filter { it.accuracyMeters == null || it.accuracyMeters <= MAX_DISPLAY_ACCURACY_METERS }

private fun accuracyMeters(entry: LogEntry): Double = max(entry.accuracyMeters ?: 30.0, 10.0)

fun isLikelyLocationOutlier(previous: LogEntry, current: LogEntry, next: LogEntry): Boolean {
    val previousGap = current.startedAt - previous.startedAt
    val nextGap = next.startedAt - current.startedAt
    if (previousGap <= 0L || nextGap <= 0L || previousGap > MAX_CORRECTION_GAP_MS || nextGap > MAX_CORRECTION_GAP_MS) return false

    val distanceToPrevious = distanceMeters(previous, current)
    val distanceToNext = distanceMeters(current, next)
    val distanceBetweenNeighbors = distanceMeters(previous, next)
    val neighborAccuracy = max(accuracyMeters(previous), accuracyMeters(next))
    if (distanceBetweenNeighbors > max(120.0, neighborAccuracy * 3.0)) return false

    val shortestJump = min(distanceToPrevious, distanceToNext)
    val largeJump = shortestJump >= max(MIN_SPIKE_DISTANCE_METERS, max(accuracyMeters(current) * 4.0, neighborAccuracy * 8.0))
    val highSpeed = distanceToPrevious / (previousGap / 1000.0) > MAX_REASONABLE_SPEED_MPS
        || distanceToNext / (nextGap / 1000.0) > MAX_REASONABLE_SPEED_MPS
    val lowConfidence = current.accuracyMeters != null
        && current.accuracyMeters >= 100.0
        && shortestJump >= max(MIN_SPIKE_DISTANCE_METERS, current.accuracyMeters * 2.0)
    return largeJump || (highSpeed && shortestJump >= MIN_SPIKE_DISTANCE_METERS) || lowConfidence
}

fun correctedPositionLogs(logs: List<LogEntry>): List<CorrectedLocation> {
    val locations = displayPositionLogs(logs)
    val corrections = mutableMapOf<Int, Pair<Double, Double>>()

    // Keep the stricter point-to-point test for very large isolated jumps.
    for (index in 1 until locations.lastIndex) {
        val previous = locations[index - 1]
        val entry = locations[index]
        val next = locations[index + 1]
        if (!isLikelyLocationOutlier(previous, entry, next)) continue
        val ratio = (entry.startedAt - previous.startedAt).toDouble() / (next.startedAt - previous.startedAt).toDouble()
        corrections[index] =
            (previous.latitude!! + (next.latitude!! - previous.latitude) * ratio) to
                (previous.longitude!! + (next.longitude!! - previous.longitude) * ratio)
    }

    fun position(index: Int): LatLng = corrections[index]?.let { LatLng(it.first, it.second) }
        ?: LatLng(locations[index].latitude!!, locations[index].longitude!!)
    fun interpolate(index: Int, before: Int, after: Int): Pair<Double, Double> {
        val from = position(before)
        val to = position(after)
        val ratio = (locations[index].startedAt - locations[before].startedAt).toDouble() / (locations[after].startedAt - locations[before].startedAt).toDouble()
        return (from.latitude + (to.latitude - from.latitude) * ratio) to (from.longitude + (to.longitude - from.longitude) * ratio)
    }

    // Speed spikes: one or two fixes reached at a speed the surrounding path
    // rules out. Runs in order, so each fix is judged from an already cleaned
    // predecessor and a real fix is not blamed for the bad one before it. A
    // single fix is tried first: taking two at once would trust the fix after
    // them, which is the bad one when a real fix sits between two spikes.
    for (start in 1 until locations.size - 1) {
        if (corrections.containsKey(start)) continue
        for (length in 1..MAX_SPIKE_RUN_SAMPLES) {
            val end = start + length - 1
            val next = end + 1
            if (next >= locations.size || (length > 1 && corrections.containsKey(end))) continue
            val previous = start - 1
            val totalGap = locations[next].startedAt - locations[previous].startedAt
            val entryGap = locations[start].startedAt - locations[previous].startedAt
            if (entryGap <= 0L || totalGap <= 0L || totalGap > MOVING_SPIKE_MAX_SPAN_MS) continue
            val bypassSpeed = distanceMeters(position(previous), position(next)) / (totalGap / 1000.0)
            val entrySpeed = distanceMeters(position(previous), LatLng(locations[start].latitude!!, locations[start].longitude!!)) / (entryGap / 1000.0)
            if (entrySpeed < max(bypassSpeed * SPEED_SPIKE_RATIO, bypassSpeed + SPEED_SPIKE_MARGIN_MPS)) continue
            val run = (start..end).toList()
            val interpolated = run.map { interpolate(it, previous, next) }
            val offPath = run.indices.all { offset ->
                val entry = locations[run[offset]]
                val point = interpolated[offset]
                distanceMeters(LatLng(entry.latitude!!, entry.longitude!!), LatLng(point.first, point.second)) >=
                    max(MIN_SPEED_SPIKE_DISTANCE_METERS, (entry.accuracyMeters ?: 0.0) * 2)
            }
            if (!offPath) continue
            run.forEachIndexed { offset, index -> corrections[index] = interpolated[offset] }
            break
        }
    }

    // A bad fix can be repeated for two samples. Treat a short excursion as a
    // spike only when both sides independently return to one stable cluster.
    for (start in LOCAL_OUTLIER_WINDOW until locations.size - LOCAL_OUTLIER_WINDOW) {
        if (corrections.containsKey(start)) continue
        for (length in MAX_SPIKE_RUN_SAMPLES downTo 1) {
            val end = start + length - 1
            if (end + LOCAL_OUTLIER_WINDOW >= locations.size) continue
            val anchor = stableLocalAnchor(locations, start, end, ::position) ?: continue
            val run = locations.subList(start, end + 1)
            if (!run.all { event ->
                    val coordinate = coordinatePair(event.latitude, event.longitude) ?: return@all false
                    distanceMeters(LatLng(coordinate.first, coordinate.second), anchor) >= spikeThreshold(event)
                }) continue
            val previous = locations[start - 1]
            val next = locations[end + 1]
            val totalGap = next.startedAt - previous.startedAt
            if (totalGap <= 0L) continue
            run.forEachIndexed { offset, event ->
                val ratio = (event.startedAt - previous.startedAt).toDouble() / totalGap.toDouble()
                corrections[start + offset] =
                    (previous.latitude!! + (next.latitude!! - previous.latitude) * ratio) to
                        (previous.longitude!! + (next.longitude!! - previous.longitude) * ratio)
            }
            break
        }
    }

    // Moving spikes: one or two fixes far off the path between their neighbors.
    for (start in 1 until locations.size - 1) {
        for (length in MAX_SPIKE_RUN_SAMPLES downTo 1) {
            val end = start + length - 1
            if (end + 1 >= locations.size) continue
            val run = (start..end).toList()
            if (run.any(corrections::containsKey)) continue
            val previous = locations[start - 1]
            val next = locations[end + 1]
            val totalGap = next.startedAt - previous.startedAt
            if (totalGap <= 0L || totalGap > MOVING_SPIKE_MAX_SPAN_MS) continue
            val step = distanceMeters(previous, next)
            val interpolated = run.map { index ->
                val ratio = (locations[index].startedAt - previous.startedAt).toDouble() / totalGap.toDouble()
                (previous.latitude!! + (next.latitude!! - previous.latitude) * ratio) to
                    (previous.longitude!! + (next.longitude!! - previous.longitude) * ratio)
            }
            val offPath = run.indices.all { offset ->
                val entry = locations[run[offset]]
                val point = interpolated[offset]
                distanceMeters(LatLng(entry.latitude!!, entry.longitude!!), LatLng(point.first, point.second)) >=
                    maxOf(MIN_MOVING_SPIKE_DISTANCE_METERS, step * 2, (entry.accuracyMeters ?: 0.0) * 4)
            }
            if (!offPath) continue
            run.forEachIndexed { offset, index -> corrections[index] = interpolated[offset] }
            break
        }
    }

    // Coarse fixes: replaced by the clearly better fixes right before and after.
    for (index in 1 until locations.size - 1) {
        val accuracy = locations[index].accuracyMeters
        if (accuracy == null || accuracy < COARSE_FIX_MIN_ACCURACY_METERS || corrections.containsKey(index)) continue
        val time = locations[index].startedAt
        fun isBetter(other: Int) = (locations[other].accuracyMeters ?: 30.0) <= accuracy / 2
        var before = index - 1
        while (before >= 0 && time - locations[before].startedAt <= COARSE_FIX_NEIGHBOR_WINDOW_MS && !isBetter(before)) before -= 1
        var after = index + 1
        while (after < locations.size && locations[after].startedAt - time <= COARSE_FIX_NEIGHBOR_WINDOW_MS && !isBetter(after)) after += 1
        if (before < 0 || after >= locations.size) continue
        if (time - locations[before].startedAt > COARSE_FIX_NEIGHBOR_WINDOW_MS || locations[after].startedAt - time > COARSE_FIX_NEIGHBOR_WINDOW_MS) continue
        if (locations[after].startedAt <= locations[before].startedAt) continue
        corrections[index] = interpolate(index, before, after)
    }

    // Walking spikes: runs last, so the fixes the rules above settled stay as they are.
    for (index in 1 until locations.size - 1) {
        val accuracy = locations[index].accuracyMeters ?: 0.0
        if (corrections.containsKey(index) || accuracy >= COARSE_FIX_MIN_ACCURACY_METERS) continue
        val totalGap = locations[index + 1].startedAt - locations[index - 1].startedAt
        val entryGap = locations[index].startedAt - locations[index - 1].startedAt
        if (entryGap <= 0L || totalGap <= entryGap || totalGap > MOVING_SPIKE_MAX_SPAN_MS) continue
        val recorded = LatLng(locations[index].latitude!!, locations[index].longitude!!)
        val bypass = distanceMeters(position(index - 1), position(index + 1))
        val bypassSpeed = bypass / (totalGap / 1000.0)
        if (bypassSpeed > WALKING_SPIKE_MAX_SPEED_MPS) continue
        val out = distanceMeters(position(index - 1), recorded)
        val back = distanceMeters(recorded, position(index + 1))
        if (out * out + bypass * bypass >= back * back && back * back + bypass * bypass >= out * out) continue
        if (out / (entryGap / 1000.0) < max(bypassSpeed * WALKING_SPIKE_RATIO, bypassSpeed + WALKING_SPIKE_MARGIN_MPS)) continue
        val interpolated = interpolate(index, index - 1, index + 1)
        if (distanceMeters(recorded, LatLng(interpolated.first, interpolated.second)) < max(MIN_WALKING_SPIKE_DISTANCE_METERS, accuracy)) continue
        corrections[index] = interpolated
    }

    return locations.mapIndexed { index, entry ->
        val correction = corrections[index]
        if (correction == null) {
            CorrectedLocation(entry, entry.latitude!!, entry.longitude!!, false)
        } else {
            CorrectedLocation(entry, correction.first, correction.second, true)
        }
    }
}

fun correctedLocationLogs(logs: List<LogEntry>): List<CorrectedLocation> = correctedPositionLogs(logs.filter { it.source == EventSource.LOCATION })

fun displayPhotoLogs(logs: List<LogEntry>): List<LogEntry> =
    displayPhotoLogsWithLocations(logs, correctedLocationLogs(logs))

/** Applies photo placement using a previously computed timeline snapshot. */
fun displayPhotoLogs(logs: List<LogEntry>, analysis: TimelineAnalysis): List<LogEntry> =
    displayPhotoLogsWithLocations(logs, analysis.correctedLocations)

private fun displayPhotoLogsWithLocations(logs: List<LogEntry>, locations: List<CorrectedLocation>): List<LogEntry> = logs.map { entry ->
    if (entry.source != EventSource.PHOTO
        || entry.photoLocationAutoPlacementDisabled
        || entry.locationSource == PhotoLocationSource.INFERRED
        || entry.locationSource == PhotoLocationSource.MANUAL
        || entry.locationSource == PhotoLocationSource.REMOVED) return@map entry
    val suggestion = suggestPhotoLocationFromLocations(entry, locations) ?: return@map entry
    entry.copy(
        latitude = suggestion.latitude,
        longitude = suggestion.longitude,
        originalLatitude = entry.originalLatitude ?: entry.latitude,
        originalLongitude = entry.originalLongitude ?: entry.longitude,
    )
}

/**
 * Photo records whose shown location was not read from the photo: taken from
 * the location log by the user's confirmation, or placed there for display.
 * [displayed] is [displayPhotoLogs] of [stored], in the same order.
 */
fun estimatedPhotoIds(stored: List<LogEntry>, displayed: List<LogEntry>): Set<String> =
    stored.zip(displayed).mapNotNullTo(HashSet()) { (record, shown) ->
        shown.id.takeIf {
            shown.source == EventSource.PHOTO && hasUsableCoordinates(shown.latitude, shown.longitude) &&
                (shown.locationSource == PhotoLocationSource.INFERRED || shown.latitude != record.latitude || shown.longitude != record.longitude)
        }
    }

fun correctedLogEntries(logs: List<LogEntry>): List<LogEntry> {
    val correctedById = correctedLocationLogs(logs).associateBy { it.entry.id }
    return logs.map { entry ->
        val corrected = correctedById[entry.id] ?: return@map entry
        entry.copy(latitude = corrected.latitude, longitude = corrected.longitude)
    }
}

fun clusterPhotoLogs(logs: List<LogEntry>): List<PhotoCluster> {
    val photos = logs
        .filter { it.source == EventSource.PHOTO && hasUsableCoordinates(it.latitude, it.longitude) }
        .sortedBy { it.startedAt }
    val clusters = mutableListOf<PhotoCluster>()

    photos.forEach { entry ->
        val coordinate = coordinatePair(entry.latitude, entry.longitude) ?: return@forEach
        val marker = LatLng(coordinate.first, coordinate.second)
        val index = clusters.indexOfFirst { cluster ->
            distanceMeters(LatLng(cluster.latitude, cluster.longitude), marker) <= PHOTO_CLUSTER_RADIUS_METERS
        }
        if (index >= 0) {
            val cluster = clusters[index]
            clusters[index] = cluster.copy(entries = cluster.entries + entry)
        } else {
            clusters += PhotoCluster("photo-cluster:${entry.id}", coordinate.first, coordinate.second, listOf(entry))
        }
    }
    return clusters
}

private const val ROUTE_START_OPACITY = 0.25f
private const val ROUTE_END_OPACITY = 0.95f

/**
 * The day's route fades in from its first point to its last, measured along
 * the drawn line, so every day uses the full range and the line reads as
 * going from faint to strong.
 */
fun routeOpacity(travelledMeters: Double, totalMeters: Double): Float {
    if (totalMeters <= 0.0) return ROUTE_END_OPACITY
    val progress = (travelledMeters / totalMeters).coerceIn(0.0, 1.0).toFloat()
    return ROUTE_START_OPACITY + (ROUTE_END_OPACITY - ROUTE_START_OPACITY) * progress
}

fun buildRawRouteSegments(logs: List<LogEntry>): List<RawRouteSegment> {
    val locations = positionLogs(logs)
    return locations.zipWithNext().map { (previous, next) ->
        RawRouteSegment(
            from = LatLng(previous.latitude!!, previous.longitude!!),
            to = LatLng(next.latitude!!, next.longitude!!),
        )
    }
}

private val CorrectedLocation.coordinate: LatLng get() = LatLng(latitude, longitude)

private fun locationCenter(locations: List<CorrectedLocation>): LatLng =
    LatLng(median(locations.map(CorrectedLocation::latitude)), median(locations.map(CorrectedLocation::longitude)))

/** The per-axis median of a growing set of locations. */
private class MedianCenter(locations: List<CorrectedLocation> = emptyList()) {
    private val latitudes = UpperMedianAccumulator()
    private val longitudes = UpperMedianAccumulator()

    init {
        addAll(locations)
    }

    fun addAll(locations: List<CorrectedLocation>) = locations.forEach {
        latitudes.add(it.latitude)
        longitudes.add(it.longitude)
    }

    val value: LatLng get() = LatLng(latitudes.median(), longitudes.median())
}

/** Indoor fixes wander as far as their reported accuracy, so allow that much. */
private fun stayRadiusMeters(location: CorrectedLocation): Double =
    max(STAY_CLUSTER_RADIUS_METERS, min(location.entry.accuracyMeters ?: 0.0, MAX_DISPLAY_ACCURACY_METERS))

private fun isStayRun(run: List<CorrectedLocation>): Boolean =
    run.size >= MIN_STAY_SAMPLES && run.last().entry.startedAt - run.first().entry.startedAt >= MIN_STAY_DURATION_MS

/** Split samples into maximal runs whose points stay close to each other. */
private fun nearbyRuns(locations: List<CorrectedLocation>): List<List<CorrectedLocation>> {
    val runs = mutableListOf<List<CorrectedLocation>>()
    var current = mutableListOf<CorrectedLocation>()
    var center = MedianCenter()

    locations.forEach { location ->
        val previous = current.lastOrNull()
        if (previous != null) {
            val gapMs = location.entry.startedAt - previous.entry.startedAt
            val radius = stayRadiusMeters(location)
            val nearby = distanceMeters(previous.coordinate, location.coordinate) <= radius
                && distanceMeters(center.value, location.coordinate) <= radius
            if (gapMs in 0L..MAX_STAY_GAP_MS && nearby) {
                current += location
                center.addAll(listOf(location))
                return@forEach
            }
            runs += current
        }
        current = mutableListOf(location)
        center = MedianCenter(current)
    }
    if (current.isNotEmpty()) runs += current
    return runs
}

/**
 * Whether the samples between two runs at the same place are noise rather
 * than a real departure: a plain data gap, a brief excursion, or a drift
 * that never went far.
 */
private fun isStayInterruption(before: CorrectedLocation, after: CorrectedLocation, between: List<CorrectedLocation>, center: LatLng): Boolean {
    val gapMs = after.entry.startedAt - before.entry.startedAt
    if (gapMs > MAX_STAY_BRIDGE_GAP_MS) return false
    if (gapMs <= MAX_STAY_EXCURSION_MS) return true
    return between.all { distanceMeters(center, it.coordinate) <= STAY_DRIFT_RADIUS_METERS } && !isConfidentDeparture(between, center)
}

/**
 * Whether [samples] hold a sustained run of accurate fixes away from
 * [center]. Indoor flips come back between fixes or report a coarse accuracy.
 */
private fun isConfidentDeparture(samples: List<CorrectedLocation>, center: LatLng): Boolean {
    var count = 0
    var startedAt = 0L
    for (location in samples) {
        val distance = distanceMeters(center, location.coordinate)
        if (distance <= STAY_CLUSTER_RADIUS_METERS) {
            count = 0
            continue
        }
        val accuracy = location.entry.accuracyMeters
        if (accuracy == null || accuracy > DEPARTURE_MAX_ACCURACY_METERS || distance <= STAY_CLUSTER_RADIUS_METERS + accuracy) continue
        if (count == 0) startedAt = location.entry.startedAt
        count += 1
        if (count >= DEPARTURE_MIN_SAMPLES && location.entry.startedAt - startedAt >= DEPARTURE_MIN_DURATION_MS) return true
    }
    return false
}

/**
 * The looser test between two detected stays: mostly nearby fixes, or fixes
 * that keep flipping back to the place, are noise rather than a trip.
 */
private fun isNoiseBetweenStays(before: CorrectedLocation, after: CorrectedLocation, between: List<CorrectedLocation>, center: LatLng): Boolean {
    if (isStayInterruption(before, after, between, center)) return true
    if (after.entry.startedAt - before.entry.startedAt > MAX_STAY_BRIDGE_GAP_MS) return false
    if (isConfidentDeparture(between, center)) return false
    val far = between.count { distanceMeters(center, it.coordinate) > STAY_MERGE_DRIFT_RADIUS_METERS }
    return far <= (between.size * STAY_MERGE_MAX_FAR_SHARE).toInt() || returningShare(between, center) >= STAY_FLIP_SHARE
}

/** The median of the samples around the densest sample. */
private fun stayCenter(locations: List<CorrectedLocation>): LatLng {
    val step = max(1, locations.size / STAY_CENTER_CANDIDATES)
    var densest = locations.first()
    var densestCount = -1
    for (index in locations.indices step step) {
        val candidate = locations[index]
        val count = locations.count { distanceMeters(candidate.coordinate, it.coordinate) <= STAY_CENTER_RADIUS_METERS }
        if (count > densestCount) {
            densest = candidate
            densestCount = count
        }
    }
    return locationCenter(locations.filter { distanceMeters(densest.coordinate, it.coordinate) <= STAY_CENTER_RADIUS_METERS })
}

/**
 * Whether the samples stop somewhere. Walking a short way out and back keeps
 * every fix within the cluster radius too, but the fixes keep making headway:
 * most of them are a walk away from the fix taken a minute earlier. Someone
 * who stays moves about now and then, and a jumping fix moves back.
 */
private fun isSettled(core: List<CorrectedLocation>): Boolean {
    var windows = 0
    var moving = 0
    var to = 0
    for (from in core.indices) {
        val time = core[from].entry.startedAt
        while (to < core.size && core[to].entry.startedAt - time < STAY_HEADWAY_MIN_WINDOW_MS) to += 1
        if (to >= core.size) break
        if (core[to].entry.startedAt - time > STAY_HEADWAY_MAX_WINDOW_MS) continue
        windows += 1
        val error = (core[from].entry.accuracyMeters ?: 0.0) + (core[to].entry.accuracyMeters ?: 0.0)
        if (distanceMeters(core[from].coordinate, core[to].coordinate) >= max(STAY_HEADWAY_METERS, error)) moving += 1
    }
    return windows < STAY_HEADWAY_MIN_WINDOWS || moving < windows * STAY_HEADWAY_MAX_SHARE
}

private class StaySpan(val core: MutableList<CorrectedLocation>, val start: Int, var end: Int)

/** Share of samples recorded at [center]. */
private fun returningShare(samples: List<CorrectedLocation>, center: LatLng): Double {
    if (samples.isEmpty()) return 0.0
    // Spike correction moves an isolated returning fix onto its neighbors, so
    // count the recorded coordinates here.
    val returning = samples.count { distanceMeters(center, LatLng(it.entry.latitude!!, it.entry.longitude!!)) <= STAY_CLUSTER_RADIUS_METERS }
    return returning.toDouble() / samples.size
}

/** Whether [stay] keeps returning to [center] while it records fixes elsewhere. */
private fun isFlippedStay(stay: StaySpan, center: LatLng, locations: List<CorrectedLocation>): Boolean =
    returningShare(locations.subList(stay.start, stay.end + 1), center) >= STAY_FLIP_SHARE

/** Join neighboring stays that have no real trip between them. */
private fun mergeNearbyStays(stays: List<StaySpan>, locations: List<CorrectedLocation>): List<StaySpan> {
    val merged = mutableListOf<StaySpan>()
    var center: LatLng? = null
    for (stay in stays) {
        val previous = merged.lastOrNull()
        val previousCenter = center
        if (previous != null && previousCenter != null) {
            val between = locations.subList(previous.end + 1, stay.start)
            val stayCenterValue = stayCenter(stay.core)
            val distance = distanceMeters(previousCenter, stayCenterValue)
            val sameStay = distance <= STAY_MERGE_RADIUS_METERS
                || (distance <= STAY_FLIP_RADIUS_METERS
                    && (isFlippedStay(stay, previousCenter, locations) || isFlippedStay(previous, stayCenterValue, locations)))
            // Accurate fixes that stay away are a second place nearby, not a flip.
            val separatePlace = isConfidentDeparture(locations.subList(stay.start, stay.end + 1), previousCenter)
            if (sameStay && !separatePlace && isNoiseBetweenStays(locations[previous.end], locations[stay.start], between, previousCenter)) {
                previous.core += stay.core
                previous.end = stay.end
                center = stayCenter(previous.core)
                continue
            }
        }
        merged += StaySpan(stay.core.toMutableList(), stay.start, stay.end)
        center = stayCenter(stay.core)
    }
    return merged
}

/** Drop the approach and the departure from the ends of a stay. */
private fun trimStayEdges(stay: StaySpan, center: LatLng, locations: List<CorrectedLocation>): IntRange {
    fun isAway(index: Int) = distanceMeters(center, locations[index].coordinate) >
        max(STAY_EDGE_RADIUS_METERS, min(locations[index].entry.accuracyMeters ?: 0.0, MAX_DISPLAY_ACCURACY_METERS))
    fun time(index: Int) = locations[index].entry.startedAt
    // The first and last sample of the day have no movement to hand samples to.
    var start = stay.start
    while (start > 0 && start < stay.end && isAway(start) && time(start + 1) - time(stay.start) <= MAX_STAY_EDGE_TRIM_MS) start += 1
    var end = stay.end
    while (end < locations.lastIndex && end > start && isAway(end) && time(stay.end) - time(end - 1) <= MAX_STAY_EDGE_TRIM_MS) end -= 1
    // A stop shorter than a stay once the walk up to it is taken off is still
    // shown, but without that walk: kept, it would be drawn as a straight line.
    return if (end - start + 1 >= MIN_STAY_SAMPLES) start..end else stay.start..stay.end
}

private fun correctedStayClusters(locations: List<CorrectedLocation>): List<StayCluster> {
    val runs = nearbyRuns(locations)
    val runCenters = runs.map(::locationCenter)
    val runStarts = runs.runningFold(0) { start, run -> start + run.size }
    val stays = mutableListOf<StaySpan>()

    var index = 0
    while (index < runs.size) {
        // `core` holds the samples at the place; the span also covers the noisy
        // samples in between so they are hidden from the movement line.
        val core = runs[index].toMutableList()
        val first = index
        val start = runStarts[index]
        var end = start + runs[index].size - 1
        index += 1
        val coreCenter = MedianCenter(core)
        var center = coreCenter.value
        val between = mutableListOf<CorrectedLocation>()
        for (next in index until runs.size) {
            val run = runs[next]
            val last = core.last()
            if (distanceMeters(center, runCenters[next]) <= STAY_CLUSTER_RADIUS_METERS) {
                if (!isStayInterruption(last, run.first(), between, center)) break
                core += run
                end = runStarts[next] + run.size - 1
                coreCenter.addAll(run)
                center = coreCenter.value
                between.clear()
                index = next + 1
                continue
            }
            // Another stay, or a departure that can no longer count as an interruption.
            if (isStayRun(run)) break
            between += run
            val elapsedMs = run.last().entry.startedAt - last.entry.startedAt
            if (elapsedMs > MAX_STAY_BRIDGE_GAP_MS
                || (elapsedMs > MAX_STAY_EXCURSION_MS && run.any { distanceMeters(center, it.coordinate) > STAY_DRIFT_RADIUS_METERS })) break
        }
        if (!isStayRun(core)) continue
        if (isSettled(core)) stays += StaySpan(core, start, end)
        // The runs it took in may still be stays of their own.
        else index = first + 1
    }

    return mergeNearbyStays(stays, locations).mapIndexed { stayIndex, stay ->
        val center = stayCenter(stay.core)
        val span = trimStayEdges(stay, center, locations)
        val entries = locations.subList(span.first, span.last + 1).toList()
        val startedAt = entries.first().entry.startedAt
        val endedAt = entries.last().entry.startedAt
        StayCluster(
            id = "stay:$startedAt:$stayIndex",
            coordinate = center,
            startedAt = startedAt,
            endedAt = endedAt,
            durationMs = (endedAt - startedAt).coerceAtLeast(0L),
            entries = entries,
        )
    }
}

/** Immutable, reusable result of the expensive timeline preprocessing pass. */
data class TimelineAnalysis(
    val correctedPositions: List<CorrectedLocation>,
    val correctedLocations: List<CorrectedLocation>,
    val stayClusters: List<StayCluster>,
)

/**
 * The positions with the walked parts of the route evened out. On foot a fix
 * is as far off as the device gets between two fixes, so the recorded line
 * zigzags along the street. Each fix outside a stay is drawn at the average of
 * itself and up to two fixes on either side, the accurate and the near ones
 * counting most. Both ends of a walk, the fixes next to a hole in the record
 * and anything faster than walking keep their place.
 */
private fun smoothedWalks(positions: List<CorrectedLocation>, stays: List<StayCluster>): List<CorrectedLocation> {
    val inStay = stays.flatMapTo(HashSet()) { stay -> stay.entries.map { it.entry.id } }
    // Whether the fixes from `index - reach` to `index + reach` are one stretch of walking.
    fun isWalk(index: Int, reach: Int): Boolean {
        val from = index - reach
        val to = index + reach
        if (from < 0 || to >= positions.size) return false
        for (other in from..to) {
            if (positions[other].entry.id in inStay) return false
            if (other > from && positions[other].entry.startedAt - positions[other - 1].entry.startedAt !in 1..WALK_SMOOTHING_MAX_GAP_MS) return false
        }
        val seconds = (positions[to].entry.startedAt - positions[from].entry.startedAt) / 1000.0
        return distanceMeters(positions[from].coordinate, positions[to].coordinate) <= WALK_SMOOTHING_MAX_SPEED_MPS * seconds
    }
    return positions.mapIndexed { index, location ->
        val reach = if (isWalk(index, WALK_SMOOTHING_REACH)) WALK_SMOOTHING_REACH else if (isWalk(index, 1)) 1 else 0
        if (reach == 0) return@mapIndexed location
        var latitude = 0.0
        var longitude = 0.0
        var total = 0.0
        for (other in index - reach..index + reach) {
            val error = max(WALK_SMOOTHING_MIN_ACCURACY_METERS, positions[other].entry.accuracyMeters ?: WALK_SMOOTHING_DEFAULT_ACCURACY_METERS)
            val weight = (WALK_SMOOTHING_REACH + 1 - abs(other - index)) / (error * error)
            latitude += positions[other].latitude * weight
            longitude += positions[other].longitude * weight
            total += weight
        }
        location.copy(latitude = latitude / total, longitude = longitude / total)
    }
}

// ---- Corrections and named places ----------------------------------------------

/** Live corrections, oldest first: a newer correction is applied later and wins. */
private fun activeCorrections(corrections: List<TimelineCorrection>): List<TimelineCorrection> =
    corrections.filter { !it.deleted && it.endedAt >= it.startedAt }
        .sortedWith(compareBy<TimelineCorrection> { it.createdAt }.thenBy { it.id })

/** The records without the location samples an `exclude` correction covers. Photos are kept. */
fun withoutExcludedSamples(logs: List<LogEntry>, corrections: List<TimelineCorrection>): List<LogEntry> {
    val excludes = corrections.filter { it.kind == TimelineCorrectionKind.EXCLUDE && !it.deleted }
    if (excludes.isEmpty()) return logs
    return logs.filter { entry ->
        if (entry.source != EventSource.LOCATION) return@filter true
        excludes.none { entry.startedAt in it.startedAt..it.endedAt }
    }
}

private fun stayFromPositions(members: List<CorrectedLocation>): StayCluster {
    val startedAt = members.first().entry.startedAt
    val endedAt = members.last().entry.startedAt
    return StayCluster(
        id = "",
        coordinate = stayCenter(members),
        startedAt = startedAt,
        endedAt = endedAt,
        durationMs = (endedAt - startedAt).coerceAtLeast(0L),
        entries = members,
        corrected = true,
    )
}

/**
 * Applies `join_stay` and `not_stay` to the detected stays, oldest correction
 * first. A join takes in every stay it overlaps and covers their union with its
 * own range, so it keeps working when detection later moves a stay's edges; the
 * positions in that span become one stay. `not_stay` drops the stays that lie at
 * least half inside its range, which leaves their positions to the movement
 * around them. Ids are given again in time order.
 */
private fun applyStayCorrections(
    stays: List<StayCluster>,
    positions: List<CorrectedLocation>,
    corrections: List<TimelineCorrection>,
): List<StayCluster> {
    var result = stays
    for (correction in corrections) {
        when (correction.kind) {
            TimelineCorrectionKind.NOT_STAY -> result = result.filter { stay ->
                val start = stay.startedAt
                val end = stay.endedAt
                val overlap = minOf(end, correction.endedAt) - maxOf(start, correction.startedAt)
                if (end <= start) {
                    !(start in correction.startedAt..correction.endedAt)
                } else {
                    overlap * 2 < end - start
                }
            }
            TimelineCorrectionKind.JOIN_STAY -> {
                var spanStart = correction.startedAt
                var spanEnd = correction.endedAt
                val kept = mutableListOf<StayCluster>()
                result.forEach { stay ->
                    if (stay.startedAt <= correction.endedAt && stay.endedAt >= correction.startedAt) {
                        spanStart = minOf(spanStart, stay.startedAt)
                        spanEnd = maxOf(spanEnd, stay.endedAt)
                    } else {
                        kept += stay
                    }
                }
                val members = positions.filter { it.entry.startedAt in spanStart..spanEnd }
                if (members.isEmpty()) continue
                result = kept + stayFromPositions(members)
            }
            TimelineCorrectionKind.EXCLUDE -> Unit
        }
    }
    if (result === stays) return stays
    return result.sortedBy(StayCluster::startedAt).mapIndexed { index, stay ->
        stay.copy(id = "stay:${stay.startedAt}:$index")
    }
}

/** Every anchor of a place, its own coordinate first. */
fun placeAnchors(place: NamedPlace): List<PlaceAnchor> = buildList {
    add(PlaceAnchor(place.latitude, place.longitude, place.radiusMeters ?: DEFAULT_PLACE_RADIUS_METERS))
    addAll(place.anchors)
}

data class PlaceMatch(val place: NamedPlace, val anchor: PlaceAnchor, val distanceMeters: Double)

/**
 * The named place at [point]: of the anchors whose radius reaches the point,
 * the nearest one. Deleted places never match.
 */
fun matchPlace(places: Collection<NamedPlace>?, point: LatLng): PlaceMatch? {
    var best: PlaceMatch? = null
    places.orEmpty().forEach { place ->
        if (place.deleted) return@forEach
        placeAnchors(place).forEach { anchor ->
            val distance = distanceMeters(LatLng(anchor.latitude, anchor.longitude), point)
            val current = best
            if (distance <= anchor.radiusMeters && (current == null || distance < current.distanceMeters)) {
                best = PlaceMatch(place, anchor, distance)
            }
        }
    }
    return best
}

/** Stays at a named place are drawn at the anchor they matched. */
private fun snapStaysToPlaces(stays: List<StayCluster>, places: List<NamedPlace>): List<StayCluster> {
    if (places.isEmpty()) return stays
    return stays.map { stay ->
        val match = matchPlace(places, stay.coordinate) ?: return@map stay
        stay.copy(
            coordinate = LatLng(match.anchor.latitude, match.anchor.longitude),
            placeId = match.place.id,
        )
    }
}

/**
 * Runs of one to five location fixes outside any stay that leave the route by
 * at least 300m and come back, faster than 30m/s both ways, while the fixes
 * just before and after the run lie within half that distance of each other.
 */
fun findOutlierCandidates(analysis: TimelineAnalysis): List<OutlierCandidate> {
    val locations = analysis.correctedLocations
    val inStay = analysis.stayClusters.flatMapTo(HashSet()) { stay -> stay.entries.map { it.entry.id } }
    val times = locations.map { it.entry.startedAt }
    val candidates = mutableListOf<OutlierCandidate>()
    var before = 0
    while (before < locations.size - 2) {
        var next = before + 1
        for (length in 1..OUTLIER_MAX_RUN) {
            val after = before + length + 1
            if (after >= locations.size) break
            val run = locations.subList(before + 1, after)
            if (run.all { it.entry.id in inStay }) continue
            val outMs = times[before + 1] - times[before]
            val backMs = times[after] - times[after - 1]
            if (outMs <= 0L || backMs <= 0L || outMs > OUTLIER_MAX_NEIGHBOR_GAP_MS || backMs > OUTLIER_MAX_NEIGHBOR_GAP_MS) continue
            val from = locations[before]
            val to = locations[after]
            var farthest = run.first()
            var farthestDistance = -1.0
            var nearest = Double.POSITIVE_INFINITY
            run.forEach { location ->
                val distance = minOf(distanceMeters(from.coordinate, location.coordinate), distanceMeters(location.coordinate, to.coordinate))
                nearest = minOf(nearest, distance)
                if (distance > farthestDistance) {
                    farthest = location
                    farthestDistance = distance
                }
            }
            if (nearest < OUTLIER_MIN_DISTANCE_METERS) continue
            if (distanceMeters(from.coordinate, run.first().coordinate) / (outMs / 1000.0) < OUTLIER_MIN_SPEED_MPS) continue
            if (distanceMeters(run.last().coordinate, to.coordinate) / (backMs / 1000.0) < OUTLIER_MIN_SPEED_MPS) continue
            if (distanceMeters(from.coordinate, to.coordinate) > nearest * OUTLIER_MAX_RETURN_SHARE) continue
            candidates += OutlierCandidate(
                startedAt = times[before + 1],
                endedAt = times[after - 1],
                eventIds = run.map { it.entry.id },
                latitude = farthest.latitude,
                longitude = farthest.longitude,
                distanceMeters = farthestDistance,
            )
            next = after
            break
        }
        before = next
    }
    return candidates
}

/**
 * Which stays are visits to the place at [target]: when [target] is at a named
 * place, the stays at that place (from any of its anchors); otherwise the
 * stays within [STAY_PLACE_RADIUS_METERS].
 */
fun visitFilter(target: LatLng, places: List<NamedPlace>?): (LatLng) -> Boolean {
    val place = matchPlace(places, target)?.place
    if (place != null) return { stay -> matchPlace(places, stay)?.place?.id == place.id }
    return { stay -> matchPlace(places, stay) == null && distanceMeters(stay, target) <= STAY_PLACE_RADIUS_METERS }
}

fun analyzeTimeline(logs: List<LogEntry>, adjustments: TimelineAdjustments = TimelineAdjustments()): TimelineAnalysis {
    // Stay detection intentionally uses quality-filtered, corrected locations;
    // raw coordinate records are never used for stay detection. Smoothing only
    // changes how the walks between the stays are drawn.
    val corrections = activeCorrections(adjustments.corrections)
    val positions = correctedPositionLogs(withoutExcludedSamples(logs, corrections))
    val stayClusters = snapStaysToPlaces(applyStayCorrections(correctedStayClusters(positions), positions, corrections), adjustments.places)
    val correctedPositions = smoothedWalks(positions, stayClusters)
    return TimelineAnalysis(
        correctedPositions = correctedPositions,
        correctedLocations = correctedPositions.filter { it.entry.source == EventSource.LOCATION },
        stayClusters = stayClusters,
    )
}

fun buildStayClusters(logs: List<LogEntry>, adjustments: TimelineAdjustments = TimelineAdjustments()): List<StayCluster> =
    analyzeTimeline(logs, adjustments).stayClusters

/** Group separate stay intervals into recurring places for display. */
fun buildStayPlaces(logs: List<LogEntry>, adjustments: TimelineAdjustments = TimelineAdjustments()): List<StayPlace> =
    buildStayPlacesFromClusters(analyzeTimeline(logs, adjustments).stayClusters)

fun buildStayPlacesFromClusters(stays: List<StayCluster>): List<StayPlace> {
    val places = mutableListOf<StayPlace>()
    stays.forEach { stay ->
        val nearest = places.mapIndexed { index, place ->
            val placeId = place.visits.firstOrNull()?.placeId
            // Stays at one named place are one place, however far apart its anchors are.
            val distance = if (stay.placeId != null || placeId != null) {
                if (placeId == stay.placeId) 0.0 else Double.POSITIVE_INFINITY
            } else {
                distanceMeters(place.coordinate, stay.coordinate)
            }
            index to distance
        }.minByOrNull { it.second }
        if (nearest != null && nearest.second <= STAY_PLACE_RADIUS_METERS) {
            val index = nearest.first
            val place = places[index]
            val visits = place.visits + stay
            places[index] = place.copy(
                coordinate = LatLng(
                    median(visits.map { it.coordinate.latitude }),
                    median(visits.map { it.coordinate.longitude }),
                ),
                visits = visits,
            )
        } else {
            places += StayPlace("stay-place:${stay.id}", stay.coordinate, listOf(stay), placeId = stay.placeId)
        }
    }
    return places.sortedWith(
        compareByDescending<StayPlace> { it.visitCount }
            .thenByDescending { it.visits.lastOrNull()?.startedAt ?: Long.MIN_VALUE },
    )
}

/** Every stay near one place across all recorded days, newest first. */
data class StayVisitHistory(
    val visits: List<StaySummary>,
    val dayCount: Int,
    val totalDurationMs: Long,
)

/**
 * Collect revisits to the place at [target]. Stays are detected per day,
 * exactly like the day timeline, so every visit matches what that day shows.
 */
fun buildStayVisitHistory(logs: List<LogEntry>, target: LatLng, adjustments: TimelineAdjustments = TimelineAdjustments()): StayVisitHistory {
    val isVisit = visitFilter(target, adjustments.places)
    val visits = logs.groupBy { dayKey(it.startedAt) }.values
        .filter { entries ->
            entries.any { entry ->
                val coordinate = coordinatePair(entry.latitude, entry.longitude) ?: return@any false
                distanceMeters(LatLng(coordinate.first, coordinate.second), target) <= STAY_HISTORY_SEARCH_RADIUS_METERS
            }
        }
        .flatMap { entries ->
            analyzeTimeline(entries, TimelineAdjustments(corrections = adjustments.corrections)).stayClusters
        }
        .filter { isVisit(it.coordinate) }
        .sortedByDescending(StayCluster::startedAt)
    return historyOf(visits.map { it.summary() })
}

private data class TimelineNode(
    val stay: StayCluster? = null,
    val location: CorrectedLocation? = null,
) {
    val startedAt: Long get() = stay?.startedAt ?: location!!.entry.startedAt
    val endedAt: Long get() = stay?.endedAt ?: location!!.entry.startedAt
    val coordinate: LatLng get() = stay?.coordinate ?: LatLng(location!!.latitude, location.longitude)
}

/** Build the stay/movement intervals rendered in the map sheet. */
fun buildTimelineActivities(logs: List<LogEntry>): List<TimelineActivity> {
    return buildTimelineActivities(logs, analyzeTimeline(logs))
}

/** Builds activities from a previously computed snapshot, avoiding correction/stay recomputation. */
fun buildTimelineActivities(logs: List<LogEntry>, analysis: TimelineAnalysis): List<TimelineActivity> {
    val stays = analysis.stayClusters
    val stayEntryIds = stays.flatMap { stay -> stay.entries.map { it.entry.id } }.toSet()
    val nodes = (stays.map { TimelineNode(stay = it) } + analysis.correctedLocations
        .filter { it.entry.id !in stayEntryIds }
        .map { TimelineNode(location = it) })
        .sortedWith(compareBy<TimelineNode> { it.startedAt }.thenBy { if (it.stay != null) 0 else 1 })

    val activities = mutableListOf<TimelineActivity>()
    val movementPaths = mutableMapOf<String, MutableList<LatLng>>()
    nodes.forEachIndexed { index, node ->
        val previous = nodes.getOrNull(index - 1)
        if (previous != null && node.startedAt > previous.endedAt) {
            val movement = TimelineActivity(
                id = "movement:${previous.endedAt}:${node.startedAt}:$index",
                kind = TimelineActivityKind.MOVEMENT,
                startedAt = previous.endedAt,
                endedAt = node.startedAt,
                durationMs = node.startedAt - previous.endedAt,
                from = previous.coordinate,
                to = node.coordinate,
                path = listOf(previous.coordinate, node.coordinate),
                distanceMeters = distanceMeters(previous.coordinate, node.coordinate),
                untrackedMs = (node.startedAt - previous.endedAt).takeIf { it >= UNTRACKED_GAP_MS } ?: 0L,
            )
            val previousActivity = activities.lastOrNull()
            if (previousActivity?.kind == TimelineActivityKind.MOVEMENT && previousActivity.endedAt == movement.startedAt) {
                val path = movementPaths.getValue(previousActivity.id)
                path += movement.to!!
                activities[activities.lastIndex] = previousActivity.copy(
                    endedAt = movement.endedAt,
                    durationMs = previousActivity.durationMs + movement.durationMs,
                    to = movement.to,
                    path = path,
                    distanceMeters = (previousActivity.distanceMeters ?: 0.0) + (movement.distanceMeters ?: 0.0),
                    untrackedMs = previousActivity.untrackedMs + movement.untrackedMs,
                )
            } else {
                activities += movement
                movementPaths[movement.id] = mutableListOf(previous.coordinate, node.coordinate)
            }
        }
        node.stay?.let { stay ->
            activities += TimelineActivity(
                id = stay.id,
                kind = TimelineActivityKind.STAY,
                startedAt = stay.startedAt,
                endedAt = stay.endedAt,
                durationMs = stay.durationMs,
                coordinate = stay.coordinate,
                entries = stay.entries,
                path = listOf(stay.coordinate),
                placeId = stay.placeId,
                corrected = stay.corrected,
            )
        }
    }

    // Location samples inside a stay's time range but outside the stay start a
    // movement that overlaps it, so boundaries do not always meet exactly.
    // After ordering, movements that end up next to each other are one.
    val ordered = mergeAdjacentMovements(activities.sortedBy(TimelineActivity::startedAt).map { it.copy(path = it.path.toList()) })
    val photosByActivity = ordered.associate { it.id to mutableListOf<LogEntry>() }.toMutableMap()
    logs.filter { it.source == EventSource.PHOTO }.sortedBy(LogEntry::startedAt).forEach { photo ->
        val stay = ordered.firstOrNull { activity ->
            activity.kind == TimelineActivityKind.STAY
                && photo.startedAt in activity.startedAt..activity.endedAt
        }
        val movement = stay ?: ordered.firstOrNull { activity ->
            activity.kind == TimelineActivityKind.MOVEMENT
                && photo.startedAt in activity.startedAt..activity.endedAt
        }
        movement?.let { photosByActivity.getValue(it.id).add(photo) }
    }
    return ordered.map { activity -> activity.copy(photos = photosByActivity.getValue(activity.id).toList()) }
}

/** Joins movements that are adjacent in time order into one movement. */
internal fun mergeAdjacentMovements(activities: List<TimelineActivity>): List<TimelineActivity> {
    val result = mutableListOf<TimelineActivity>()
    activities.forEach { activity ->
        val previous = result.lastOrNull()
        if (previous?.kind == TimelineActivityKind.MOVEMENT && activity.kind == TimelineActivityKind.MOVEMENT) {
            val endedAt = maxOf(previous.endedAt, activity.endedAt)
            result[result.lastIndex] = previous.copy(
                endedAt = endedAt,
                durationMs = (endedAt - previous.startedAt).coerceAtLeast(0L),
                to = if (activity.endedAt > previous.endedAt) activity.to else previous.to,
                path = previous.path + activity.path.drop(1),
                distanceMeters = (previous.distanceMeters ?: 0.0) + (activity.distanceMeters ?: 0.0),
                untrackedMs = previous.untrackedMs + activity.untrackedMs,
                photos = previous.photos + activity.photos,
            )
        } else {
            result += activity
        }
    }
    return result
}

fun stayCircleRadiusMeters(durationMs: Long): Double {
    val minutes = durationMs.coerceAtLeast(0L) / 60_000.0
    return min(75.0, 20.0 + sqrt(minutes) * 6.0)
}

fun buildMovementSegments(logs: List<LogEntry>): List<RouteSegment> = buildMovementSegments(logs, analyzeTimeline(logs))

/** Builds route segments from a previously computed snapshot. */
fun buildMovementSegments(logs: List<LogEntry>, analysis: TimelineAnalysis): List<RouteSegment> {
    val locations = analysis.correctedPositions
    val stayClusters = analysis.stayClusters
    val stayEntryIds = stayClusters.flatMap { stay -> stay.entries.map { it.entry.id } }.toSet()
    val stayEndEntryIds = stayClusters.mapNotNull { it.entries.lastOrNull()?.entry?.id }.toSet()
    // Stationary samples are represented by the stay circle. Keep one
    // processed endpoint per stay so the movement line remains continuous
    // when the samples inside that stay are omitted.
    val routeLocations = locations.filter { it.entry.id !in stayEntryIds || it.entry.id in stayEndEntryIds }
    val pairs = routeLocations.zipWithNext()
    val lengths = pairs.map { (previous, next) -> distanceMeters(previous.coordinate, next.coordinate) }
    val totalMeters = lengths.sum()
    var travelledMeters = 0.0
    return pairs.mapIndexed { index, (previous, next) ->
        val startOpacity = routeOpacity(travelledMeters, totalMeters)
        travelledMeters += lengths[index]
        RouteSegment(
            from = previous.coordinate,
            to = next.coordinate,
            gapMs = (next.entry.startedAt - previous.entry.startedAt).coerceAtLeast(0L),
            opacity = routeOpacity(travelledMeters, totalMeters),
            startOpacity = startOpacity,
            endedAt = next.entry.startedAt,
        )
    }
}

fun buildRouteSegments(logs: List<LogEntry>): List<RouteSegment> = buildMovementSegments(logs)

fun coordinatePair(latitude: Double?, longitude: Double?): Pair<Double, Double>? {
    if (!hasUsableCoordinates(latitude, longitude)) return null
    return latitude?.let { lat -> longitude?.let { lon -> lat to lon } }
}
