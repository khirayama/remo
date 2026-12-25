package com.remo.app

import java.util.UUID
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ImportTest {
    @Test
    fun onlyTheAppsOwnExplanationIsShown() {
        assertEquals("RemoのJSONファイルではありません", importErrorMessage(runCatching { decodeTimelineArchive("x") }.exceptionOrNull()!!))
        assertEquals("インポートに失敗しました", importErrorMessage(java.io.FileNotFoundException("open failed: ENOENT")))
        assertEquals("インポートに失敗しました", importErrorMessage(SecurityException("Permission Denial")))
    }

    @Test
    fun aRefusedDeletionSaysWhy() {
        assertTrue(deletionErrorMessage(ApiException(401, "unauthorized")).contains("有効期限"))
        assertTrue(deletionErrorMessage(java.io.IOException("timeout")).contains("接続できない"))
        assertTrue(deletionErrorMessage(ApiException(503, "unavailable")).contains("接続できない"))
        assertEquals("記録を削除できませんでした", deletionErrorMessage(RuntimeException("disk I/O error")))
    }

    @Test
    fun aLongDocumentIsStoredRecordByRecord() = runBlocking {
        val store = store()
        val count = 5_001
        val imported = importTimeline(store, importedAt = 10L) { document(count).byteInputStream() }
        assertEquals(ImportedTimeline(count, 1_790_000_000_000L + count - 1), imported)
        assertEquals(count, store.count())
        assertEquals(listOf("home"), store.places().map(NamedPlace::id))
    }

    @Test
    fun aDamagedDocumentStoresNothing() = runBlocking {
        val store = store()
        val whole = document(3_000)
        for (damaged in listOf(whole.dropLast(200), whole.replace("\"schemaVersion\": 1", "\"schemaVersion\": 2"), "[]", "{\"schemaVersion\": 1, \"events\": 5}", "")) {
            val error = runCatching { importTimeline(store) { damaged.byteInputStream() } }.exceptionOrNull()
            assertTrue("$error", error is IllegalArgumentException)
        }
        assertEquals(0, store.count())
    }

    private fun store() = LogStore(RuntimeEnvironment.getApplication(), databaseName = "rem-test-${UUID.randomUUID()}.db")

    /** The version comes last, as a client may write its keys in any order. */
    private fun document(count: Int) = buildString {
        append("{\"range\": {\"from\": null}, \"events\": [")
        repeat(count) { index ->
            if (index > 0) append(',')
            append("{\"id\": \"e$index\", \"startedAt\": ${1_790_000_000_000L + index}, \"latitude\": 35.5, \"longitude\": 139.5, \"source\": \"location\"}")
        }
        append("], \"places\": [{\"id\": \"home\", \"name\": \"Home\", \"latitude\": 35.5, \"longitude\": 139.5}], \"schemaVersion\": 1}")
    }
}
