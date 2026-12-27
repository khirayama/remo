package com.remo.app

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.util.UUID

/** Which videos are finished, per account, and the upgrade that adds the table. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class PhotoIndexVideoTest {
    private val context: Context get() = RuntimeEnvironment.getApplication()
    private fun name() = "photo-test-${UUID.randomUUID()}.db"

    @Test fun finishedVideosAreKeptPerAccountAndKindUntilCleared() {
        val name = name()
        PhotoIndexStore(context, name).apply {
            finishVideo("a", PhotoIndexStore.VIDEO_FRAMES, "marker")
            finishVideo("a", PhotoIndexStore.VIDEO_FRAMES, "marker")
        }
        val store = PhotoIndexStore(context, name)
        assertEquals(setOf("marker"), store.finishedVideos("a", PhotoIndexStore.VIDEO_FRAMES))
        assertTrue(store.finishedVideos("a", PhotoIndexStore.VIDEO_CLIP).isEmpty())
        assertTrue(store.finishedVideos("b", PhotoIndexStore.VIDEO_FRAMES).isEmpty())
        store.clear()
        assertTrue(store.finishedVideos("a", PhotoIndexStore.VIDEO_FRAMES).isEmpty())
    }

    @Test fun anExistingIndexGainsTheVideoTableAndKeepsItsUploads() {
        val name = name()
        context.openOrCreateDatabase(name, Context.MODE_PRIVATE, null).use { db: SQLiteDatabase ->
            db.execSQL("CREATE TABLE photos (id INTEGER PRIMARY KEY NOT NULL, taken_at INTEGER NOT NULL, media_type TEXT NOT NULL, modified_at INTEGER NOT NULL, size INTEGER NOT NULL, latitude REAL, longitude REAL, event_id TEXT)")
            db.execSQL("CREATE TABLE metadata (name TEXT PRIMARY KEY NOT NULL, value TEXT)")
            db.execSQL("CREATE TABLE uploads (account TEXT NOT NULL, marker TEXT NOT NULL, digest TEXT, PRIMARY KEY (account, marker))")
            db.execSQL("CREATE TABLE manifest_pending (event_id TEXT PRIMARY KEY NOT NULL)")
            db.execSQL("CREATE TABLE archived (asset_id INTEGER PRIMARY KEY NOT NULL, event_id TEXT NOT NULL, taken_at INTEGER NOT NULL, latitude REAL, longitude REAL, media_type TEXT NOT NULL, digest TEXT NOT NULL)")
            db.execSQL("INSERT INTO uploads VALUES ('a', '1:2:3:event', 'digest')")
            db.version = 3
        }
        val store = PhotoIndexStore(context, name)
        assertEquals(mapOf("1:2:3:event" to "digest"), store.uploadedMarkers("a"))
        store.finishVideo("a", PhotoIndexStore.VIDEO_CLIP, "marker")
        assertEquals(setOf("marker"), store.finishedVideos("a", PhotoIndexStore.VIDEO_CLIP))
    }
}
