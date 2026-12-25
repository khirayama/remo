package com.remo.app

import android.graphics.Bitmap
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Undo
import androidx.compose.material.icons.outlined.Bedtime
import androidx.compose.material.icons.outlined.Block
import androidx.compose.material.icons.outlined.CalendarMonth
import androidx.compose.material.icons.outlined.ChevronLeft
import androidx.compose.material.icons.outlined.ChevronRight
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Edit
import androidx.compose.material.icons.outlined.EventBusy
import androidx.compose.material.icons.outlined.ExpandLess
import androidx.compose.material.icons.outlined.ExpandMore
import androidx.compose.material.icons.outlined.History
import androidx.compose.material.icons.outlined.Link
import androidx.compose.material.icons.outlined.PhotoCamera
import androidx.compose.material.icons.outlined.Place
import androidx.compose.material.icons.outlined.PlayCircle
import androidx.compose.material.icons.outlined.Route
import androidx.compose.material.icons.outlined.Warning
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.max
import com.google.android.gms.maps.model.LatLng

/** Collapsed sheet: handle + day header + summary chips, at the default font size. */
internal val SheetPeekContentHeight = 124.dp

/** The part of [SheetPeekContentHeight] that does not grow with the font size: the drag handle. */
internal val SheetHandleHeight = SheetPeekContentHeight - 102.dp

/** Unassigned photos taken within this gap of each other share one timeline row. */
private const val PHOTO_GROUP_GAP_MS = 30 * 60 * 1000L

private sealed interface SheetItem {
    val id: String
    val startedAt: Long

    /** [sleep] is the sleep spent at this stay. */
    data class Activity(val activity: TimelineActivity, val sleep: List<SleepSession> = emptyList()) : SheetItem {
        override val id get() = activity.id
        override val startedAt get() = activity.startedAt
    }

    data class Photos(val entries: List<LogEntry>) : SheetItem {
        override val id get() = "photos:${entries.first().id}"
        override val startedAt get() = entries.first().startedAt
    }

    data class Sleep(val session: SleepSession) : SheetItem {
        override val id get() = "sleep:${session.startedAt}"
        override val startedAt get() = session.startedAt
    }
}

private fun buildSheetItems(timeline: TimelineRenderSnapshot, sleep: List<SleepSession>): List<SheetItem> {
    val assignedPhotoIds = timeline.activities.flatMap { it.photos }.map { it.id }.toSet()
    val loosePhotos = timeline.displayLogs.filter { it.source == EventSource.PHOTO && it.id !in assignedPhotoIds }
    // Sleep is shown inside the stay it was spent at; a night without a recorded stay gets a row of its own.
    val stays = timeline.activities.filter { it.kind == TimelineActivityKind.STAY }
    fun overlapMs(stay: TimelineActivity, session: SleepSession) = minOf(stay.endedAt, session.endedAt) - maxOf(stay.startedAt, session.startedAt)
    val sleepByStay = sleep.groupBy { session -> stays.maxByOrNull { overlapMs(it, session) }?.takeIf { overlapMs(it, session) > 0L }?.id }
    val ordered = (timeline.activities.map { SheetItem.Activity(it, sleepByStay[it.id].orEmpty()) } + loosePhotos.map { SheetItem.Photos(listOf(it)) } + sleepByStay[null].orEmpty().map { SheetItem.Sleep(it) })
        .sortedWith(compareBy<SheetItem> { it.startedAt }.thenBy { if (it is SheetItem.Photos) 1 else 0 })
    val result = mutableListOf<SheetItem>()
    for (item in ordered) {
        val previous = result.lastOrNull()
        if (item is SheetItem.Photos && previous is SheetItem.Photos && item.startedAt - previous.entries.last().startedAt <= PHOTO_GROUP_GAP_MS) {
            result[result.lastIndex] = SheetItem.Photos(previous.entries + item.entries)
        } else {
            result += item
        }
    }
    return result
}

private data class DaySummary(val distanceMeters: Double, val stayCount: Int, val photoCount: Int, val videoCount: Int, val sleepMs: Long) {
    val isEmpty: Boolean get() = distanceMeters <= 0.0 && stayCount == 0 && photoCount == 0 && videoCount == 0 && sleepMs <= 0L
}

private fun daySummary(timeline: TimelineRenderSnapshot, sleep: List<SleepSession>): DaySummary {
    val media = timeline.displayLogs.filter { it.source == EventSource.PHOTO }
    return DaySummary(
        distanceMeters = timeline.activities.filter { it.kind == TimelineActivityKind.MOVEMENT }.sumOf { it.distanceMeters?.takeIf(Double::isFinite) ?: 0.0 },
        stayCount = timeline.activities.count { it.kind == TimelineActivityKind.STAY },
        photoCount = media.filter { it.mediaType != MediaType.VIDEO }.sumOf { it.photoCount },
        videoCount = media.filter { it.mediaType == MediaType.VIDEO }.sumOf { it.photoCount },
        sleepMs = sleep.sumOf(SleepSession::durationMs),
    )
}

@Composable
internal fun TimelineSheetContent(
    selectedDate: String,
    timeline: TimelineRenderSnapshot,
    loaded: Boolean,
    photos: List<LibraryPhoto>,
    sleep: List<SleepSession>,
    autoCapture: Boolean,
    selectedActivityId: String?,
    corrections: List<TimelineCorrection>,
    listState: LazyListState,
    bottomPadding: Dp,
    modifier: Modifier = Modifier,
    onDateChange: (String) -> Unit,
    onFocus: (TimelineActivity) -> Unit,
    onSelectPhotos: (List<LogEntry>) -> Unit,
    /** Whether the sheet is open, or being opened. */
    expanded: Boolean,
    /** Changes whenever stored records do, on any day. */
    recordsRevision: Long,
    recordedDays: suspend (startInclusive: Long, endExclusive: Long) -> List<String>,
    /** Names the place of an unnamed stay. */
    onNamePlace: (PlaceHistoryTarget) -> Unit,
    onOpenHistory: (PlaceHistoryTarget) -> Unit,
    onJoinStay: (startedAt: Long, endedAt: Long) -> Unit,
    onNotStay: (startedAt: Long, endedAt: Long) -> Unit,
    onExcludeOutliers: (List<OutlierCandidate>) -> Unit,
    onUndoCorrection: (TimelineCorrection) -> Unit,
    /** Height in px of the header and summary rows, which the collapsed sheet must show whole. */
    onPeekRowsHeight: (Int) -> Unit,
) {
    val context = LocalContext.current
    var showPicker by remember { mutableStateOf(false) }
    var headerHeight by remember { mutableIntStateOf(0) }
    var summaryHeight by remember { mutableIntStateOf(0) }
    LaunchedEffect(headerHeight, summaryHeight) { onPeekRowsHeight(headerHeight + summaryHeight) }
    var placeLabels by remember(selectedDate) { mutableStateOf<Map<String, StayPlaceLabel>>(emptyMap()) }
    var placesExpanded by rememberSaveable { mutableStateOf(false) }
    val items = remember(timeline, sleep) { buildSheetItems(timeline, sleep) }
    val summary = remember(timeline, sleep) { daySummary(timeline, sleep) }
    fun onLabel(id: String, label: StayPlaceLabel) { placeLabels = placeLabels + (id to label) }
    val previousStays = remember(timeline.activities) {
        val stays = timeline.activities.filter { it.kind == TimelineActivityKind.STAY }
        stays.mapIndexed { index, stay -> stay.id to stays.getOrNull(index - 1) }.toMap()
    }
    val dayCorrections = remember(selectedDate, corrections, java.util.TimeZone.getDefault().id) {
        val dayStart = parseDate(selectedDate).timeInMillis
        val dayEnd = parseDate(shiftDay(selectedDate, 1)).timeInMillis
        corrections.filter { !it.deleted && it.endedAt >= dayStart && it.startedAt < dayEnd }
    }

    LazyColumn(modifier.fillMaxWidth(), state = listState, contentPadding = PaddingValues(bottom = bottomPadding)) {
        item(key = "header") {
            Box(Modifier.onSizeChanged { headerHeight = it.height }) { DayHeader(selectedDate, onDateChange) { showPicker = true } }
        }
        item(key = "summary") {
            Box(Modifier.onSizeChanged { summaryHeight = it.height }) { DaySummaryRow(summary, loaded) }
        }
        item(key = "week") {
            // Collapsed, the top of the list still shows behind the navigation bar.
            val alpha by animateFloatAsState(if (expanded) 1f else 0f, label = "week")
            Box(Modifier.alpha(alpha).then(if (expanded) Modifier else Modifier.clearAndSetSemantics {})) {
                WeekStrip(selectedDate, recordsRevision, recordedDays, onDateChange)
            }
        }
        if (loaded && timeline.outliers.isNotEmpty()) {
            item(key = "outliers") {
                OutlierCandidatesRow(timeline.outliers) { onExcludeOutliers(timeline.outliers) }
            }
        }
        when {
            !loaded -> item(key = "loading") {
                Box(Modifier.fillMaxWidth().padding(vertical = 32.dp), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(Modifier.size(24.dp), color = AppColors.green, strokeWidth = 2.dp)
                }
            }
            items.isEmpty() -> item(key = "empty") { EmptyTimeline(autoCapture) }
            else -> {
                item(key = "timeline-label") {
                    Row(Modifier.fillMaxWidth().padding(start = 20.dp, end = 20.dp, top = 8.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                        SectionLabel("タイムライン")
                        Spacer(Modifier.weight(1f))
                        Text("${items.size}件", style = MaterialTheme.typography.labelMedium, color = AppColors.inkTertiary)
                    }
                }
                itemsIndexed(items, key = { _, item -> item.id }) { index, item ->
                    when (item) {
                        is SheetItem.Activity -> if (item.activity.kind == TimelineActivityKind.STAY) StayRow(
                            activity = item.activity,
                            sleep = item.sleep,
                            label = placeLabels[item.id],
                            isFirst = index == 0,
                            isLast = index == items.lastIndex,
                            selected = selectedActivityId == item.id,
                            photos = photos,
                            previousStay = previousStays[item.id],
                            onLabel = { onLabel(item.id, it) },
                            onClick = { onFocus(item.activity) },
                            onSelectPhotos = onSelectPhotos,
                            onNamePlace = { item.activity.coordinate?.let { onNamePlace(PlaceHistoryTarget(it, placeLabels[item.id])) } },
                            onOpenHistory = { item.activity.coordinate?.let { onOpenHistory(PlaceHistoryTarget(it, placeLabels[item.id])) } },
                            onJoinStay = onJoinStay,
                            onNotStay = onNotStay,
                        ) else MovementRow(
                            activity = item.activity,
                            // The stay before it already shows when the movement began.
                            showTime = (items.getOrNull(index - 1) as? SheetItem.Activity)?.activity?.endedAt != item.activity.startedAt,
                            isFirst = index == 0,
                            isLast = index == items.lastIndex,
                            selected = selectedActivityId == item.id,
                            photos = photos,
                            onClick = { onFocus(item.activity) },
                            onSelectPhotos = onSelectPhotos,
                        )
                        is SheetItem.Photos -> PhotoGroupRow(item.entries, index == 0, index == items.lastIndex, photos) { onSelectPhotos(item.entries) }
                        is SheetItem.Sleep -> SleepRow(item.session, index == 0, index == items.lastIndex)
                    }
                }
            }
        }
        if (loaded && timeline.stayPlaces.isNotEmpty()) {
            stayPlacesSection(timeline.stayPlaces, placeLabels, placesExpanded, { placesExpanded = !placesExpanded }, ::onLabel, onOpenHistory)
        }
        if (loaded && dayCorrections.isNotEmpty()) {
            correctionsSection(dayCorrections, onUndoCorrection)
        }
    }
    if (showPicker) {
        RemoDatePickerDialog(selectedDate, onDismiss = { showPicker = false }) {
            showPicker = false
            onDateChange(it)
        }
    }
    // Resolve stay names once per day so rows and the places section agree.
    LaunchedEffect(timeline, placeLabelRevision) {
        timeline.activities.filter { it.kind == TimelineActivityKind.STAY }.forEach { stay ->
            val coordinate = stay.coordinate ?: return@forEach
            if (stay.id !in placeLabels) resolveStayPlaceLabel(context, coordinate)?.let { onLabel(stay.id, it) }
        }
    }
}

@Composable
private fun DayHeader(selectedDate: String, onDateChange: (String) -> Unit, onOpenPicker: () -> Unit) {
    val today = dayKey(System.currentTimeMillis())
    val isToday = selectedDate >= today
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).padding(start = 12.dp, end = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        Row(
            Modifier.weight(1f).clip(MaterialTheme.shapes.medium).clickable(onClickLabel = "日付を選択", onClick = onOpenPicker).padding(horizontal = 8.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column {
                Text(formatDayTitle(selectedDate), style = MaterialTheme.typography.titleLarge, color = AppColors.ink, maxLines = textLines())
                Text(formatDaySubtitle(selectedDate), style = MaterialTheme.typography.labelMedium, color = AppColors.inkSecondary)
            }
            Icon(Icons.Outlined.ExpandMore, null, tint = AppColors.inkSecondary, modifier = Modifier.padding(start = 4.dp).size(20.dp))
        }
        if (!isToday) {
            TextButton(onClick = { onDateChange(today) }, contentPadding = PaddingValues(horizontal = 12.dp)) { Text("今日") }
        }
        IconButton(onClick = { onDateChange(shiftDay(selectedDate, -1)) }) {
            Icon(Icons.Outlined.ChevronLeft, "前の日", tint = AppColors.ink)
        }
        IconButton(onClick = { onDateChange(shiftDay(selectedDate, 1)) }, enabled = !isToday) {
            Icon(Icons.Outlined.ChevronRight, "次の日", tint = if (isToday) AppColors.outlineStrong else AppColors.ink)
        }
    }
}

/**
 * The week around the selected day, with a dot under each day that has a
 * record. Swiping sideways browses other weeks without leaving the day.
 */
@Composable
private fun WeekStrip(
    selectedDate: String,
    recordsRevision: Long,
    recordedDays: suspend (startInclusive: Long, endExclusive: Long) -> List<String>,
    onDateChange: (String) -> Unit,
) {
    val today = dayKey(System.currentTimeMillis())
    val pager = rememberPagerState(initialPage = weekIndex(selectedDate)) { weekIndex(today) + 1 }
    LaunchedEffect(selectedDate) { pager.animateScrollToPage(weekIndex(selectedDate)) }
    HorizontalPager(pager, Modifier.fillMaxWidth().padding(bottom = 4.dp), key = { it }) { page ->
        val days = remember(page) { weekDays(page) }
        val recorded by produceState(emptySet<String>(), page, recordsRevision, java.util.TimeZone.getDefault().id) {
            value = recordedDays(parseDate(days.first()).timeInMillis, parseDate(shiftDay(days.last(), 1)).timeInMillis).toSet()
        }
        Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp)) {
            days.forEachIndexed { index, day ->
                val selected = day == selectedDate
                val future = day > today
                val marked = day in recorded
                val ink = if (selected) AppColors.onGreenContainer else if (future) AppColors.inkTertiary else AppColors.ink
                Column(
                    Modifier.weight(1f).clip(MaterialTheme.shapes.medium)
                        .background(if (selected) AppColors.greenContainer else Color.Transparent)
                        .selectable(selected = selected, enabled = !future, role = Role.Button) { onDateChange(day) }
                        .semantics(mergeDescendants = true) { contentDescription = formatDayTitle(day) + if (marked) "、記録あり" else "" }
                        .padding(vertical = 6.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                ) {
                    Text(WEEKDAYS[index], style = MaterialTheme.typography.labelSmall, color = if (selected || future) ink else AppColors.inkSecondary, modifier = Modifier.clearAndSetSemantics {})
                    Text(day.takeLast(2).trimStart('0'), style = MaterialTheme.typography.titleSmall.tabular, color = ink, modifier = Modifier.clearAndSetSemantics {})
                    Box(Modifier.padding(top = 3.dp).size(5.dp).background(if (marked) AppColors.green else Color.Transparent, CircleShape))
                }
            }
        }
    }
}

private val WEEKDAYS = listOf("日", "月", "火", "水", "木", "金", "土")

@Composable
private fun DaySummaryRow(summary: DaySummary, loaded: Boolean) {
    Row(
        // Distance, stays, photos and sleep together are wider than most phones.
        Modifier.fillMaxWidth().heightIn(min = 46.dp).horizontalScroll(rememberScrollState()).padding(start = 20.dp, end = 20.dp, top = 2.dp, bottom = 12.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        when {
            !loaded -> Text("読み込み中…", style = MaterialTheme.typography.bodyMedium, color = AppColors.inkTertiary)
            summary.isEmpty -> Text("記録はありません", style = MaterialTheme.typography.bodyMedium, color = AppColors.inkTertiary)
            else -> {
                if (summary.distanceMeters >= 1.0) SummaryChip(Icons.Outlined.Route, AppColors.teal, formatDistance(summary.distanceMeters))
                if (summary.stayCount > 0) SummaryChip(Icons.Outlined.Place, AppColors.green, "滞在 ${summary.stayCount}")
                if (summary.photoCount + summary.videoCount > 0) {
                    SummaryChip(Icons.Outlined.PhotoCamera, AppColors.amber, "${summary.photoCount + summary.videoCount}", description = "写真と動画 ${summary.photoCount + summary.videoCount}件")
                }
                if (summary.sleepMs > 0L) SummaryChip(Icons.Outlined.Bedtime, AppColors.indigo, "睡眠 ${activityDurationLabel(summary.sleepMs)}")
            }
        }
    }
}

@Composable
internal fun SummaryChip(icon: ImageVector, tint: Color, text: String, description: String? = null) {
    Row(
        // `description` replaces `text` for TalkBack when the icon carries the meaning ("4" next to a camera).
        Modifier.heightIn(min = 32.dp).background(AppColors.surfaceMuted, MaterialTheme.shapes.small).padding(horizontal = 10.dp)
            .then(if (description != null) Modifier.clearAndSetSemantics { contentDescription = description } else Modifier),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Icon(icon, null, tint = tint, modifier = Modifier.size(16.dp))
        Text(text, style = MaterialTheme.typography.labelLarge.tabular, color = AppColors.ink)
    }
}

// Row geometry shared by every timeline entry so the rail stays continuous:
// 44dp time column, 8dp gap, 32dp badge column (rail at its center), 8dp gap.
private val TimeColumnWidth: Dp
    // A time is 32dp wide at the usual size and grows with the text.
    @Composable get() = max(44.dp, 34.dp * LocalDensity.current.fontScale)
private val RowCenterY = 24.dp
private val MovementRowCenterY = 18.dp

private fun Modifier.timelineRail(isFirst: Boolean, isLast: Boolean, centerY: Dp, timeColumn: Dp): Modifier = drawBehind {
    val x = (timeColumn + 8.dp + 16.dp).toPx()
    val top = if (isFirst) centerY.toPx() else 0f
    val bottom = if (isLast) centerY.toPx() else size.height
    if (bottom > top) drawLine(AppColors.outline, Offset(x, top), Offset(x, bottom), strokeWidth = 2.dp.toPx())
}

@Composable
private fun TimelineRowFrame(
    startedAt: Long,
    endedAt: Long?,
    isFirst: Boolean,
    isLast: Boolean,
    badge: @Composable () -> Unit,
    content: @Composable () -> Unit,
) {
    Row(
        Modifier
            .fillMaxWidth()
            .padding(horizontal = 12.dp)
            .timelineRail(isFirst, isLast, RowCenterY, TimeColumnWidth),
    ) {
        Column(Modifier.width(TimeColumnWidth).padding(top = 16.dp), horizontalAlignment = Alignment.End) {
            Text(formatTime(startedAt), style = MaterialTheme.typography.labelMedium.tabular, color = AppColors.ink, maxLines = 1)
            endedAt?.let { Text(formatTime(it), style = MaterialTheme.typography.labelSmall.tabular, color = AppColors.inkTertiary, maxLines = 1) }
        }
        Spacer(Modifier.width(8.dp))
        Box(Modifier.padding(top = 8.dp)) { badge() }
        Spacer(Modifier.width(8.dp))
        Box(Modifier.weight(1f).padding(vertical = 4.dp)) { content() }
    }
}

@Composable
private fun RowCard(selected: Boolean, selectedColor: Color, onClick: () -> Unit, content: @Composable () -> Unit) {
    Column(
        Modifier
            .fillMaxWidth()
            .clip(MaterialTheme.shapes.medium)
            .background(if (selected) selectedColor else Color.Transparent)
            .clickable(onClick = onClick)
            .padding(horizontal = 12.dp, vertical = 10.dp),
    ) { content() }
}

@Composable
private fun RowTitle(title: String, trailing: String?) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text(title, style = MaterialTheme.typography.titleSmall, color = AppColors.ink, maxLines = textLines(), overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
        trailing?.let { Text(it, style = MaterialTheme.typography.labelMedium.tabular, color = AppColors.inkSecondary, modifier = Modifier.padding(start = 8.dp)) }
    }
}

@Composable
internal fun RowSubtitle(text: String) {
    Text(text, style = MaterialTheme.typography.bodySmall, color = AppColors.inkSecondary, maxLines = textLines(), overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(top = 2.dp))
}

@Composable
private fun StayRow(
    activity: TimelineActivity,
    sleep: List<SleepSession>,
    label: StayPlaceLabel?,
    isFirst: Boolean,
    isLast: Boolean,
    selected: Boolean,
    photos: List<LibraryPhoto>,
    previousStay: TimelineActivity?,
    onLabel: (StayPlaceLabel) -> Unit,
    onClick: () -> Unit,
    onSelectPhotos: (List<LogEntry>) -> Unit,
    onNamePlace: () -> Unit,
    onOpenHistory: () -> Unit,
    onJoinStay: (startedAt: Long, endedAt: Long) -> Unit,
    onNotStay: (startedAt: Long, endedAt: Long) -> Unit,
) {
    @Suppress("NAME_SHADOWING")
    val label = activity.coordinate?.let(label::named) ?: label
    TimelineRowFrame(
        startedAt = activity.startedAt,
        endedAt = activity.endedAt,
        isFirst = isFirst,
        isLast = isLast,
        badge = { IconBadge(Icons.Outlined.Place, AppColors.green, AppColors.greenContainer) },
    ) {
        RowCard(selected, AppColors.greenContainer, onClick) {
            RowTitle(label?.primary ?: "滞在", activityDurationLabel(activity.durationMs))
            label?.address?.takeIf { it != label.primary }?.let { RowSubtitle(it) }
            sleep.forEach { SleepLine(it) }
            if (activity.photos.isNotEmpty()) StayCover(activity.photos, photos) { onSelectPhotos(activity.photos) }
            if (selected) {
                val unnamed = activity.coordinate?.let { NamedPlaces.at(it) == null } == true
                if (unnamed) Row(Modifier.padding(top = 6.dp).offset(x = (-12).dp)) {
                    TextButton(onClick = onNamePlace, contentPadding = PaddingValues(horizontal = 12.dp)) {
                        Icon(Icons.Outlined.Edit, null, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("名前を付ける")
                    }
                }
                Row(Modifier.padding(top = if (unnamed) 0.dp else 6.dp).offset(x = (-12).dp)) {
                    TextButton(onClick = onOpenHistory, contentPadding = PaddingValues(horizontal = 12.dp)) {
                        Icon(Icons.Outlined.History, null, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("この場所の訪問履歴")
                    }
                }
                Row(Modifier.offset(x = (-12).dp)) {
                    TextButton(
                        onClick = { previousStay?.let { onJoinStay(it.startedAt, activity.endedAt) } },
                        enabled = previousStay != null,
                        contentPadding = PaddingValues(horizontal = 12.dp),
                    ) {
                        Icon(Icons.Outlined.Link, null, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("前の滞在とつなげる")
                    }
                    TextButton(onClick = { onNotStay(activity.startedAt, activity.endedAt) }, contentPadding = PaddingValues(horizontal = 12.dp)) {
                        Icon(Icons.Outlined.Block, null, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(6.dp))
                        Text("滞在ではない")
                    }
                }
            }
        }
    }
}

/** Runs of fixes that left the route, offered to be excluded as one correction each. */
@Composable
private fun OutlierCandidatesRow(outliers: List<OutlierCandidate>, onExclude: () -> Unit) {
    Row(
        Modifier.fillMaxWidth().padding(start = 20.dp, end = 12.dp, top = 2.dp, bottom = 2.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(Icons.Outlined.Warning, null, tint = AppColors.amber, modifier = Modifier.size(18.dp))
        Text(
            "飛んだ測位 ${outliers.size}か所",
            style = MaterialTheme.typography.bodyMedium,
            color = AppColors.ink,
            modifier = Modifier.weight(1f).padding(start = 8.dp),
        )
        TextButton(onClick = onExclude) { Text("除外する") }
    }
}

private fun TimelineCorrection.label(): String = when (kind) {
    TimelineCorrectionKind.EXCLUDE -> "測位を除外"
    TimelineCorrectionKind.JOIN_STAY -> "滞在をつなげる"
    TimelineCorrectionKind.NOT_STAY -> "滞在ではない"
}

private fun LazyListScope.correctionsSection(corrections: List<TimelineCorrection>, onUndo: (TimelineCorrection) -> Unit) {
    item(key = "corrections-header") {
        Column(Modifier.padding(top = 12.dp)) {
            HorizontalDivider(Modifier.padding(horizontal = 20.dp), color = AppColors.outline)
            Text(
                "この日の補正",
                style = MaterialTheme.typography.titleSmall,
                color = AppColors.ink,
                modifier = Modifier.padding(start = 20.dp, end = 20.dp, top = 14.dp, bottom = 4.dp),
            )
        }
    }
    items(corrections, key = { "correction:${it.id}" }) { correction ->
        Row(
            Modifier.fillMaxWidth().padding(start = 20.dp, end = 12.dp, top = 2.dp, bottom = 2.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column(Modifier.weight(1f)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(correction.label(), style = MaterialTheme.typography.bodyLarge, color = AppColors.ink)
                    if (correction.source == CorrectionSource.MCP) {
                        Text(
                            "AI",
                            style = MaterialTheme.typography.labelSmall,
                            color = AppColors.onGreenContainer,
                            modifier = Modifier.padding(start = 6.dp)
                                .background(AppColors.greenContainer, MaterialTheme.shapes.small)
                                .padding(horizontal = 6.dp, vertical = 2.dp),
                        )
                    }
                }
                RowSubtitle("${formatTime(correction.startedAt)}–${formatTime(correction.endedAt)}")
            }
            TextButton(onClick = { onUndo(correction) }) {
                Icon(Icons.AutoMirrored.Outlined.Undo, null, modifier = Modifier.size(18.dp))
                Spacer(Modifier.width(6.dp))
                Text("取り消す")
            }
        }
    }
}

@Composable
private fun SleepLine(session: SleepSession) {
    Row(
        Modifier.padding(top = 8.dp).background(AppColors.indigoContainer, MaterialTheme.shapes.small).padding(horizontal = 10.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(Icons.Outlined.Bedtime, null, tint = AppColors.indigo, modifier = Modifier.size(16.dp))
        Text(
            "睡眠 ${activityDurationLabel(session.durationMs)}",
            style = MaterialTheme.typography.labelLarge.tabular,
            color = AppColors.ink,
            maxLines = textLines(),
            modifier = Modifier.padding(start = 6.dp),
        )
        Text(
            "${formatTime(session.startedAt)}–${formatTime(session.endedAt)}",
            style = MaterialTheme.typography.bodySmall.tabular,
            color = AppColors.inkSecondary,
            maxLines = textLines(),
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.padding(start = 8.dp),
        )
    }
}

/** A movement is a slim connector between two stays, so the places of the day stand out. */
@Composable
private fun MovementRow(
    activity: TimelineActivity,
    showTime: Boolean,
    isFirst: Boolean,
    isLast: Boolean,
    selected: Boolean,
    photos: List<LibraryPhoto>,
    onClick: () -> Unit,
    onSelectPhotos: (List<LogEntry>) -> Unit,
) {
    Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp).timelineRail(isFirst, isLast, MovementRowCenterY, TimeColumnWidth)) {
        Box(Modifier.width(TimeColumnWidth).padding(top = 10.dp), contentAlignment = Alignment.TopEnd) {
            if (showTime) Text(formatTime(activity.startedAt), style = MaterialTheme.typography.labelSmall.tabular, color = AppColors.inkTertiary, maxLines = 1)
        }
        Spacer(Modifier.width(8.dp))
        Box(Modifier.width(32.dp).padding(top = 8.dp), contentAlignment = Alignment.Center) {
            IconBadge(Icons.Outlined.Route, AppColors.teal, AppColors.tealContainer, size = 20.dp, iconSize = 12.dp)
        }
        Spacer(Modifier.width(8.dp))
        Column(
            Modifier
                .weight(1f)
                .padding(vertical = 2.dp)
                .clip(MaterialTheme.shapes.medium)
                .background(if (selected) AppColors.tealContainer else Color.Transparent)
                .clickable(onClick = onClick)
                .padding(horizontal = 12.dp, vertical = 6.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(if (activity.isMostlyUntracked) "記録なし" else "移動", style = MaterialTheme.typography.labelLarge, color = AppColors.inkSecondary)
                Text(
                    listOfNotNull(
                        activityDurationLabel(activity.durationMs),
                        if (activity.isMostlyUntracked) "直線距離 ${formatDistance(activity.distanceMeters)}" else formatDistance(activity.distanceMeters),
                        "うち記録なし ${activityDurationLabel(activity.untrackedMs)}".takeIf { activity.untrackedMs > 0L && !activity.isMostlyUntracked },
                    ).joinToString("・"),
                    style = MaterialTheme.typography.bodySmall.tabular,
                    color = AppColors.inkSecondary,
                    maxLines = textLines(),
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.padding(start = 8.dp),
                )
            }
            if (activity.photos.isNotEmpty()) PhotoStrip(activity.photos, photos) { onSelectPhotos(activity.photos) }
        }
    }
}

@Composable
private fun PhotoGroupRow(entries: List<LogEntry>, isFirst: Boolean, isLast: Boolean, photos: List<LibraryPhoto>, onClick: () -> Unit) {
    TimelineRowFrame(
        startedAt = entries.first().startedAt,
        endedAt = entries.last().startedAt.takeIf { formatTime(it) != formatTime(entries.first().startedAt) },
        isFirst = isFirst,
        isLast = isLast,
        badge = { IconBadge(Icons.Outlined.PhotoCamera, AppColors.amber, AppColors.amberContainer) },
    ) {
        RowCard(selected = false, selectedColor = Color.Transparent, onClick = onClick) {
            RowTitle(mediaSummary(entries), null)
            if (entries.none { hasUsableCoordinates(it.latitude, it.longitude) }) RowSubtitle("位置情報なし")
            PhotoStrip(entries, photos, onClick)
        }
    }
}

@Composable
private fun SleepRow(session: SleepSession, isFirst: Boolean, isLast: Boolean) {
    TimelineRowFrame(
        startedAt = session.startedAt,
        endedAt = session.endedAt,
        isFirst = isFirst,
        isLast = isLast,
        badge = { IconBadge(Icons.Outlined.Bedtime, AppColors.indigo, AppColors.indigoContainer) },
    ) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 10.dp)) {
            RowTitle("睡眠", activityDurationLabel(session.durationMs))
        }
    }
}

/** The entry whose image stands for a stay: the earliest photo, or the earliest video when there is no photo. */
internal fun coverEntry(entries: List<LogEntry>): LogEntry? =
    entries.filter { it.mediaType != MediaType.VIDEO }.minByOrNull { it.startedAt } ?: entries.minByOrNull { it.startedAt }

/** Longest side asked for a stay's cover; the backed-up previews are no larger. */
private const val COVER_REQUEST_PX = 640

/**
 * A stay's photos as one wide picture and their count. Without any image to
 * show, the small tiles say what there is.
 */
@Composable
private fun StayCover(entries: List<LogEntry>, photos: List<LibraryPhoto>, onOpen: () -> Unit) {
    val context = LocalContext.current
    // A photo still in the library is ready without a download.
    val cover = remember(entries, photos) { coverEntry(entries.filter { nearestLibraryPhoto(it, photos) != null }) ?: coverEntry(entries) } ?: return
    val libraryPhoto = nearestLibraryPhoto(cover, photos)
    var image by remember(cover.id, libraryPhoto?.id) { mutableStateOf<Bitmap?>(null) }
    var missing by remember(cover.id, libraryPhoto?.id) { mutableStateOf(false) }
    LaunchedEffect(cover.id, libraryPhoto) {
        image = runCatching { loadPhotoThumbnail(context, cover, libraryPhoto, COVER_REQUEST_PX) }.getOrNull()
        missing = image == null
    }
    if (missing) return PhotoStrip(entries, photos, onOpen)
    val summary = mediaSummary(entries)
    val count = entries.sumOf { it.photoCount }
    Box(
        Modifier.padding(top = 10.dp).widthIn(max = 320.dp).fillMaxWidth().aspectRatio(4f / 3f)
            .clip(MaterialTheme.shapes.medium).background(AppColors.amberContainer).clickable(onClick = onOpen)
            .clearAndSetSemantics { contentDescription = summary; role = Role.Button; onClick { onOpen(); true } },
    ) {
        image?.let { Image(it.asImageBitmap(), null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop) }
        if (cover.mediaType == MediaType.VIDEO) Icon(Icons.Outlined.PlayCircle, null, tint = Color.White, modifier = Modifier.align(Alignment.BottomStart).padding(8.dp).size(32.dp))
        if (count > 1) Text(
            if (entries.any { it.mediaType == MediaType.VIDEO }) summary else "${count}枚",
            style = MaterialTheme.typography.labelMedium.tabular,
            color = Color.White,
            modifier = Modifier.align(Alignment.BottomEnd).padding(8.dp).background(Color.Black.copy(alpha = 0.55f), CircleShape).padding(horizontal = 10.dp, vertical = 4.dp),
        )
    }
}

@Composable
private fun PhotoStrip(entries: List<LogEntry>, photos: List<LibraryPhoto>, onOpen: () -> Unit) {
    val visible = entries.take(4)
    val hidden = entries.drop(visible.size).sumOf { it.photoCount }
    Row(Modifier.padding(top = 10.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        visible.forEachIndexed { index, entry ->
            PhotoThumbnail(entry, nearestLibraryPhoto(entry, photos), Modifier.size(52.dp), overlay = if (index == visible.lastIndex && hidden > 0) "+$hidden" else null, onClick = onOpen)
        }
    }
}

@Composable
internal fun PhotoThumbnail(entry: LogEntry, libraryPhoto: LibraryPhoto?, modifier: Modifier, overlay: String? = null, requestSize: Int = 128, onClick: () -> Unit) {
    val context = LocalContext.current
    var thumbnail by remember(entry.id, libraryPhoto?.id) { mutableStateOf<Bitmap?>(null) }
    LaunchedEffect(entry.id, libraryPhoto) {
        thumbnail = runCatching { loadPhotoThumbnail(context, entry, libraryPhoto, requestSize) }.getOrNull()
    }
    val isVideo = entry.mediaType == MediaType.VIDEO
    Box(modifier.clip(MaterialTheme.shapes.small).background(AppColors.amberContainer).clickable(onClick = onClick), contentAlignment = Alignment.Center) {
        thumbnail?.let { Image(it.asImageBitmap(), if (isVideo) "動画" else "写真", Modifier.fillMaxSize(), contentScale = ContentScale.Crop) }
            ?: Icon(Icons.Outlined.PhotoCamera, if (isVideo) "動画" else "写真", tint = AppColors.amber, modifier = Modifier.size(20.dp))
        if (isVideo) Icon(Icons.Outlined.PlayCircle, null, tint = Color.White, modifier = Modifier.align(Alignment.BottomStart).padding(4.dp).size(16.dp))
        overlay?.let {
            Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.45f)), contentAlignment = Alignment.Center) {
                Text(it, style = MaterialTheme.typography.labelLarge.tabular, color = Color.White)
            }
        }
    }
}

private fun LazyListScope.stayPlacesSection(
    places: List<StayPlace>,
    labels: Map<String, StayPlaceLabel>,
    expanded: Boolean,
    onToggle: () -> Unit,
    onLabel: (String, StayPlaceLabel) -> Unit,
    onOpenHistory: (PlaceHistoryTarget) -> Unit,
) {
    item(key = "places-header") {
        Column(Modifier.padding(top = 12.dp)) {
            HorizontalDivider(Modifier.padding(horizontal = 20.dp), color = AppColors.outline)
            Row(
                Modifier.fillMaxWidth().clickable(onClickLabel = if (expanded) "閉じる" else "開く", onClick = onToggle).padding(start = 20.dp, end = 16.dp, top = 14.dp, bottom = 14.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column(Modifier.weight(1f)) {
                    Text("滞在した場所", style = MaterialTheme.typography.titleSmall, color = AppColors.ink)
                    Text("${places.size}か所 · 同じ場所の滞在をまとめています", style = MaterialTheme.typography.bodySmall, color = AppColors.inkSecondary)
                }
                Icon(if (expanded) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore, null, tint = AppColors.inkSecondary)
            }
        }
    }
    if (!expanded) return
    val ordered = places.sortedWith(compareByDescending<StayPlace> { it.visitCount }.thenByDescending { it.totalDurationMs })
    items(ordered, key = { "place:${it.id}" }) { place ->
        val label = labels["place:${place.id}"]
        StayPlaceRow(place, label, onLabel = { onLabel("place:${place.id}", it) }) { onOpenHistory(PlaceHistoryTarget(place.coordinate, label)) }
    }
}

@Composable
private fun StayPlaceRow(place: StayPlace, resolvedLabel: StayPlaceLabel?, onLabel: (StayPlaceLabel) -> Unit, onClick: () -> Unit) {
    val context = LocalContext.current
    // Lazily resolved, so only places scrolled into view hit the geocoder.
    LaunchedEffect(place.id, place.coordinate, placeLabelRevision) {
        if (resolvedLabel == null) resolveStayPlaceLabel(context, place.coordinate)?.let(onLabel)
    }
    val label = resolvedLabel.named(place.coordinate)
    Row(
        Modifier.fillMaxWidth().clickable(onClickLabel = "訪問履歴を表示", onClick = onClick).padding(start = 20.dp, end = 16.dp, top = 8.dp, bottom = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        IconBadge(Icons.Outlined.Place, AppColors.green, AppColors.greenContainer)
        Column(Modifier.weight(1f)) {
            Text(label?.primary ?: formatCoordinates(place.coordinate.latitude, place.coordinate.longitude), style = MaterialTheme.typography.titleSmall, color = AppColors.ink, maxLines = textLines(), overflow = TextOverflow.Ellipsis)
            label?.address?.takeIf { it != label.primary }?.let { RowSubtitle(it) }
            Text(
                "${place.visitCount}回 · 合計${activityDurationLabel(place.totalDurationMs)} · ${place.visits.joinToString(" / ") { formatTime(it.startedAt) }}",
                style = MaterialTheme.typography.labelMedium.tabular,
                color = AppColors.inkTertiary,
                maxLines = textLines(2),
                modifier = Modifier.padding(top = 4.dp),
            )
        }
        Icon(Icons.Outlined.ChevronRight, null, tint = AppColors.inkTertiary)
    }
}

@Composable
private fun EmptyTimeline(autoCapture: Boolean) {
    Column(Modifier.fillMaxWidth().padding(horizontal = 32.dp, vertical = 32.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        IconBadge(Icons.Outlined.EventBusy, AppColors.inkSecondary, AppColors.surfaceMuted, size = 56.dp, iconSize = 28.dp)
        Text("この日の記録はありません", style = MaterialTheme.typography.titleSmall, color = AppColors.ink, modifier = Modifier.padding(top = 16.dp))
        Text(
            if (autoCapture) "移動や滞在、撮影した写真がここに並びます。" else "設定で位置情報の記録をオンにすると、移動や滞在がここに並びます。",
            style = MaterialTheme.typography.bodySmall,
            color = AppColors.inkSecondary,
            textAlign = TextAlign.Center,
            modifier = Modifier.padding(top = 4.dp),
        )
    }
}

/**
 * A place whose revisits are shown, with its already resolved label if any.
 * [visits] is set when the place comes from the all-places map: the sheet then
 * covers only the period chosen on that map.
 */
internal data class PlaceHistoryTarget(val coordinate: LatLng, val label: StayPlaceLabel?, val visits: List<StaySummary>? = null)

/** All-time visits to one place, grouped by day. Tapping a day opens it. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun PlaceHistorySheet(
    history: StayVisitHistory?,
    target: PlaceHistoryTarget,
    allPlaces: List<AllTimeStayPlace>?,
    onDismiss: () -> Unit,
    onRename: (current: NamedPlace?, name: String) -> Unit,
    onUpdatePlace: (NamedPlace) -> Unit,
    onMergePlaces: (target: NamedPlace, other: NamedPlace) -> Unit,
    onOpenDay: (String) -> Unit,
) {
    val days = remember(history) { history?.visits.orEmpty().groupBy { dayKey(it.startedAt) }.toList() }
    val named = NamedPlaces.at(target.coordinate)
    var naming by remember { mutableStateOf(false) }
    var merging by remember { mutableStateOf(false) }
    // Anchors the last merge had no room for.
    var droppedAnchors by remember { mutableIntStateOf(0) }
    if (naming) PlaceNameDialog(named, onDismiss = { naming = false }) { name -> naming = false; onRename(named, name) }
    if (merging && named != null) {
        MergePlacesDialog(
            target = named,
            allPlaces = allPlaces,
            onDismiss = { merging = false },
            onAddAnchor = { anchor ->
                merging = false
                val merged = mergedAnchors(named, listOf(anchor))
                droppedAnchors = merged.dropped
                onUpdatePlace(named.copy(anchors = merged.anchors, updatedAt = System.currentTimeMillis()))
            },
            onMergeNamed = { other ->
                merging = false
                droppedAnchors = mergedAnchors(named, placeAnchors(other)).dropped
                onMergePlaces(named, other)
            },
        )
    }
    val maxListHeight = with(LocalDensity.current) { (LocalWindowInfo.current.containerSize.height * 0.6f).toDp() }
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = AppColors.surface,
        dragHandle = { SheetHandle() },
    ) {
        Row(Modifier.fillMaxWidth().padding(start = 20.dp, end = 8.dp, bottom = 12.dp), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text(named?.name ?: "訪問履歴", style = MaterialTheme.typography.headlineSmall, color = AppColors.ink, maxLines = textLines(), overflow = TextOverflow.Ellipsis)
                Text(
                    "${(if (named != null) target.label?.address ?: target.label?.placeName else target.label?.primary) ?: formatCoordinates(target.coordinate.latitude, target.coordinate.longitude)}"
                        + if (named != null) " · 基準点${placeAnchors(named).size}か所" else " · 100m以内の滞在",
                    style = MaterialTheme.typography.bodySmall,
                    color = AppColors.inkSecondary,
                    maxLines = textLines(),
                    overflow = TextOverflow.Ellipsis,
                )
            }
            IconButton(onClick = { naming = true }) { Icon(Icons.Outlined.Edit, if (named != null) "場所の名前を変更" else "場所に名前を付ける", tint = AppColors.ink) }
            IconButton(onClick = onDismiss) { Icon(Icons.Outlined.Close, "閉じる", tint = AppColors.ink) }
        }
        val loaded = history
        if (loaded == null) {
            Box(Modifier.fillMaxWidth().padding(vertical = 32.dp), contentAlignment = Alignment.Center) {
                CircularProgressIndicator(Modifier.size(24.dp), color = AppColors.green, strokeWidth = 2.dp)
            }
            return@ModalBottomSheet
        }
        FlowRow(Modifier.fillMaxWidth().padding(horizontal = 20.dp), horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            SummaryChip(Icons.Outlined.Place, AppColors.green, "${loaded.visits.size}回")
            SummaryChip(Icons.Outlined.CalendarMonth, AppColors.teal, "${loaded.dayCount}日")
            SummaryChip(Icons.Outlined.History, AppColors.amber, "合計${activityDurationLabel(loaded.totalDurationMs)}")
        }
        LazyColumn(
            Modifier.fillMaxWidth().heightIn(max = maxListHeight),
            contentPadding = PaddingValues(bottom = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding() + 16.dp),
        ) {
            if (named != null) {
                item(key = "place-settings") {
                    PlaceSettings(named, droppedAnchors, onUpdate = { droppedAnchors = 0; onUpdatePlace(it) }, onMerge = { merging = true })
                }
            }
            loaded.visits.lastOrNull()?.let { first ->
                item(key = "place-start") {
                    Text(
                        "${formatDate(dayKey(first.startedAt))}から記録",
                        style = MaterialTheme.typography.labelMedium,
                        color = AppColors.inkTertiary,
                        modifier = Modifier.padding(start = 20.dp, end = 20.dp, top = 8.dp, bottom = 4.dp),
                    )
                }
            }
            items(days, key = { it.first }) { (day, visits) ->
                Row(
                    Modifier.fillMaxWidth().clickable(onClickLabel = "この日を表示") { onOpenDay(day) }.padding(start = 20.dp, end = 16.dp, top = 10.dp, bottom = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Column(Modifier.weight(1f)) {
                        Text(formatDate(day), style = MaterialTheme.typography.titleSmall, color = AppColors.ink)
                        visits.forEach { visit ->
                            RowSubtitle("${formatTime(visit.startedAt)}–${formatTime(visit.endedAt)} · ${activityDurationLabel(visit.durationMs)}")
                        }
                    }
                    Icon(Icons.Outlined.ChevronRight, null, tint = AppColors.inkTertiary)
                }
            }
        }
    }
}

/** The radius of a named place and the anchors added to it. */
@Composable
private fun PlaceSettings(place: NamedPlace, droppedAnchors: Int, onUpdate: (NamedPlace) -> Unit, onMerge: () -> Unit) {
    val radius = place.radiusMeters ?: DEFAULT_PLACE_RADIUS_METERS
    val anchors = placeAnchors(place)
    Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text("半径", style = MaterialTheme.typography.labelLarge, color = AppColors.inkSecondary, modifier = Modifier.weight(1f))
            Row(Modifier.selectableGroup(), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                listOf(50.0, 100.0, 200.0, 300.0).forEach { option ->
                    val selected = kotlin.math.abs(radius - option) < 0.5
                    Text(
                        "${option.toInt()}m",
                        style = MaterialTheme.typography.labelLarge,
                        color = if (selected) AppColors.onGreenContainer else AppColors.inkSecondary,
                        modifier = Modifier.clip(CircleShape)
                            .background(if (selected) AppColors.greenContainer else AppColors.surfaceMuted)
                            .selectable(selected, role = Role.RadioButton) { onUpdate(place.copy(radiusMeters = option, updatedAt = System.currentTimeMillis())) }
                            .semantics { contentDescription = "半径${option.toInt()}メートル" }
                            .padding(horizontal = 10.dp, vertical = 5.dp),
                    )
                }
            }
        }
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text("基準点 ${anchors.size}か所", style = MaterialTheme.typography.labelLarge, color = AppColors.inkSecondary, modifier = Modifier.weight(1f))
            TextButton(onClick = onMerge) { Text("近くの場所をまとめる") }
        }
        if (droppedAnchors > 0) {
            Text(
                "追加できる基準点は${MAX_PLACE_ANCHORS}か所までのため、${droppedAnchors}か所をまとめられませんでした",
                style = MaterialTheme.typography.bodySmall,
                color = AppColors.danger,
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
            )
        }
        anchors.drop(1).forEach { anchor ->
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    "${formatCoordinates(anchor.latitude, anchor.longitude)} · ${anchor.radiusMeters.toInt()}m",
                    style = MaterialTheme.typography.bodySmall.tabular,
                    color = AppColors.inkSecondary,
                    maxLines = textLines(),
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                TextButton(onClick = {
                    onUpdate(place.copy(anchors = place.anchors - anchor, updatedAt = System.currentTimeMillis()))
                }) { Text("外す") }
            }
        }
    }
}

internal data class MergedAnchors(val anchors: List<PlaceAnchor>, /** How many did not fit. */ val dropped: Int)

/** The anchors of [target] with [added] after them, up to the limit. */
internal fun mergedAnchors(target: NamedPlace, added: List<PlaceAnchor>): MergedAnchors {
    val all = target.anchors + added
    return MergedAnchors(all.take(MAX_PLACE_ANCHORS), maxOf(0, all.size - MAX_PLACE_ANCHORS))
}

private data class MergeCandidate(
    val key: String,
    val label: String,
    val detail: String,
    val distanceMeters: Double,
    val coordinate: LatLng,
    val namedPlace: NamedPlace?,
)

/** Places within a kilometer of [target], nearest first, ready to be merged into it. */
@Composable
private fun MergePlacesDialog(
    target: NamedPlace,
    allPlaces: List<AllTimeStayPlace>?,
    onDismiss: () -> Unit,
    onAddAnchor: (PlaceAnchor) -> Unit,
    onMergeNamed: (NamedPlace) -> Unit,
) {
    val targetAnchors = placeAnchors(target)
    val candidates = remember(target, allPlaces, NamedPlaces.places) {
        val unnamed = allPlaces.orEmpty().filter { it.placeId == null }.map { place ->
            val distance = targetAnchors.minOf { distanceMeters(LatLng(it.latitude, it.longitude), place.coordinate) }
            MergeCandidate(
                key = "stay:${place.id}",
                label = formatCoordinates(place.coordinate.latitude, place.coordinate.longitude),
                detail = "${place.visits.size}回 · ${formatDistance(distance)}",
                distanceMeters = distance,
                coordinate = place.coordinate,
                namedPlace = null,
            )
        }
        val named = NamedPlaces.places.filter { !it.deleted && it.id != target.id }.map { place ->
            val anchors = placeAnchors(place)
            val distance = targetAnchors.minOf { from ->
                anchors.minOf { to -> distanceMeters(LatLng(from.latitude, from.longitude), LatLng(to.latitude, to.longitude)) }
            }
            MergeCandidate(
                key = "named:${place.id}",
                label = place.name,
                detail = "名前付きの場所 · ${formatDistance(distance)}",
                distanceMeters = distance,
                coordinate = LatLng(place.latitude, place.longitude),
                namedPlace = place,
            )
        }
        (unnamed + named).filter { it.distanceMeters <= 1000.0 }.sortedBy(MergeCandidate::distanceMeters)
    }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("近くの場所をまとめる", style = MaterialTheme.typography.dialogTitle) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(
                    "1km以内の場所を近い順に表示します。まとめると、その場所の基準点に追加されます。",
                    style = MaterialTheme.typography.bodyMedium,
                    color = AppColors.inkSecondary,
                )
                if (target.anchors.size >= MAX_PLACE_ANCHORS) {
                    Text("これ以上基準点を追加できません（${MAX_PLACE_ANCHORS}か所まで）", style = MaterialTheme.typography.titleSmall, color = AppColors.ink)
                    return@Column
                }
                if (candidates.isEmpty()) {
                    Text("1km以内にまとめられる場所はありません", style = MaterialTheme.typography.bodyMedium, color = AppColors.inkTertiary)
                }
                candidates.forEach { candidate ->
                    Row(
                        Modifier.fillMaxWidth()
                            .clip(MaterialTheme.shapes.small)
                            .clickable(onClickLabel = "まとめる") {
                                candidate.namedPlace?.let(onMergeNamed) ?: onAddAnchor(PlaceAnchor(candidate.coordinate.latitude, candidate.coordinate.longitude, DEFAULT_PLACE_RADIUS_METERS))
                            }
                            .padding(vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        IconBadge(Icons.Outlined.Place, AppColors.green, AppColors.greenContainer, size = 36.dp, iconSize = 18.dp)
                        Column(Modifier.weight(1f).padding(start = 10.dp)) {
                            Text(candidate.label, style = MaterialTheme.typography.bodyLarge, color = AppColors.ink, maxLines = textLines(), overflow = TextOverflow.Ellipsis)
                            Text(candidate.detail, style = MaterialTheme.typography.bodySmall.tabular, color = AppColors.inkSecondary)
                        }
                    }
                }
            }
        },
        confirmButton = { TextButton(onClick = onDismiss) { Text("閉じる") } },
    )
}

/** Names a place, renames it, or removes its name (an empty name). */
@Composable
internal fun PlaceNameDialog(current: NamedPlace?, suggestion: String? = null, onDismiss: () -> Unit, onSave: (String) -> Unit) {
    var name by remember { mutableStateOf(current?.name ?: suggestion.orEmpty()) }
    val trimmed = name.trim()
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(if (current != null) "場所の名前を変更" else "場所に名前を付ける", style = MaterialTheme.typography.dialogTitle) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text("自宅や職場などの名前を付けると、住所の代わりに表示されます。ログイン中は他の端末にも同期されます。", style = MaterialTheme.typography.bodyMedium, color = AppColors.inkSecondary)
                OutlinedTextField(value = name, onValueChange = { name = it.take(80) }, label = { Text("名前") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                if (current != null) TextButton(onClick = { onSave("") }) { Text("名前を削除", color = AppColors.danger) }
            }
        },
        confirmButton = { TextButton(onClick = { onSave(trimmed) }, enabled = trimmed.isNotEmpty() && trimmed != current?.name) { Text("保存") } },
        dismissButton = { TextButton(onClick = onDismiss) { Text("キャンセル") } },
    )
}
