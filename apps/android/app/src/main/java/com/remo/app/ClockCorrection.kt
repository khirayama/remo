package com.remo.app

import kotlin.math.abs

// When and to which records the device clock correction of DeviceClock.kt is
// applied (docs/device-clock.md). Kept free of Android so it can be tested.

/** The newest anchors kept for one boot session. */
const val MAX_CLOCK_ANCHORS_PER_BOOT = 20

/** A slower response could put its anchor off by more than 5 seconds. */
private const val MAX_ANCHOR_ROUND_TRIP_MS = 10_000L

/** The HTTP Date header has whole seconds; this centres the error. */
private const val DATE_HEADER_ROUNDING_MS = 500L

/**
 * The anchor a response gives, or null when it cannot be trusted. [sentMs] and
 * [receivedMs] are monotonic times; [dateHeaderMs] is 0 without a Date header.
 */
internal fun responseAnchor(boot: String?, sentMs: Long, receivedMs: Long, serverTimeHeader: String?, dateHeaderMs: Long): ClockAnchor? {
    if (boot == null || receivedMs - sentMs > MAX_ANCHOR_ROUND_TRIP_MS) return null
    val serverMs = serverTimeHeader?.trim()?.toLongOrNull()?.takeIf { it > 0L }
        ?: dateHeaderMs.takeIf { it > 0L }?.let { it + DATE_HEADER_ROUNDING_MS }
        ?: return null
    return ClockAnchor(boot, sentMs + (receivedMs - sentMs) / 2, serverMs)
}

/** The times to store for a record. [deviceStartedAt] is set only when it differs from [startedAt]. */
internal data class CaptureTime(val startedAt: Long, val deviceStartedAt: Long?, val basis: ClockBasis?)

/** The time of a fix taken now; without an anchor of this boot session the device time stands until the next sync. */
internal fun captureTime(deviceTime: Long, boot: String?, monoMs: Long, anchors: List<ClockAnchor>): CaptureTime {
    val anchor = boot?.let { nearestAnchor(anchors.filter { anchor -> anchor.boot == it }, monoMs) }
        ?: return CaptureTime(deviceTime, null, null)
    val startedAt = anchoredTime(ClockSample("", deviceTime, anchor.boot, monoMs), anchor)
    return CaptureTime(startedAt, deviceTime.takeIf { it != startedAt }, ClockBasis.ANCHORED)
}

/** A stored record that carries clock fields. [pending] means it still has to be uploaded. */
internal data class ClockRecord(
    val id: String,
    val startedAt: Long,
    val deviceStartedAt: Long?,
    val boot: String,
    val monoMs: Long,
    val basis: ClockBasis?,
    val pending: Boolean,
) {
    /** A record that was sent keeps its time: moving it would leave a copy in the server's old chunk. */
    val correctable: Boolean get() = pending && (basis == null || basis == ClockBasis.INFERRED)
}

internal data class ClockRewrite(
    val id: String,
    val previousStartedAt: Long,
    val startedAt: Long,
    val deviceStartedAt: Long?,
    val basis: ClockBasis,
) {
    val shiftMs: Long get() = abs(startedAt - previousStartedAt)
}

/**
 * The records whose stored time or basis changes. [records] holds the
 * correctable records and, for a boot session without anchors, every record of
 * that session as evidence.
 */
internal fun planClockCorrection(records: List<ClockRecord>, anchors: List<ClockAnchor>, currentBoot: String?): List<ClockRewrite> {
    // The current session gets an anchor with the next quick response. Settling
    // it as `device` before that would keep it from ever being solved again.
    val waiting = currentBoot?.takeIf { boot -> anchors.none { it.boot == boot } }
    val byId = records.filter { it.boot != waiting }.associateBy(ClockRecord::id)
    val samples = byId.values.map { ClockSample(it.id, it.deviceStartedAt ?: it.startedAt, it.boot, it.monoMs) }
    val deviceTimes = samples.associate { it.id to it.deviceStartedAt }
    return correctDeviceClock(samples, anchors).mapNotNull { result ->
        val record = byId.getValue(result.id)
        if (!record.correctable) return@mapNotNull null
        val deviceStartedAt = deviceTimes.getValue(result.id).takeIf { it != result.startedAt }
        if (result.startedAt == record.startedAt && deviceStartedAt == record.deviceStartedAt && result.basis == record.basis) return@mapNotNull null
        ClockRewrite(record.id, record.startedAt, result.startedAt, deviceStartedAt, result.basis)
    }
}
