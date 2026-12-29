package com.remo.app

import android.view.KeyEvent
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.assertIsNotSelected
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isFocused
import androidx.compose.ui.test.isHeading
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.performSemanticsAction
import androidx.test.core.app.ActivityScenario
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.runBlocking
import org.junit.Rule
import org.junit.Test

class AccessibilityInstrumentedTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val instrumentation = InstrumentationRegistry.getInstrumentation()

    private fun press(keyCode: Int, meta: Int = 0) {
        val time = android.os.SystemClock.uptimeMillis()
        for (action in listOf(KeyEvent.ACTION_DOWN, KeyEvent.ACTION_UP)) {
            instrumentation.sendKeySync(KeyEvent(time, time, action, keyCode, 0, meta))
        }
        compose.waitForIdle()
    }

    private fun waitFor(matcher: SemanticsMatcher) =
        compose.waitUntil(30_000) { compose.onAllNodes(matcher).fetchSemanticsNodes().isNotEmpty() }

    @Test fun rowsHeadingsAndShortcuts() {
        val context = instrumentation.targetContext
        // Clears the records, so only under -PapplicationId=com.remo.app.optimization.
        org.junit.Assume.assumeTrue(context.packageName.endsWith(".optimization"))
        AutomaticCaptureService.setEnabled(context, false)
        val today = dayKey(System.currentTimeMillis())
        val yesterday = shiftDay(today, -1)
        val start = parseDate(yesterday).timeInMillis + 9 * 3_600_000L
        val store = LogStore.get(context)
        runBlocking {
            store.reload()
            store.clearAll()
            // An hour at one place, a walk, and an hour at another.
            store.importAll((0 until 150).map { index ->
                val latitude = 35.68 + (index - 60).coerceIn(0, 30) * 0.0004
                LogEntry(id = "a11y-$index", startedAt = start + index * 60_000L, latitude = latitude, longitude = 139.76, accuracyMeters = 5.0, updatedAt = start)
            } + LogEntry(id = "a11y-photo", startedAt = start + 10 * 60_000L, latitude = 35.68, longitude = 139.76, source = EventSource.PHOTO, photoCount = 3, updatedAt = start))
        }
        ActivityScenario.launch(MainActivity::class.java).use {
            waitFor(hasContentDescription(formatDayTitle(today), substring = true) and SemanticsMatcher("no action") { node -> !hasClickAction().matches(node) })
            press(KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.META_CTRL_ON or KeyEvent.META_CTRL_LEFT_ON)
            waitFor(hasText(formatDayTitle(yesterday)) and isHeading())
            // The new day and its summary are announced once it has loaded.
            waitFor(hasContentDescription(formatDayTitle(yesterday), substring = true) and SemanticsMatcher.keyIsDefined(SemanticsProperties.LiveRegion))

            val row = hasContentDescription(tr("滞在") + tr("、"), substring = true) and hasClickAction()
            waitFor(row)
            compose.onAllNodes(row).onFirst()
                .assert(SemanticsMatcher.expectValue(SemanticsProperties.Role, Role.Button))
                .assertIsNotSelected()
                .performSemanticsAction(SemanticsActions.OnClick)
            compose.onAllNodes(row).onFirst().assertIsSelected()

            val photos = hasContentDescription(mediaSummary(3, 0), substring = true) and hasClickAction()
            waitFor(photos)
            compose.onAllNodes(photos).onFirst().performSemanticsAction(SemanticsActions.OnClick)
            val sheet = hasText(tr("写真と動画")) and isHeading()
            waitFor(sheet)
            // With focus inside, the sheet's window would spend Escape on moving it.
            press(KeyEvent.KEYCODE_TAB)
            press(KeyEvent.KEYCODE_TAB)
            waitFor(isFocused())
            press(KeyEvent.KEYCODE_ESCAPE)
            compose.waitUntil(30_000) { compose.onAllNodes(sheet).fetchSemanticsNodes().isEmpty() }

            press(KeyEvent.KEYCODE_COMMA, KeyEvent.META_CTRL_ON or KeyEvent.META_CTRL_LEFT_ON)
            waitFor(hasText(tr("設定")) and isHeading())
            press(KeyEvent.KEYCODE_ESCAPE)
            waitFor(hasText(formatDayTitle(yesterday)) and isHeading())
        }
    }
}
