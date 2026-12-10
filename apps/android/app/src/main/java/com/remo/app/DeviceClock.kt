package com.remo.app

import kotlin.math.abs

// Recovers the time of location samples recorded while the device clock was
// wrong (docs/device-clock.md). A port of the reference implementation,
// apps/web/src/device-clock.ts: it has to produce
// shared/fixtures/clock/cases.expected.json.

/** Below this difference the device clock is trusted and a record is left alone. */
const val CLOCK_JUMP_THRESHOLD_MS = 60_000L

data class ClockSample(
    val id: String,
    /** What the device clock said when the fix was taken (UTC ms). */
    val deviceStartedAt: Long,
    /** Boot session: monotonic times are only comparable within one. */
    val boot: String,
    /** Monotonic time of the fix in its boot session (ms since boot, includes sleep). */
    val monoMs: Long,
)

data class ClockAnchor(
    val boot: String,
    val monoMs: Long,
    /** Server time (UTC ms) at monoMs. */
    val serverMs: Long,
)

enum class ClockBasis(val wireValue: String) {
    ANCHORED("anchored"),
    INFERRED("inferred"),
    DEVICE("device"),
}

fun clockBasis(value: String?): ClockBasis? = ClockBasis.entries.firstOrNull { it.wireValue == value }

data class CorrectedTime(
    val id: String,
    /** The time to store as startedAt. */
    val startedAt: Long,
    val basis: ClockBasis,
)

/** The lower of the two middle values for an even count. */
private fun median(values: List<Long>): Long = values.sorted()[(values.size - 1) / 2]

private fun chooseTime(sample: ClockSample, estimate: Long): Long =
    if (abs(estimate - sample.deviceStartedAt) < CLOCK_JUMP_THRESHOLD_MS) sample.deviceStartedAt else estimate

/** The anchor whose monotonic time is closest to monoMs; the later one on a tie. */
fun nearestAnchor(anchors: List<ClockAnchor>, monoMs: Long): ClockAnchor? {
    var best: ClockAnchor? = null
    for (anchor in anchors) {
        if (best == null) {
            best = anchor
            continue
        }
        val distance = abs(anchor.monoMs - monoMs)
        val bestDistance = abs(best.monoMs - monoMs)
        if (distance < bestDistance || (distance == bestDistance && anchor.monoMs > best.monoMs)) best = anchor
    }
    return best
}

/** The time of one sample from an anchor of its own boot session. */
fun anchoredTime(sample: ClockSample, anchor: ClockAnchor): Long =
    chooseTime(sample, sample.monoMs + (anchor.serverMs - anchor.monoMs))

private val byMonotonicTime = compareBy<ClockSample>({ it.monoMs }, { it.id })

private fun inferBoot(samples: List<ClockSample>): List<CorrectedTime> {
    val ordered = samples.sortedWith(byMonotonicTime)
    val segments = mutableListOf<MutableList<ClockSample>>()
    var previousOffset: Long? = null
    for (sample in ordered) {
        val offset = sample.deviceStartedAt - sample.monoMs
        if (previousOffset == null || abs(offset - previousOffset) >= CLOCK_JUMP_THRESHOLD_MS) segments.add(mutableListOf())
        segments.last().add(sample)
        previousOffset = offset
    }
    if (segments.size <= 1) return ordered.map { CorrectedTime(it.id, it.deviceStartedAt, ClockBasis.DEVICE) }
    fun span(segment: List<ClockSample>) = segment.last().monoMs - segment.first().monoMs
    // Later segments come later in the list, so >= keeps the later one on a full tie.
    var reference = segments.first()
    for (segment in segments.drop(1)) {
        if (span(segment) > span(reference) || (span(segment) == span(reference) && segment.size >= reference.size)) reference = segment
    }
    val referenceOffset = median(reference.map { it.deviceStartedAt - it.monoMs })
    return ordered.map { CorrectedTime(it.id, chooseTime(it, it.monoMs + referenceOffset), ClockBasis.INFERRED) }
}

/**
 * The time to store for each sample, by boot session: from the nearest server
 * anchor when the session has one, otherwise from the longest stretch in which
 * the device clock ran steadily against the monotonic clock.
 * Returns one result per sample, ordered by boot and then monotonic time.
 */
fun correctDeviceClock(samples: List<ClockSample>, anchors: List<ClockAnchor>): List<CorrectedTime> {
    val samplesByBoot = samples.groupBy(ClockSample::boot)
    val anchorsByBoot = anchors.groupBy(ClockAnchor::boot)
    return samplesByBoot.keys.sorted().flatMap { boot ->
        val bootSamples = samplesByBoot.getValue(boot)
        val bootAnchors = anchorsByBoot[boot] ?: return@flatMap inferBoot(bootSamples)
        bootSamples.sortedWith(byMonotonicTime).map {
            CorrectedTime(it.id, anchoredTime(it, nearestAnchor(bootAnchors, it.monoMs)!!), ClockBasis.ANCHORED)
        }
    }
}
