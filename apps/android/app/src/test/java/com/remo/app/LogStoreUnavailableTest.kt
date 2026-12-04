package com.remo.app

import android.database.sqlite.SQLiteException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.util.UUID

/** A database that cannot be opened is reported, not a crash; the backup still sees the failure. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class LogStoreUnavailableTest {
    private fun unopenableStore(): LogStore {
        val context = RuntimeEnvironment.getApplication()
        val name = "rem-test-${UUID.randomUUID()}.db"
        // A directory where the database file belongs cannot be opened.
        context.getDatabasePath(name).mkdirs()
        return LogStore(context, databaseName = name)
    }

    @Test fun reloadReportsAnUnavailableDatabaseWithoutThrowing() = runBlocking {
        val store = unopenableStore()

        store.reload()

        assertFalse(store.storageAvailable)
    }

    @Test fun readsAndWritesStillFailSoNothingIsTakenForStored() {
        val store = unopenableStore()

        assertThrows(SQLiteException::class.java) { runBlocking { store.dirtyEntries(1) } }
        assertThrows(SQLiteException::class.java) {
            runBlocking { store.putPlace(NamedPlace(id = "p", name = "自宅", latitude = 33.5, longitude = 130.3, updatedAt = 1L)) }
        }
        assertEquals(7, runBlocking { ignoringDatabaseError(7) { store.rejectedCount() } })
    }
}
