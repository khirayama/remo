package com.remo.app

import android.content.Context
import android.provider.Settings
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.google.android.gms.maps.CameraUpdate
import com.google.android.gms.maps.GoogleMap
import kotlinx.coroutines.launch

internal fun Modifier.asHeading(): Modifier = semantics { heading() }

/**
 * Closes a bottom sheet on Escape, which its window otherwise spends on moving
 * focus once something inside has it.
 */
@Composable
internal fun Modifier.closeOnEscape(onClose: () -> Unit): Modifier {
    // Only a press that began here: a dialog above may close on the way down.
    val pressed = remember { booleanArrayOf(false) }
    return onPreviewKeyEvent { event ->
        if (event.key != Key.Escape) return@onPreviewKeyEvent false
        if (event.type == KeyEventType.KeyDown) pressed[0] = true
        else if (event.type == KeyEventType.KeyUp && pressed[0]) {
            pressed[0] = false
            onClose()
        }
        true
    }
}

/** The ring a focused map lacks, drawn around the part of it that the overlays leave visible. */
@Composable
internal fun BoxScope.MapFocusRing(focused: Boolean, contentPadding: PaddingValues) {
    if (focused) Box(Modifier.matchParentSize().padding(contentPadding).border(3.dp, MaterialTheme.colorScheme.secondary))
}

/** What a row says in one go. */
internal fun spokenLabel(vararg parts: String?): String = parts.filterNot { it.isNullOrBlank() }.joinToString(tr("、"))

internal fun spokenTimeRange(startedAt: Long, endedAt: Long?): String {
    val start = formatTime(startedAt)
    val end = endedAt?.let(::formatTime)
    return if (end == null || end == start) start else tr("{0}から{1}まで", start, end)
}

/** The system's "remove animations" setting. Compose follows it by itself; the map and home-made motion do not. */
internal fun motionReduced(context: Context): Boolean =
    Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f

internal fun GoogleMap.show(context: Context, update: CameraUpdate, animate: Boolean = true) {
    if (animate && !motionReduced(context)) animateCamera(update) else moveCamera(update)
}

/**
 * Moves keyboard focus once the next frame has laid out its target, for when the
 * focused control disappears or a surface opens. Does nothing for touch users,
 * for whom focusing a text field would raise the keyboard.
 */
@Composable
internal fun rememberKeyboardFocus(): (FocusRequester) -> Unit {
    val inputMode = LocalInputModeManager.current
    val scope = rememberCoroutineScope()
    return remember(inputMode, scope) {
        { target ->
            if (inputMode.inputMode == InputMode.Keyboard) {
                scope.launch {
                    withFrameNanos { }
                    runCatching { target.requestFocus() }
                }
            }
        }
    }
}
