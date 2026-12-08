package com.remo.app

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.ByteArrayOutputStream
import java.util.UUID

private const val DAY = 86_400_000L
private const val BOOTED_AT = 1_790_000_000_000L

/** The device clock correction against the stored records. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class LogStoreClockTest {
    private val context: Context get() = RuntimeEnvironment.getApplication()

    private fun name() = "rem-test-${UUID.randomUUID()}.db"
    private fun store(name: String = name()) = LogStore(context, databaseName = name)

    /** A fix taken [monoMs] after boot by a device clock that was off by [error]. */
    private fun fix(id: String, monoMs: Long, error: Long = 0L, boot: String = "1") = LogEntry(
        id = id, startedAt = BOOTED_AT + monoMs + error, latitude = 33.5, longitude = 130.3, updatedAt = 1_000L,
        clockBoot = boot, clockMonoMs = monoMs,
    )

    private fun anchor(monoMs: Long, boot: String = "1") = ClockAnchor(boot, monoMs, BOOTED_AT + monoMs)

    @Test fun correctionMovesPendingRecordsAndMarksBothDays() = runBlocking {
        val store = store()
        val sent = fix("sent", 1_000L, -3 * DAY)
        val pending = fix("pending", 2_000L, -3 * DAY)
        store.add(sent)
        store.markSynced(listOf(sent))
        store.add(pending)
        store.clearDirtyDays(store.dirtyDays())
        assertTrue(store.hasClockCandidates())
        store.saveClockAnchor(anchor(5_000L))
        val revision = store.revision

        val summary = store.correctClock(currentBoot = "1")

        assertEquals(ClockCorrectionSummary(1, 3 * DAY, mapOf("anchored" to 1)), summary)
        val moved = pending.copy(startedAt = BOOTED_AT + 2_000L, deviceStartedAt = pending.startedAt, clockBasis = ClockBasis.ANCHORED)
        assertEquals(moved, store.entry("pending"))
        assertEquals(sent, store.entry("sent"))
        assertEquals(setOf(dayKey(pending.startedAt), dayKey(moved.startedAt)), store.dirtyDays().map(DirtyDay::day).toSet())
        assertTrue(store.revision > revision)
        assertEquals(listOf(moved), store.dirtyEntries(10))
        assertFalse(store.hasClockCandidates())
        assertNull(store.correctClock(currentBoot = "1"))
        store.close()
    }

    @Test fun aMovedRecordTheServerRefusedIsSentAgain() = runBlocking {
        val store = store()
        val refused = fix("refused", 1_000L, 3 * DAY)
        store.add(refused)
        store.markSynced(listOf(refused), mapOf("refused" to "startedAt is in the future"))
        store.saveClockAnchor(anchor(5_000L))

        store.correctClock(currentBoot = "1")

        assertEquals(0, store.rejectedCount())
        assertEquals(listOf("refused"), store.dirtyEntries(10).map(LogEntry::id))
        store.close()
    }

    @Test fun sentRecordsOfABootWithoutAnchorsAreEvidence() = runBlocking {
        val store = store()
        val first = fix("first", 0L)
        val second = fix("second", 600_000L)
        store.add(first)
        store.add(second)
        store.markSynced(listOf(first, second))
        store.add(fix("late", 660_000L, -DAY))

        store.correctClock(currentBoot = "2")

        assertEquals(BOOTED_AT + 660_000L, store.entry("late")?.startedAt)
        assertEquals(ClockBasis.INFERRED, store.entry("late")?.clockBasis)
        assertEquals(first, store.entry("first"))
        // An inferred record stays open until it is sent.
        assertTrue(store.hasClockCandidates())
        store.markSynced(store.dirtyEntries(10))
        assertFalse(store.hasClockCandidates())
        store.close()
    }

    @Test fun anchorsAreTrimmedPerBootAndDroppedWithoutPendingRecords() = runBlocking {
        val name = name()
        val store = store(name)
        store.add(fix("waiting", 1L, boot = "1"))
        val done = fix("done", 1L, boot = "2")
        store.add(done)
        store.saveClockAnchor(anchor(1L, boot = "1"))
        store.saveClockAnchor(anchor(1L, boot = "2"))
        store.markSynced(listOf(done))
        (1L..25L).forEach { store.saveClockAnchor(anchor(it * 100, boot = "3")) }

        val kept = store.clockAnchors.groupBy(ClockAnchor::boot)
        assertEquals(setOf("1", "3"), kept.keys)
        assertEquals((6L..25L).map { it * 100 }, kept.getValue("3").map(ClockAnchor::monoMs).sorted())
        store.close()
        val reopened = store(name)
        reopened.reload()
        assertEquals(21, reopened.clockAnchors.size)
        reopened.close()
    }

    @Test fun version7GainsTheClockColumnsAndKeepsItsRecords() = runBlocking {
        val name = name()
        val old = object : SQLiteOpenHelper(context, name, null, 7) {
            override fun onCreate(db: SQLiteDatabase) {
                db.execSQL("CREATE TABLE entries (id TEXT PRIMARY KEY NOT NULL, started_at INTEGER NOT NULL, latitude REAL, longitude REAL, original_latitude REAL, original_longitude REAL, location_source TEXT, auto_placement_disabled INTEGER NOT NULL DEFAULT 0, accuracy_meters REAL, media_type TEXT, photo_count INTEGER NOT NULL DEFAULT 0, source TEXT NOT NULL, updated_at INTEGER NOT NULL, synced_epoch INTEGER NOT NULL DEFAULT 0, rejected_message TEXT)")
                db.execSQL("CREATE INDEX entries_time ON entries(started_at)")
                db.execSQL("CREATE INDEX entries_sync ON entries(synced_epoch)")
                db.execSQL("CREATE TABLE deleted (id TEXT PRIMARY KEY NOT NULL, synced INTEGER NOT NULL DEFAULT 0, deleted_at INTEGER, started_at INTEGER, source TEXT)")
                db.execSQL("CREATE TABLE dirty_days (day TEXT PRIMARY KEY NOT NULL, token INTEGER NOT NULL)")
                db.execSQL("CREATE TABLE places (id TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL, latitude REAL NOT NULL, longitude REAL NOT NULL, updated_at INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0, synced_epoch INTEGER NOT NULL DEFAULT 0, radius_meters REAL, anchors TEXT, merged_into TEXT, rejected_epoch INTEGER NOT NULL DEFAULT 0)")
                db.execSQL("CREATE TABLE metadata (name TEXT PRIMARY KEY NOT NULL, value TEXT)")
                db.execSQL("CREATE TABLE corrections (id TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, started_at INTEGER NOT NULL, ended_at INTEGER NOT NULL, created_at INTEGER NOT NULL, source TEXT NOT NULL, deleted INTEGER NOT NULL DEFAULT 0, synced_epoch INTEGER NOT NULL DEFAULT 0, rejected_epoch INTEGER NOT NULL DEFAULT 0)")
                db.execSQL("INSERT INTO metadata(name) VALUES ('legacy_imported')")
                db.execSQL("INSERT INTO entries (id, started_at, latitude, longitude, source, updated_at) VALUES ('old', 100, 33.5, 130.3, 'location', 150)")
            }
            override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) = Unit
        }
        old.writableDatabase
        old.close()

        val store = store(name)

        assertEquals(LogEntry(id = "old", startedAt = 100, latitude = 33.5, longitude = 130.3, updatedAt = 150), store.entry("old"))
        val added = fix("new", 1_000L).copy(deviceStartedAt = 5L, clockBasis = ClockBasis.ANCHORED)
        store.add(added)
        store.saveClockAnchor(anchor(1_000L))
        assertEquals(added, store.entry("new"))
        assertEquals(listOf(anchor(1_000L)), store.clockAnchors)
        store.close()
    }

    @Test fun deviceStartedAtTravelsThroughUploadDownloadAndExport() = runBlocking {
        val store = store()
        val corrected = fix("corrected", 1_000L).copy(deviceStartedAt = BOOTED_AT - DAY, clockBasis = ClockBasis.ANCHORED)
        store.add(corrected)

        val payload = ApiClient.eventPayload(corrected)
        assertEquals(BOOTED_AT - DAY, payload.getLong("deviceStartedAt"))
        assertFalse(payload.has("clockBoot"))
        assertFalse(ApiClient.eventPayload(fix("plain", 1L)).has("deviceStartedAt"))
        // What comes back from the server or a file has no clock fields.
        val travelled = corrected.copy(clockBoot = null, clockMonoMs = null, clockBasis = null)
        assertEquals(travelled, ApiClient.decodeEvent(payload))

        val output = ByteArrayOutputStream()
        val day = dayKey(corrected.startedAt)
        writeTimelineExport(output, store, day, day)
        assertEquals(listOf(travelled), decodeTimelineImport(output.toString("UTF-8"), importedAt = 0L))
        store.close()
    }
}
