package com.remo.app

import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.paneTitle
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.runtime.rememberCoroutineScope
import kotlinx.coroutines.launch
import android.graphics.Bitmap
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.AutoFixHigh
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.DeleteOutline
import androidx.compose.material.icons.outlined.EditLocationAlt
import androidx.compose.material.icons.outlined.ExpandLess
import androidx.compose.material.icons.outlined.ExpandMore
import androidx.compose.material.icons.outlined.ImageNotSupported
import androidx.compose.material.icons.outlined.LocationOff
import androidx.compose.material.icons.outlined.PlayCircle
import androidx.compose.material.icons.outlined.Restore
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.foundation.text.KeyboardOptions
import com.google.android.gms.maps.model.LatLng
import java.util.Locale

private data class DisplayPhoto(val entry: LogEntry, val digest: String? = null) {
    val key: String get() = "${entry.id}:${digest ?: "local"}"
}

/**
 * The backed-up previews are small copies. They stand in for photos this device
 * no longer has, and show every photo of a record that has several once all of
 * them are backed up; otherwise the photo on the device is shown.
 */
internal fun showsBackedUpPreviews(previewCount: Int, photoCount: Int, onDevice: Boolean): Boolean =
    previewCount > 0 && (!onDevice || (photoCount > 1 && previewCount >= photoCount))

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun PhotoListSheet(entries: List<LogEntry>, photos: List<LibraryPhoto>, estimatedIds: Set<String>, onDismiss: () -> Unit, onEditLocation: (LogEntry) -> Unit) {
    var selectedPhoto by remember { mutableStateOf<DisplayPhoto?>(null) }
    var remoteIDs by remember { mutableStateOf<Map<String, List<String>>>(emptyMap()) }
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = false)
    val maxGridHeight = with(LocalDensity.current) { (LocalWindowInfo.current.containerSize.height * 0.7f).toDp() }
    val sorted = remember(entries) { entries.sortedBy(LogEntry::startedAt) }
    LaunchedEffect(sorted) {
        for (entry in sorted) {
            val ids = runCatching { PhotoBackup.remoteIDs(entry.id) }.getOrDefault(emptyList())
            remoteIDs = remoteIDs + (entry.id to ids)
        }
    }
    val displayed = sorted.flatMap { entry ->
        val previews = remoteIDs[entry.id].orEmpty()
        if (showsBackedUpPreviews(previews.size, entry.photoCount, nearestLibraryPhoto(entry, photos) != null)) previews.map { DisplayPhoto(entry, it) }
        else listOf(DisplayPhoto(entry))
    }
    val sheetTitle = tr("写真と動画")
    val scope = rememberCoroutineScope()
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        modifier = Modifier.closeOnEscape(onDismiss).semantics { paneTitle = sheetTitle },
        sheetState = sheetState,
        containerColor = AppColors.surface,
        dragHandle = { SheetHandle() },
    ) {
        Row(Modifier.fillMaxWidth().padding(start = 20.dp, end = 8.dp, bottom = 12.dp), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text(sheetTitle, style = MaterialTheme.typography.headlineSmall, color = AppColors.ink, modifier = Modifier.asHeading())
                val first = sorted.first().startedAt
                val last = sorted.last().startedAt
                val range = if (formatTime(first) == formatTime(last)) formatTime(first) else "${formatTime(first)}–${formatTime(last)}"
                Text("${mediaSummary(sorted)} · $range", style = MaterialTheme.typography.bodySmall, color = AppColors.inkSecondary)
            }
            IconButton(onClick = onDismiss) { Icon(Icons.Outlined.Close, tr("閉じる"), tint = AppColors.ink) }
        }
        LazyVerticalGrid(
            columns = GridCells.Fixed(3),
            modifier = Modifier.fillMaxWidth().heightIn(max = maxGridHeight).padding(horizontal = 16.dp)
                // A half open sheet would leave the focused photo below the screen.
                .onFocusChanged { if (it.hasFocus) scope.launch { sheetState.expand() } },
            contentPadding = PaddingValues(bottom = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding() + 16.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp),
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            items(displayed, key = DisplayPhoto::key) { item ->
                PhotoGridTile(item.entry, nearestLibraryPhoto(item.entry, photos), item.digest) { selectedPhoto = item }
            }
        }
    }
    selectedPhoto?.let { selected ->
        PhotoViewerDialog(selected.entry, nearestLibraryPhoto(selected.entry, photos), photos, selected.digest, selected.entry.id in estimatedIds, { selectedPhoto = null }) {
            selectedPhoto = null; onEditLocation(selected.entry)
        }
    }
}

@Composable
private fun PhotoGridTile(entry: LogEntry, libraryPhoto: LibraryPhoto?, digest: String?, onClick: () -> Unit) {
    val spoken = spokenLabel(formatTime(entry.startedAt), mediaCountLabel(entry))
    Box(
        Modifier.fillMaxWidth().aspectRatio(1f).clickable(onClick = onClick)
            .clearAndSetSemantics { contentDescription = spoken; role = Role.Button; onClick { onClick(); true } },
    ) {
        if (digest == null) PhotoThumbnail(entry, libraryPhoto, Modifier.fillMaxSize(), requestSize = 256)
        else {
            var image by remember(entry.id, digest) { mutableStateOf<Bitmap?>(null) }
            LaunchedEffect(entry.id, digest) { image = runCatching { PhotoBackup.remoteImage(entry.id, digest) }.getOrNull() }
            Box(Modifier.fillMaxSize().background(AppColors.amberContainer), contentAlignment = Alignment.Center) {
                image?.let { Image(it.asImageBitmap(), null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop) }
                    ?: Icon(Icons.Outlined.ImageNotSupported, null, tint = AppColors.amber)
            }
        }
        // A backed-up video shows its poster frame, so mark it as video again.
        if (entry.mediaType == MediaType.VIDEO) {
            Icon(Icons.Outlined.PlayCircle, null, tint = Color.White, modifier = Modifier.align(Alignment.TopStart).padding(4.dp).size(18.dp))
        }
        Box(
            Modifier.align(Alignment.BottomStart).fillMaxWidth()
                .background(Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = 0.5f))), MaterialTheme.shapes.small)
                .padding(horizontal = 8.dp, vertical = 6.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(formatTime(entry.startedAt), style = MaterialTheme.typography.labelMedium.tabular, color = Color.White)
                Spacer(Modifier.weight(1f))
                if (entry.photoCount > 1) Text("${entry.photoCount}", style = MaterialTheme.typography.labelSmall.tabular, color = Color.White.copy(alpha = 0.85f))
            }
        }
    }
}

@Composable
private fun PhotoViewerDialog(entry: LogEntry, libraryPhoto: LibraryPhoto?, library: List<LibraryPhoto>, digest: String?, estimatedLocation: Boolean, onDismiss: () -> Unit, onEditLocation: () -> Unit) {
    val context = LocalContext.current
    var image by remember(entry.id, digest, libraryPhoto?.id) { mutableStateOf<Bitmap?>(null) }
    var loading by remember(entry.id, digest, libraryPhoto?.id) { mutableStateOf(true) }
    LaunchedEffect(entry.id, digest, libraryPhoto) {
        image = if (digest != null) runCatching { PhotoBackup.remoteImage(entry.id, digest) }.getOrNull()
            else runCatching { loadPhotoThumbnail(context, entry, libraryPhoto, 1800) }.getOrNull()
        loading = false
    }
    val isVideo = entry.mediaType == MediaType.VIDEO
    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
        StatusBarIcons(darkIcons = false)
        val pane = spokenLabel(if (isVideo) tr("動画") else tr("写真"), formatDayTime(entry.startedAt))
        Box(Modifier.fillMaxSize().background(Color.Black).semantics { paneTitle = pane }) {
            when {
                image != null -> Image(image!!.asImageBitmap(), pane, Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
                loading -> CircularProgressIndicator(Modifier.align(Alignment.Center).size(32.dp), color = Color.White, strokeWidth = 2.dp)
                else -> Column(Modifier.align(Alignment.Center).semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite }.padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                    Icon(Icons.Outlined.ImageNotSupported, null, tint = Color.White.copy(alpha = 0.6f), modifier = Modifier.size(40.dp))
                    Text(tr("端末の写真ライブラリに見つかりません"), style = MaterialTheme.typography.bodyMedium, color = Color.White.copy(alpha = 0.8f), modifier = Modifier.padding(top = 12.dp))
                    Text(tr("撮影日時と位置の記録だけが残っています"), style = MaterialTheme.typography.bodySmall, color = Color.White.copy(alpha = 0.6f), modifier = Modifier.padding(top = 4.dp))
                }
            }
            // Under the bars, so closing and correcting the location stay reachable while playing.
            if (isVideo) VideoOverlay(entry, digest, libraryPhoto, library, image, Modifier.fillMaxSize())
            Row(
                Modifier.align(Alignment.TopStart).fillMaxWidth()
                    .background(Brush.verticalGradient(listOf(Color.Black.copy(alpha = 0.6f), Color.Transparent)))
                    .statusBarsPadding().padding(start = 4.dp, end = 16.dp, top = 4.dp, bottom = 24.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                IconButton(onClick = onDismiss) { Icon(Icons.Outlined.Close, tr("閉じる"), tint = Color.White) }
                Column(Modifier.padding(start = 4.dp)) {
                    Text(formatDayTime(entry.startedAt), style = MaterialTheme.typography.titleSmall, color = Color.White)
                    Text(mediaCountLabel(entry), style = MaterialTheme.typography.bodySmall, color = Color.White.copy(alpha = 0.7f))
                }
            }
            Row(
                Modifier.align(Alignment.BottomStart).fillMaxWidth()
                    .background(Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = 0.6f))))
                    .navigationBarsPadding().padding(start = 20.dp, end = 16.dp, top = 24.dp, bottom = 16.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column(Modifier.weight(1f)) {
                    Text(formatCoordinates(entry), style = MaterialTheme.typography.bodySmall.tabular, color = Color.White.copy(alpha = 0.75f))
                    if (estimatedLocation) Text(tr("位置ログから推定"), style = MaterialTheme.typography.labelSmall, color = Color.White.copy(alpha = 0.6f))
                }
                Button(
                    onClick = onEditLocation,
                    colors = ButtonDefaults.buttonColors(containerColor = Color.White.copy(alpha = 0.16f), contentColor = Color.White),
                    contentPadding = PaddingValues(start = 12.dp, end = 16.dp),
                ) {
                    Icon(Icons.Outlined.EditLocationAlt, null, Modifier.size(18.dp))
                    Spacer(Modifier.size(8.dp))
                    Text(tr("位置を補正"))
                }
            }
        }
    }
}

@Composable
internal fun DetailDialog(entry: LogEntry, logs: List<LogEntry>, onDismiss: () -> Unit, onUpdate: (LogEntry) -> Unit, onDelete: () -> Unit) {
    if (entry.source == EventSource.PHOTO) {
        PhotoLocationDialog(entry, logs, onDismiss, onUpdate, onDelete)
        return
    }
    var confirmDelete by remember { mutableStateOf(false) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { DialogTitle(tr("位置の記録")) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(formatDateTime(entry.startedAt), style = MaterialTheme.typography.bodyMedium, color = AppColors.ink)
                Text(formatCoordinates(entry), style = MaterialTheme.typography.bodySmall.tabular, color = AppColors.inkSecondary)
            }
        },
        confirmButton = { TextButton(onClick = onDismiss) { Text(tr("閉じる")) } },
        dismissButton = { TextButton(onClick = { confirmDelete = true }) { Text(tr("削除"), color = AppColors.danger) } },
    )
    if (confirmDelete) ConfirmDeleteDialog(tr("この位置の記録を削除しますか？"), tr("この操作は元に戻せません。"), { confirmDelete = false }, onDelete)
}

@Composable
internal fun ConfirmDeleteDialog(title: String, message: String, onDismiss: () -> Unit, onConfirm: () -> Unit, confirmLabel: String = tr("削除する")) {
    AlertDialog(
        onDismissRequest = onDismiss,
        icon = { Icon(Icons.Outlined.DeleteOutline, null, tint = AppColors.danger) },
        title = { DialogTitle(title, TextAlign.Center) },
        text = { Text(message, style = MaterialTheme.typography.bodyMedium, color = AppColors.inkSecondary, modifier = Modifier.verticalScroll(rememberScrollState())) },
        confirmButton = { TextButton(onClick = { onDismiss(); onConfirm() }) { Text(confirmLabel, color = AppColors.danger) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text(tr("キャンセル")) } },
    )
}

private fun locationSourceLabel(entry: LogEntry): String = when {
    !hasUsableCoordinates(entry.latitude, entry.longitude) -> tr("位置情報なし")
    entry.locationSource == PhotoLocationSource.INFERRED -> tr("位置ログから補正済み")
    entry.locationSource == PhotoLocationSource.MANUAL -> tr("手動で補正済み")
    else -> tr("撮影時の位置")
}

private fun editableCoordinate(value: Double?): String = value?.let { "%.6f".format(Locale.US, it) }.orEmpty()

@Composable
private fun PhotoLocationDialog(entry: LogEntry, logs: List<LogEntry>, onDismiss: () -> Unit, onUpdate: (LogEntry) -> Unit, onDelete: () -> Unit) {
    var latitudeText by remember(entry.id, entry.latitude) { mutableStateOf(editableCoordinate(entry.latitude)) }
    var longitudeText by remember(entry.id, entry.longitude) { mutableStateOf(editableCoordinate(entry.longitude)) }
    var showManualInput by remember { mutableStateOf(false) }
    var confirmDelete by remember { mutableStateOf(false) }
    val coordinate = draftCoordinate(latitudeText, longitudeText)
    val current = if (hasUsableCoordinates(entry.latitude, entry.longitude)) LatLng(entry.latitude!!, entry.longitude!!) else null
    val original = if (hasUsableCoordinates(entry.originalLatitude, entry.originalLongitude)) LatLng(entry.originalLatitude!!, entry.originalLongitude!!) else null
    val suggestion = remember(entry, logs) { if (entry.locationSource == PhotoLocationSource.INFERRED || entry.photoLocationAutoPlacementDisabled) null else suggestPhotoLocation(entry, logs) }
    val changed = coordinate != null && (current == null || editableCoordinate(coordinate.latitude) != editableCoordinate(current.latitude) || editableCoordinate(coordinate.longitude) != editableCoordinate(current.longitude))

    // Applying or removing a position takes the pressed row away.
    val manualToggle = remember { FocusRequester() }
    val focusLater = rememberKeyboardFocus()

    fun save(nextCoordinate: LatLng?, source: PhotoLocationSource) {
        focusLater(manualToggle)
        val originalCoordinate = original ?: current
        onUpdate(entry.copy(
            latitude = nextCoordinate?.latitude,
            longitude = nextCoordinate?.longitude,
            originalLatitude = originalCoordinate?.latitude,
            originalLongitude = originalCoordinate?.longitude,
            locationSource = source,
            photoLocationAutoPlacementDisabled = source == PhotoLocationSource.EXIF,
            updatedAt = System.currentTimeMillis(),
        ))
    }

    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
        val pane = tr("写真の位置")
        Surface(Modifier.fillMaxSize().semantics { paneTitle = pane }, color = AppColors.background) {
            Column(Modifier.fillMaxSize()) {
                Row(Modifier.fillMaxWidth().statusBarsPadding().padding(start = 4.dp, end = 16.dp, top = 4.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                    IconButton(onClick = onDismiss) { Icon(Icons.Outlined.Close, tr("閉じる"), tint = AppColors.ink) }
                    Column(Modifier.padding(start = 4.dp)) {
                        Text(pane, style = MaterialTheme.typography.titleLarge, color = AppColors.ink, modifier = Modifier.asHeading())
                        Text("${formatDayTime(entry.startedAt)} · ${mediaCountLabel(entry)}", style = MaterialTheme.typography.bodySmall, color = AppColors.inkSecondary)
                    }
                }
                Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                    LocationPicker(coordinate, Modifier.padding(top = 8.dp)) { selected ->
                        latitudeText = editableCoordinate(selected.latitude)
                        longitudeText = editableCoordinate(selected.longitude)
                    }
                    Column(Modifier.padding(horizontal = 4.dp)) {
                        if (changed && coordinate != null) {
                            Text(
                                tr("選択した位置 {0}", formatCoordinates(coordinate.latitude, coordinate.longitude)),
                                style = MaterialTheme.typography.bodySmall.tabular,
                                color = AppColors.ink,
                                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                            )
                        }
                        Text(locationSourceLabel(entry), style = MaterialTheme.typography.titleSmall, color = AppColors.ink)
                        Text(formatCoordinates(entry), style = MaterialTheme.typography.bodySmall.tabular, color = AppColors.inkSecondary)
                        if (original != null && original != current) {
                            Text(tr("撮影時の位置  {0}", formatCoordinates(original.latitude, original.longitude)), style = MaterialTheme.typography.bodySmall.tabular, color = AppColors.inkTertiary, modifier = Modifier.padding(top = 2.dp))
                        }
                    }
                    suggestion?.let { candidate ->
                        Row(
                            Modifier.fillMaxWidth().background(AppColors.greenContainer, MaterialTheme.shapes.large).padding(start = 16.dp, end = 8.dp, top = 12.dp, bottom = 12.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            Icon(Icons.Outlined.AutoFixHigh, null, tint = AppColors.green, modifier = Modifier.size(24.dp))
                            Column(Modifier.weight(1f)) {
                                Text(tr("位置ログから候補があります"), style = MaterialTheme.typography.titleSmall, color = AppColors.onGreenContainer)
                                Text(tr("撮影の{0} · {1}", formatSuggestionTime(candidate.timeDistanceMs), formatSuggestionDistance(candidate.distanceFromOriginalMeters)), style = MaterialTheme.typography.bodySmall, color = AppColors.inkSecondary)
                            }
                            TextButton(onClick = {
                                latitudeText = editableCoordinate(candidate.latitude)
                                longitudeText = editableCoordinate(candidate.longitude)
                                save(LatLng(candidate.latitude, candidate.longitude), PhotoLocationSource.INFERRED)
                            }) { Text(tr("適用")) }
                        }
                    }
                    Surface(shape = MaterialTheme.shapes.large, color = AppColors.surface) {
                        Column {
                            ActionRow(
                                if (showManualInput) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore,
                                tr("緯度・経度を入力"),
                                modifier = Modifier.focusRequester(manualToggle),
                                expanded = showManualInput,
                            ) { showManualInput = !showManualInput }
                            if (showManualInput) {
                                val invalid = coordinate == null && (latitudeText.isNotBlank() || longitudeText.isNotBlank())
                                Row(Modifier.padding(start = 16.dp, end = 16.dp, bottom = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    OutlinedTextField(latitudeText, { latitudeText = it }, label = { Text(tr("緯度")) }, singleLine = true, isError = invalid, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Decimal, imeAction = ImeAction.Next), modifier = Modifier.weight(1f))
                                    OutlinedTextField(longitudeText, { longitudeText = it }, label = { Text(tr("経度")) }, singleLine = true, isError = invalid, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Decimal, imeAction = ImeAction.Done), keyboardActions = KeyboardActions(onDone = { if (changed) save(coordinate, PhotoLocationSource.MANUAL) }), modifier = Modifier.weight(1f))
                                }
                                if (invalid) {
                                    Text(tr("緯度・経度を数値で入力してください"), style = MaterialTheme.typography.bodySmall, color = AppColors.danger, modifier = Modifier.padding(start = 16.dp, bottom = 12.dp).semantics { liveRegion = LiveRegionMode.Polite })
                                }
                            }
                            if (original != null && entry.locationSource != PhotoLocationSource.EXIF) {
                                HorizontalDivider(Modifier.padding(start = 56.dp), color = AppColors.outline)
                                ActionRow(Icons.Outlined.Restore, tr("撮影時の位置に戻す")) {
                                    latitudeText = editableCoordinate(original.latitude)
                                    longitudeText = editableCoordinate(original.longitude)
                                    save(original, PhotoLocationSource.EXIF)
                                }
                            }
                            if (current != null) {
                                HorizontalDivider(Modifier.padding(start = 56.dp), color = AppColors.outline)
                                ActionRow(Icons.Outlined.LocationOff, tr("位置情報を削除")) { save(null, PhotoLocationSource.REMOVED) }
                            }
                            HorizontalDivider(Modifier.padding(start = 56.dp), color = AppColors.outline)
                            ActionRow(Icons.Outlined.DeleteOutline, tr("この写真の記録を削除"), tint = AppColors.danger) { confirmDelete = true }
                        }
                    }
                    Spacer(Modifier.height(8.dp))
                }
                Surface(color = AppColors.surface, shadowElevation = 8.dp) {
                    Button(
                        onClick = { save(coordinate, PhotoLocationSource.MANUAL) },
                        enabled = changed,
                        modifier = Modifier.fillMaxWidth().navigationBarsPadding().padding(16.dp).heightIn(min = 48.dp),
                    ) { Text(tr("この位置で保存")) }
                }
            }
        }
    }
    if (confirmDelete) {
        ConfirmDeleteDialog(tr("この写真の記録を削除しますか？"), tr("Remoのタイムラインから削除します。端末の写真そのものは削除されません。"), { confirmDelete = false }, onDelete)
    }
}

@Composable
internal fun ActionRow(
    icon: ImageVector,
    title: String,
    tint: Color = AppColors.green,
    subtitle: String? = null,
    trailing: (@Composable () -> Unit)? = null,
    modifier: Modifier = Modifier,
    /** Makes the row a switch. */
    checked: Boolean? = null,
    /** Whether what the row opens is open. */
    expanded: Boolean? = null,
    onClick: (() -> Unit)?,
) {
    val state = expanded?.let { if (it) tr("展開中") else tr("折りたたみ中") }
    val action = when {
        // Still read as one.
        onClick == null -> Modifier.semantics(mergeDescendants = true) {}
        checked != null -> Modifier.toggleable(checked, role = Role.Switch) { onClick() }
        else -> Modifier.clickable(role = Role.Button, onClick = onClick)
    }
    Row(
        modifier.fillMaxWidth().heightIn(min = 56.dp)
            .then(action)
            .then(if (state != null) Modifier.semantics { stateDescription = state } else Modifier)
            .padding(horizontal = 16.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        Icon(icon, null, tint = tint, modifier = Modifier.size(24.dp))
        Column(Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.bodyLarge, color = if (tint == AppColors.danger) AppColors.danger else AppColors.ink)
            subtitle?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = AppColors.inkSecondary, modifier = Modifier.padding(top = 2.dp)) }
        }
        trailing?.invoke()
    }
}

private fun draftCoordinate(latitudeText: String, longitudeText: String): LatLng? {
    val latitude = latitudeText.trim().toDoubleOrNull()
    val longitude = longitudeText.trim().toDoubleOrNull()
    return if (hasUsableCoordinates(latitude, longitude)) LatLng(latitude!!, longitude!!) else null
}

private fun formatSuggestionTime(value: Long): String {
    val minutes = value / 60_000L
    return if (minutes < 1) tr("1分以内") else tr("約{0}分以内", minutes)
}

private fun formatSuggestionDistance(value: Double?): String = when {
    value == null -> tr("元の位置との距離は不明")
    value < 1_000 -> tr("元の位置から約{0}m", value.toInt())
    else -> tr("元の位置から約{0}km", "%.1f".format(Locale.US, value / 1_000))
}
