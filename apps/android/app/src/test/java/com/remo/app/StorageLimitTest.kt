package com.remo.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class StorageLimitTest {
    @Test fun aFullAccountLeavesTheUploadPending() {
        assertTrue(withinStorageLimit { })
        assertFalse(withinStorageLimit { throw ApiException(507, "full", "storage_limit") })
    }

    @Test fun otherFailuresAreThrown() {
        listOf(ApiException(507, "other", "internal_error"), ApiException(500, "down", "storage_limit"), ApiException(401, "no", "unauthorized")).forEach { error ->
            assertThrows(ApiException::class.java) { withinStorageLimit { throw error } }
        }
    }

    @Test fun aRefusalWithoutAnIdIsFoundByItsPosition() {
        val rejected = listOf(BatchRejection("place", 1, null, null), BatchRejection("place", 0, "a", null), BatchRejection("place", 9, null, null))
        assertEquals(setOf("a", "b"), refusedIds(rejected, listOf("a", "b")))
    }
}
