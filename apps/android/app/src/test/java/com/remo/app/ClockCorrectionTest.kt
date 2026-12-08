package com.remo.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

private const val HOUR = 3_600_000L
private const val BOOTED_AT = 1_790_000_000_000L

class ClockCorrectionTest {
    /** A record taken [monoMs] after boot by a device clock that was off by [error]. */
    private fun record(id: String, monoMs: Long, error: Long = 0L, basis: ClockBasis? = null, pending: Boolean = true, boot: String = "1") =
        ClockRecord(id, BOOTED_AT + monoMs + error, null, boot, monoMs, basis, pending)

    private fun anchor(monoMs: Long, boot: String = "1") = ClockAnchor(boot, monoMs, BOOTED_AT + monoMs)

    @Test fun anchoredBootRewritesOnlyPendingOpenRecords() {
        val records = listOf(
            record("open", 1_000L, -HOUR),
            record("inferred", 2_000L, -HOUR, ClockBasis.INFERRED),
            record("sent", 3_000L, -HOUR, pending = false),
            record("anchored", 4_000L, -HOUR, ClockBasis.ANCHORED),
            record("device", 5_000L, -HOUR, ClockBasis.DEVICE),
        )

        val rewrites = planClockCorrection(records, listOf(anchor(10_000L)), currentBoot = "1")

        assertEquals(listOf("open", "inferred"), rewrites.map(ClockRewrite::id))
        assertEquals(BOOTED_AT + 1_000L, rewrites.first().startedAt)
        assertEquals(BOOTED_AT + 1_000L - HOUR, rewrites.first().deviceStartedAt)
        assertEquals(ClockBasis.ANCHORED, rewrites.first().basis)
        assertEquals(HOUR, rewrites.first().shiftMs)
    }

    @Test fun sentRecordsAreEvidenceForABootWithoutAnchors() {
        // On its own the pending record looks like a steady clock; the sent ones show the jump.
        val records = listOf(
            record("a", 0L, pending = false),
            record("b", 600_000L, pending = false),
            record("c", 660_000L, -HOUR),
        )

        val rewrite = planClockCorrection(records, emptyList(), currentBoot = "2").single()

        assertEquals("c", rewrite.id)
        assertEquals(BOOTED_AT + 660_000L, rewrite.startedAt)
        assertEquals(ClockBasis.INFERRED, rewrite.basis)
    }

    @Test fun anInferredRecordIsSolvedFromItsDeviceTimeAgain() {
        val corrected = ClockRecord("a", BOOTED_AT + 1_000L, BOOTED_AT + 1_000L + HOUR, "1", 1_000L, ClockBasis.INFERRED, true)

        // The anchor says the device clock was right after all.
        val rewrite = planClockCorrection(listOf(corrected), listOf(ClockAnchor("1", 1_000L, BOOTED_AT + 1_000L + HOUR)), "2").single()

        assertEquals(BOOTED_AT + 1_000L + HOUR, rewrite.startedAt)
        assertNull(rewrite.deviceStartedAt)
    }

    @Test fun anUnchangedResultWritesNothing() {
        val records = listOf(ClockRecord("a", BOOTED_AT + 1_000L, BOOTED_AT, "1", 1_000L, ClockBasis.INFERRED, true), record("b", 0L, pending = false), record("c", 900_000L, pending = false))
        val first = planClockCorrection(records, emptyList(), "2")
        val settled = records.map { record -> first.firstOrNull { it.id == record.id }?.let { record.copy(startedAt = it.startedAt, deviceStartedAt = it.deviceStartedAt, basis = it.basis) } ?: record }

        assertTrue(planClockCorrection(settled, emptyList(), "2").isEmpty())
    }

    @Test fun theCurrentBootIsNotSettledBeforeItHasAnAnchor() {
        val records = listOf(record("current", 1_000L, boot = "2"), record("ended", 1_000L, boot = "1"))

        val rewrites = planClockCorrection(records, emptyList(), currentBoot = "2")

        assertEquals(listOf("ended"), rewrites.map(ClockRewrite::id))
        assertEquals(ClockBasis.DEVICE, rewrites.single().basis)
    }

    @Test fun captureUsesTheAnchorOfTheCurrentBootOnly() {
        val anchors = listOf(anchor(5_000L, boot = "1"))

        assertEquals(CaptureTime(BOOTED_AT + 6_000L, BOOTED_AT + 6_000L - HOUR, ClockBasis.ANCHORED), captureTime(BOOTED_AT + 6_000L - HOUR, "1", 6_000L, anchors))
        assertEquals(CaptureTime(BOOTED_AT + 6_100L, null, ClockBasis.ANCHORED), captureTime(BOOTED_AT + 6_100L, "1", 6_000L, anchors))
        assertEquals(CaptureTime(123L, null, null), captureTime(123L, "2", 6_000L, anchors))
        assertEquals(CaptureTime(123L, null, null), captureTime(123L, null, 6_000L, anchors))
    }

    @Test fun anchorsComeFromTheMidpointOfAQuickResponse() {
        assertEquals(ClockAnchor("1", 1_500L, 99_000L), responseAnchor("1", 1_000L, 2_000L, "99000", 50_000L))
        assertEquals(ClockAnchor("1", 1_500L, 50_500L), responseAnchor("1", 1_000L, 2_000L, null, 50_000L))
        assertNull(responseAnchor("1", 1_000L, 2_000L, null, 0L))
        assertNull(responseAnchor(null, 1_000L, 2_000L, "99000", 0L))
        assertEquals(6_000L, responseAnchor("1", 1_000L, 11_000L, "99000", 0L)?.monoMs)
        assertNull(responseAnchor("1", 1_000L, 11_001L, "99000", 0L))
    }
}
