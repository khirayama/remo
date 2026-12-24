package com.remo.app

import java.io.ByteArrayInputStream
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ImportLimitTest {
    @Test
    fun readsUtf8WithinTheLimit() {
        val input = "{\"entries\":[]}".toByteArray(Charsets.UTF_8)
        assertEquals("{\"entries\":[]}", readBoundedUtf8(ByteArrayInputStream(input), input.size))
    }

    @Test
    fun rejectsASingleByteOverTheLimit() {
        val input = ByteArray(9) { 'x'.code.toByte() }
        val error = runCatching { readBoundedUtf8(ByteArrayInputStream(input), 8) }.exceptionOrNull()
        assertTrue(error?.message?.contains("大きすぎます") == true)
    }

    @Test
    fun onlyTheAppsOwnExplanationIsShown() {
        val tooLarge = runCatching { readBoundedUtf8(ByteArrayInputStream(ByteArray(9)), 8) }.exceptionOrNull()!!
        assertTrue(importErrorMessage(tooLarge).contains("大きすぎます"))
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
    fun emptyInputIsReadAsEmpty() {
        assertEquals("", readBoundedUtf8(ByteArrayInputStream(ByteArray(0)), 8))
    }

    @Test
    fun importRejectsTooManyEvents() {
        val error = runCatching { validateImportEventCount(MAX_IMPORT_EVENTS + 1) }.exceptionOrNull()
        assertTrue(error?.message?.contains("多すぎます") == true)
    }

    @Test
    fun importAcceptsTheEventLimit() {
        validateImportEventCount(MAX_IMPORT_EVENTS)
    }
}
