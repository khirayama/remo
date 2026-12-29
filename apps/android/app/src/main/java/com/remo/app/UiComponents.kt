package com.remo.app

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.DatePicker
import androidx.compose.material3.DatePickerDefaults
import androidx.compose.material3.DatePickerDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SelectableDates
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberDatePickerState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/** Text this much larger than usual no longer fits rows laid out for one line. */
internal const val LARGE_FONT_SCALE = 1.3f

/** The lines a text may take: [lines] at the usual sizes, more when the text is large, so it wraps instead of being cut off. */
@Composable
internal fun textLines(lines: Int = 1): Int = if (LocalDensity.current.fontScale > LARGE_FONT_SCALE) lines * 4 else lines

/** Circular tinted badge used for timeline kinds, settings and empty states. */
@Composable
internal fun IconBadge(icon: ImageVector, tint: Color, container: Color, modifier: Modifier = Modifier, size: Dp = 32.dp, iconSize: Dp = 18.dp) {
    Box(modifier.size(size).background(container, CircleShape), contentAlignment = Alignment.Center) {
        Icon(icon, null, tint = tint, modifier = Modifier.size(iconSize))
    }
}

/** 48dp floating control drawn on top of the map. */
@Composable
internal fun MapControlButton(icon: ImageVector, description: String, enabled: Boolean = true, modifier: Modifier = Modifier, onClick: () -> Unit) {
    Surface(modifier.size(48.dp).alpha(if (enabled) 1f else 0.6f), shape = CircleShape, color = AppColors.surface, shadowElevation = 3.dp) {
        IconButton(onClick = onClick, enabled = enabled) {
            Icon(icon, description, tint = AppColors.ink, modifier = Modifier.size(24.dp))
        }
    }
}

/**
 * 36×4 grab bar with 10/6dp breathing room (Material's default adds 22dp above and below).
 * The sheet around it makes it a button; [state] says whether the sheet is open.
 */
@Composable
internal fun SheetHandle(state: String? = null) {
    Box(
        Modifier.fillMaxWidth().semantics {
            contentDescription = tr("シートのハンドル")
            if (state != null) stateDescription = state
        }.padding(top = 10.dp, bottom = 6.dp),
        contentAlignment = Alignment.Center,
    ) {
        Box(Modifier.size(width = 36.dp, height = 4.dp).background(AppColors.inkTertiary, CircleShape))
    }
}

/** The title of a dialog, which TalkBack reaches as a heading. */
@Composable
internal fun DialogTitle(text: String, textAlign: TextAlign? = null) {
    Text(text, textAlign = textAlign, style = MaterialTheme.typography.dialogTitle, modifier = Modifier.asHeading())
}

@Composable
internal fun SectionLabel(text: String, modifier: Modifier = Modifier) {
    Text(text, style = MaterialTheme.typography.labelLarge, color = AppColors.inkSecondary, modifier = modifier.asHeading())
}

/** Material 3 date picker bound to the app's `yyyy-MM-dd` day keys. Future days cannot be chosen. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun RemoDatePickerDialog(value: String, onDismiss: () -> Unit, onConfirm: (String) -> Unit) {
    val todayUtc = remember { utcMillis(dayKey(System.currentTimeMillis())) }
    val state = rememberDatePickerState(
        initialSelectedDateMillis = utcMillis(value),
        yearRange = 2020..Calendar.getInstance().get(Calendar.YEAR),
        selectableDates = object : SelectableDates {
            override fun isSelectableDate(utcTimeMillis: Long) = utcTimeMillis <= todayUtc
        },
    )
    DatePickerDialog(
        onDismissRequest = onDismiss,
        confirmButton = {
            TextButton(enabled = state.selectedDateMillis != null, onClick = { state.selectedDateMillis?.let { onConfirm(utcDayKey(it)) } }) { Text(tr("決定")) }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text(tr("キャンセル")) } },
        colors = DatePickerDefaults.colors(containerColor = AppColors.surface),
    ) {
        DatePicker(
            state = state,
            showModeToggle = false,
            title = { Text(tr("日付を選択"), style = MaterialTheme.typography.labelLarge, color = AppColors.inkSecondary, modifier = Modifier.padding(start = 24.dp, top = 16.dp).asHeading()) },
            colors = DatePickerDefaults.colors(containerColor = AppColors.surface),
        )
    }
}

// ---- Formatting -----------------------------------------------------------

internal fun dayKey(value: Long): String = SimpleDateFormat("yyyy-MM-dd", Locale.US).format(Date(value))

internal fun parseDate(value: String): Calendar = Calendar.getInstance().apply {
    time = SimpleDateFormat("yyyy-MM-dd", Locale.US).parse(value) ?: Date()
}

internal fun shiftDay(value: String, days: Int): String = dayKey(parseDate(value).apply { add(Calendar.DAY_OF_YEAR, days) }.timeInMillis)

private fun utcMillis(value: String): Long = SimpleDateFormat("yyyy-MM-dd", Locale.US).apply { timeZone = TimeZone.getTimeZone("UTC") }.parse(value)?.time ?: 0L

private fun utcDayKey(value: Long): String = SimpleDateFormat("yyyy-MM-dd", Locale.US).apply { timeZone = TimeZone.getTimeZone("UTC") }.format(Date(value))

private const val FIRST_SUNDAY = "1899-12-31"
private const val DAY_MS = 24 * 60 * 60 * 1000L

/** The Sunday-first week a day is in, numbered from the one the year 1900 began in. */
internal fun weekIndex(day: String): Int = maxOf(0, Math.floorDiv(utcMillis(day) - utcMillis(FIRST_SUNDAY), 7 * DAY_MS).toInt())

/** The seven days of a week numbered by [weekIndex]. */
internal fun weekDays(index: Int): List<String> = List(7) { utcDayKey(utcMillis(FIRST_SUNDAY) + (index * 7L + it) * DAY_MS) }

// The Japanese patterns are the keys of the English ones, like any other text.
private val displayLocale: Locale get() = if (Preferences.language == AppLanguage.EN) Locale.US else Locale.JAPAN

/** "火" or "Tue" */
internal fun formatWeekday(value: String): String = SimpleDateFormat("E", displayLocale).format(parseDate(value).time)

/** "9月1日（火）" or "Tue, Sep 1" */
internal fun formatDayTitle(value: String): String = SimpleDateFormat(tr("M月d日（E）"), displayLocale).format(parseDate(value).time)

/** "2026年9月1日（火）" or "Tue, Sep 1, 2026" */
internal fun formatDate(value: String): String = SimpleDateFormat(tr("yyyy年M月d日（E）"), displayLocale).format(parseDate(value).time)

/** "2026年 · 今日" — the year plus a relative hint for recent days. */
internal fun formatDaySubtitle(value: String): String {
    val today = dayKey(System.currentTimeMillis())
    val relative = when (value) {
        today -> tr("今日")
        shiftDay(today, -1) -> tr("昨日")
        else -> null
    }
    return listOfNotNull(tr("{0}年", parseDate(value).get(Calendar.YEAR)), relative).joinToString(" · ")
}

internal fun formatTime(value: Long): String = SimpleDateFormat("HH:mm", Locale.JAPAN).format(Date(value))
internal fun formatDateTime(value: Long): String = SimpleDateFormat(tr("yyyy年M月d日 HH:mm"), displayLocale).format(Date(value))
internal fun formatDayTime(value: Long): String = SimpleDateFormat(tr("M月d日（E） HH:mm"), displayLocale).format(Date(value))
internal fun formatBackupTime(timestamp: Long): String = SimpleDateFormat(tr("M月d日 HH:mm"), displayLocale).format(Date(timestamp))

internal fun elapsedStayLabel(durationMs: Long): String {
    val minutes = maxOf(1L, (durationMs + 30_000L) / 60_000L)
    val hours = minutes / 60
    val remainder = minutes % 60
    return if (hours == 0L) tr("{0}分", minutes) else if (remainder > 0) tr("{0}時間{1}分", hours, remainder) else tr("{0}時間", hours)
}

internal fun activityDurationLabel(durationMs: Long): String {
    if (durationMs < 60_000L) return tr("1分未満")
    val minutes = durationMs / 60_000L
    val hours = minutes / 60
    val remainder = minutes % 60
    return if (hours == 0L) tr("{0}分", minutes) else if (remainder > 0) tr("{0}時間{1}分", hours, remainder) else tr("{0}時間", hours)
}

internal fun formatDistance(distanceMeters: Double?): String = when {
    distanceMeters == null || !distanceMeters.isFinite() -> tr("距離不明")
    distanceMeters < 1_000 -> "${distanceMeters.toInt()} m"
    else -> "${"%.1f".format(Locale.US, distanceMeters / 1_000)} km"
}

internal fun mediaCountLabel(entry: LogEntry): String = if (entry.mediaType == MediaType.VIDEO) tr("動画 {0}本", entry.photoCount) else tr("写真 {0}枚", entry.photoCount)

internal fun mediaSummary(photoCount: Int, videoCount: Int): String = listOfNotNull(
    photoCount.takeIf { it > 0 }?.let { tr("写真 {0}枚", it) },
    videoCount.takeIf { it > 0 }?.let { tr("動画 {0}本", it) },
).joinToString(" · ").ifEmpty { tr("メディアなし") }

internal fun mediaSummary(entries: List<LogEntry>): String = mediaSummary(
    entries.filter { it.mediaType != MediaType.VIDEO }.sumOf { it.photoCount },
    entries.filter { it.mediaType == MediaType.VIDEO }.sumOf { it.photoCount },
)

internal fun formatCoordinates(entry: LogEntry): String = formatCoordinates(entry.latitude, entry.longitude)
internal fun formatCoordinates(latitude: Double?, longitude: Double?): String =
    if (hasUsableCoordinates(latitude, longitude)) "%.5f, %.5f".format(Locale.US, latitude, longitude) else tr("位置情報なし")

internal fun nearestLibraryPhoto(entry: LogEntry, photos: List<LibraryPhoto>): LibraryPhoto? = LibraryPhotoLookup.forPhotos(photos).nearest(entry)
