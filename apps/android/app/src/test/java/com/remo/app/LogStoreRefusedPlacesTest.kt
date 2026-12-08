package com.remo.app

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.util.UUID

/** Places and corrections the server refused: not sent again, and counted until they change and are accepted. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class LogStoreRefusedPlacesTest {
    private val context: Context get() = RuntimeEnvironment.getApplication()

    private fun name() = "rem-test-${UUID.randomUUID()}.db"
    private fun store(name: String = name()) = LogStore(context, databaseName = name)

    private fun place(id: String, updatedAt: Long = 1_000L) = NamedPlace(id = id, name = "自宅", latitude = 33.5, longitude = 130.3, updatedAt = updatedAt)

    private fun correction(id: String) = TimelineCorrection(id = id, kind = TimelineCorrectionKind.NOT_STAY, startedAt = 1_000L, endedAt = 2_000L, createdAt = 1L, source = CorrectionSource.APP)

    @Test fun aRefusedVersionIsNotResentAndStaysCountedAfterReopening() = runBlocking {
        val database = name()
        val first = store(database)
        first.putPlace(place("kept"))
        first.putPlace(place("refused"))
        first.putCorrection(correction("c"))
        first.markPlacesSynced(first.dirtyPlaces(), setOf("refused"))
        first.markCorrectionsSynced(first.dirtyCorrections(10), setOf("c"))
        first.close()

        val reopened = store(database)
        assertTrue(reopened.dirtyPlaces().isEmpty())
        assertTrue(reopened.dirtyCorrections(10).isEmpty())
        assertEquals(2, reopened.rejectedCount())
        assertFalse(reopened.hasPendingChanges)
    }

    @Test fun aChangeSendsItAgainAndAcceptanceStopsCountingIt() = runBlocking {
        val store = store()
        store.putPlace(place("p"))
        store.putCorrection(correction("c"))
        store.markPlacesSynced(store.dirtyPlaces(), setOf("p"))
        store.markCorrectionsSynced(store.dirtyCorrections(10), setOf("c"))

        store.putPlace(place("p", updatedAt = 2_000L))
        store.putCorrection(correction("c").copy(deleted = true))
        assertEquals(1, store.dirtyPlaces().size)
        assertEquals(1, store.dirtyCorrections(10).size)
        store.markPlacesSynced(store.dirtyPlaces())
        store.markCorrectionsSynced(store.dirtyCorrections(10))

        assertEquals(0, store.rejectedCount())
    }

    @Test fun anEditMadeWhileSendingIsNotMarkedRefused() = runBlocking {
        val store = store()
        store.putPlace(place("p"))
        val sent = store.dirtyPlaces()
        store.putPlace(place("p", updatedAt = 2_000L))

        store.markPlacesSynced(sent, setOf("p"))

        assertEquals(0, store.rejectedCount())
        assertEquals(1, store.dirtyPlaces().size)
    }

    @Test fun anotherAccountReceivesRefusedItemsAgain() = runBlocking {
        val store = store()
        store.claim("first")
        store.putPlace(place("p"))
        store.markPlacesSynced(store.dirtyPlaces(), setOf("p"))

        store.claim("second")

        assertEquals(0, store.rejectedCount())
        assertEquals(1, store.dirtyPlaces().size)
    }

    @Test fun aNewerPlaceFromTheBackupReplacesTheRefusedOne() = runBlocking {
        val store = store()
        store.putPlace(place("p"))
        store.markPlacesSynced(store.dirtyPlaces(), setOf("p"))

        store.applyRemotePlaces(listOf(place("p", updatedAt = 2_000L)))

        assertEquals(0, store.rejectedCount())
    }

    @Test fun version6DatabaseGainsTheMarker() = runBlocking {
        val database = name()
        context.openOrCreateDatabase(database, Context.MODE_PRIVATE, null).use { createVersion6(it) }

        val store = store(database)
        assertEquals(listOf(place("p")), store.dirtyPlaces())
        store.markPlacesSynced(store.dirtyPlaces(), setOf("p"))
        store.markCorrectionsSynced(store.dirtyCorrections(10), setOf("c"))

        assertEquals(2, store.rejectedCount())
    }

    private fun createVersion6(db: SQLiteDatabase) {
        db.execSQL("CREATE TABLE entries (id TEXT PRIMARY KEY NOT NULL, started_at INTEGER NOT NULL, latitude REAL, longitude REAL, original_latitude REAL, original_longitude REAL, location_source TEXT, auto_placement_disabled INTEGER NOT NULL DEFAULT 0, accuracy_meters REAL, media_type TEXT, photo_count INTEGER NOT NULL DEFAULT 0, source TEXT NOT NULL, updated_at INTEGER NOT NULL, synced_epoch INTEGER NOT NULL DEFAULT 0, rejected_message TEXT)")
        db.execSQL("CREATE TABLE deleted (id TEXT PRIMARY KEY NOT NULL, synced INTEGER NOT NULL DEFAULT 0, deleted_at INTEGER, started_at INTEGER, source TEXT)")
        db.execSQL("CREATE TABLE dirty_days (day TEXT PRIMARY KEY NOT NULL, token INTEGER NOT NULL)")
        db.execSQL("CREATE TABLE places (id TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL, latitude REAL NOT NULL, longitude REAL NOT NULL, updated_at INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0, synced_epoch INTEGER NOT NULL DEFAULT 0, radius_meters REAL, anchors TEXT, merged_into TEXT)")
        db.execSQL("CREATE TABLE metadata (name TEXT PRIMARY KEY NOT NULL, value TEXT)")
        db.execSQL("CREATE TABLE corrections (id TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, started_at INTEGER NOT NULL, ended_at INTEGER NOT NULL, created_at INTEGER NOT NULL, source TEXT NOT NULL, deleted INTEGER NOT NULL DEFAULT 0, synced_epoch INTEGER NOT NULL DEFAULT 0)")
        db.execSQL("INSERT INTO places (id, name, latitude, longitude, updated_at) VALUES ('p', '自宅', 33.5, 130.3, 1000)")
        db.execSQL("INSERT INTO corrections (id, kind, started_at, ended_at, created_at, source) VALUES ('c', '${TimelineCorrectionKind.NOT_STAY.wireValue}', 1000, 2000, 1, '${CorrectionSource.APP.wireValue}')")
        db.version = 6
    }
}
