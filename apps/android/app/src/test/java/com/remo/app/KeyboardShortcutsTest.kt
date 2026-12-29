package com.remo.app

import android.view.KeyEvent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class KeyboardShortcutsTest {
    private fun ctrl(keyCode: Int, alt: Boolean = false, shift: Boolean = false, meta: Boolean = false) =
        shortcutFor(keyCode, ctrl = true, alt = alt, shift = shift, meta = meta)

    @Test
    fun ctrlKeysMapToTheirActions() {
        assertEquals(Shortcut.PREVIOUS_DAY, ctrl(KeyEvent.KEYCODE_DPAD_LEFT))
        assertEquals(Shortcut.NEXT_DAY, ctrl(KeyEvent.KEYCODE_DPAD_RIGHT))
        assertEquals(Shortcut.PREVIOUS_WEEK, ctrl(KeyEvent.KEYCODE_DPAD_LEFT, alt = true))
        assertEquals(Shortcut.NEXT_WEEK, ctrl(KeyEvent.KEYCODE_DPAD_RIGHT, alt = true))
        assertEquals(Shortcut.TODAY, ctrl(KeyEvent.KEYCODE_T))
        assertEquals(Shortcut.DAY_MODE, ctrl(KeyEvent.KEYCODE_1))
        assertEquals(Shortcut.ALL_MODE, ctrl(KeyEvent.KEYCODE_2))
        assertEquals(Shortcut.SETTINGS, ctrl(KeyEvent.KEYCODE_COMMA))
        assertEquals(Shortcut.ZOOM_IN, ctrl(KeyEvent.KEYCODE_PLUS))
        assertEquals(Shortcut.ZOOM_IN, ctrl(KeyEvent.KEYCODE_EQUALS, shift = true))
        assertEquals(Shortcut.ZOOM_OUT, ctrl(KeyEvent.KEYCODE_MINUS))
    }

    @Test
    fun lettersAloneAndOtherCombinationsDoNothing() {
        assertNull(shortcutFor(KeyEvent.KEYCODE_T, ctrl = false, alt = false, shift = false, meta = false))
        assertNull(shortcutFor(KeyEvent.KEYCODE_DPAD_LEFT, ctrl = false, alt = false, shift = false, meta = false))
        assertNull(ctrl(KeyEvent.KEYCODE_T, alt = true))
        assertNull(ctrl(KeyEvent.KEYCODE_T, shift = true))
        assertNull(ctrl(KeyEvent.KEYCODE_T, meta = true))
    }

    @Test
    fun dateShortcutsStopAtToday() {
        val today = "2026-12-28"
        assertNull(shortcutDay(Shortcut.NEXT_DAY, today, today))
        assertNull(shortcutDay(Shortcut.NEXT_WEEK, today, today))
        assertNull(shortcutDay(Shortcut.TODAY, today, today))
        assertEquals("2026-12-27", shortcutDay(Shortcut.PREVIOUS_DAY, today, today))
        assertEquals("2026-12-21", shortcutDay(Shortcut.PREVIOUS_WEEK, today, today))
        assertEquals(today, shortcutDay(Shortcut.NEXT_WEEK, "2026-12-25", today))
        assertEquals(today, shortcutDay(Shortcut.TODAY, "2026-01-01", today))
    }
}
