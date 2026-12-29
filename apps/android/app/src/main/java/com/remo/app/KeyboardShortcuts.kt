package com.remo.app

import android.view.KeyEvent
import android.view.KeyboardShortcutGroup
import android.view.KeyboardShortcutInfo

/** The hardware keyboard shortcuts of the home screen. */
internal enum class Shortcut { PREVIOUS_DAY, NEXT_DAY, PREVIOUS_WEEK, NEXT_WEEK, TODAY, DAY_MODE, ALL_MODE, SETTINGS, ZOOM_IN, ZOOM_OUT }

internal fun shortcutFor(keyCode: Int, ctrl: Boolean, alt: Boolean, shift: Boolean, meta: Boolean): Shortcut? {
    if (!ctrl || meta) return null
    // "+" is shifted on most layouts.
    if (!alt && (keyCode == KeyEvent.KEYCODE_PLUS || keyCode == KeyEvent.KEYCODE_EQUALS || keyCode == KeyEvent.KEYCODE_NUMPAD_ADD)) return Shortcut.ZOOM_IN
    if (shift) return null
    if (alt) return when (keyCode) {
        KeyEvent.KEYCODE_DPAD_LEFT -> Shortcut.PREVIOUS_WEEK
        KeyEvent.KEYCODE_DPAD_RIGHT -> Shortcut.NEXT_WEEK
        else -> null
    }
    return when (keyCode) {
        KeyEvent.KEYCODE_DPAD_LEFT -> Shortcut.PREVIOUS_DAY
        KeyEvent.KEYCODE_DPAD_RIGHT -> Shortcut.NEXT_DAY
        KeyEvent.KEYCODE_T -> Shortcut.TODAY
        KeyEvent.KEYCODE_1, KeyEvent.KEYCODE_NUMPAD_1 -> Shortcut.DAY_MODE
        KeyEvent.KEYCODE_2, KeyEvent.KEYCODE_NUMPAD_2 -> Shortcut.ALL_MODE
        KeyEvent.KEYCODE_COMMA -> Shortcut.SETTINGS
        KeyEvent.KEYCODE_MINUS, KeyEvent.KEYCODE_NUMPAD_SUBTRACT -> Shortcut.ZOOM_OUT
        else -> null
    }
}

/** The day a date shortcut leads to, or null when it has nowhere to go. */
internal fun shortcutDay(shortcut: Shortcut, selected: String, today: String): String? = when (shortcut) {
    Shortcut.PREVIOUS_DAY -> shiftDay(selected, -1)
    Shortcut.NEXT_DAY -> if (selected < today) shiftDay(selected, 1) else null
    Shortcut.PREVIOUS_WEEK -> shiftDay(selected, -7)
    Shortcut.NEXT_WEEK -> if (selected < today) minOf(shiftDay(selected, 7), today) else null
    Shortcut.TODAY -> today.takeIf { it != selected }
    else -> null
}

/** For the system's list of shortcuts (Meta+/). */
internal fun keyboardShortcutGroup(): KeyboardShortcutGroup {
    val ctrl = KeyEvent.META_CTRL_ON
    val ctrlAlt = KeyEvent.META_CTRL_ON or KeyEvent.META_ALT_ON
    fun info(label: String, keyCode: Int, modifiers: Int = ctrl) = KeyboardShortcutInfo(label, keyCode, modifiers)
    return KeyboardShortcutGroup(
        "Remo",
        listOf(
            info(tr("前の日"), KeyEvent.KEYCODE_DPAD_LEFT),
            info(tr("次の日"), KeyEvent.KEYCODE_DPAD_RIGHT),
            info(tr("前の週"), KeyEvent.KEYCODE_DPAD_LEFT, ctrlAlt),
            info(tr("次の週"), KeyEvent.KEYCODE_DPAD_RIGHT, ctrlAlt),
            info(tr("今日"), KeyEvent.KEYCODE_T),
            info(tr("日ごと"), KeyEvent.KEYCODE_1),
            info(tr("すべて"), KeyEvent.KEYCODE_2),
            info(tr("設定"), KeyEvent.KEYCODE_COMMA),
            info(tr("地図を拡大"), KeyEvent.KEYCODE_PLUS),
            info(tr("地図を縮小"), KeyEvent.KEYCODE_MINUS),
        ),
    )
}
