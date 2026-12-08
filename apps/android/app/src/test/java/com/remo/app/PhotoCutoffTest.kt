package com.remo.app

import android.content.Context
import android.net.Uri
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class PhotoCutoffTest {
    private val context: Context get() = RuntimeEnvironment.getApplication()

    private fun photo(takenAt: Long) = LibraryPhoto(takenAt, Uri.EMPTY, takenAt, MediaType.PHOTO)

    @Test fun onlyPhotosTakenAfterTheDeletionAreImported() {
        val photos = listOf(photo(999), photo(1_000), photo(1_001))
        assertEquals(listOf(photo(1_001)), photosTakenAfter(photos, 1_000))
        assertEquals(photos, photosTakenAfter(photos, 0))
    }

    @Test fun theCutoffSurvivesClearingThePhotoIndexAndMovesWithTheNextDeletion() = runBlocking {
        PhotoLibrary.setDeletionCutoff(context, 1_000)
        PhotoLibrary.clearCache(context)
        assertEquals(1_000, PhotoLibrary.deletionCutoff(context))

        PhotoLibrary.setDeletionCutoff(context, 2_000)
        assertEquals(2_000, PhotoLibrary.deletionCutoff(context))
    }
}
