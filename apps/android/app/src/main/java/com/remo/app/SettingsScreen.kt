package com.remo.app

import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.error
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.paneTitle
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.Logout
import androidx.compose.material.icons.outlined.Bedtime
import androidx.compose.material.icons.outlined.CalendarMonth
import androidx.compose.material.icons.outlined.Category
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.ChevronRight
import androidx.compose.material.icons.outlined.CloudDone
import androidx.compose.material.icons.outlined.CloudUpload
import androidx.compose.material.icons.outlined.Contrast
import androidx.compose.material.icons.outlined.DeleteOutline
import androidx.compose.material.icons.outlined.Description
import androidx.compose.material.icons.outlined.FileOpen
import androidx.compose.material.icons.outlined.IosShare
import androidx.compose.material.icons.outlined.Key
import androidx.compose.material.icons.outlined.Language
import androidx.compose.material.icons.outlined.LocationOn
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material.icons.outlined.MailOutline
import androidx.compose.material.icons.outlined.MyLocation
import androidx.compose.material.icons.outlined.Person
import androidx.compose.material.icons.outlined.PersonRemove
import androidx.compose.material.icons.outlined.PhotoLibrary
import androidx.compose.material.icons.outlined.Videocam
import androidx.compose.material.icons.outlined.WarningAmber
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.foundation.text.KeyboardOptions
import kotlinx.coroutines.launch

internal data class SettingsState(
    val autoCapture: Boolean,
    /** Location capture does not need this; it only changes what the screen says. */
    val online: Boolean,
    val locationAccess: LocationAccess,
    val photoAccess: Boolean,
    val photoLocationAccess: Boolean,
    /** null when Health Connect is not available on this device. */
    val sleepAccess: Boolean?,
    val syncStatus: String,
    val lastBackupAt: Long?,
    /** Records the server refused: they are stored here but not in the backup. */
    val rejectedCount: Int,
    val user: RemoUser?,
    /** The signed-in account backs videos up in low resolution. */
    val videoClips: Boolean,
)

internal class SettingsActions(
    val onBack: () -> Unit,
    val onCapture: () -> Unit,
    val onLocationAccess: () -> Unit,
    val onPhotos: () -> Unit,
    val onSleep: () -> Unit,
    val onExport: () -> Unit,
    val onImport: () -> Unit,
    val onDeleteAll: () -> Unit,
    val onBackup: () -> Unit,
    val onOpenAuth: () -> Unit,
    val onSignOut: () -> Unit,
    val onDeleteAccount: () -> Unit,
    val onChangeEmail: () -> Unit,
    val onChangePassword: () -> Unit,
    val onDisplaySettings: (DisplaySettings) -> Unit,
    val onApiTokens: () -> Unit,
    val onVideoClips: (Boolean) -> Unit,
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SettingsScreen(state: SettingsState, actions: SettingsActions) {
    var confirmVideoClips by remember { mutableStateOf(false) }
    var licenses by remember { mutableStateOf<LicenseKind?>(null) }
    licenses?.let { kind -> LicensesDialog(kind) { licenses = null } }
    if (confirmVideoClips) VideoClipConfirmDialog({ confirmVideoClips = false }) { actions.onVideoClips(true) }
    val backButton = remember { FocusRequester() }
    val focusLater = rememberKeyboardFocus()
    LaunchedEffect(Unit) { focusLater(backButton) }
    val screenTitle = tr("設定")
    Scaffold(
        modifier = Modifier.semantics { paneTitle = screenTitle },
        containerColor = AppColors.background,
        topBar = {
            TopAppBar(
                title = { Text(screenTitle, style = MaterialTheme.typography.titleLarge, modifier = Modifier.asHeading()) },
                navigationIcon = { IconButton(onClick = actions.onBack, modifier = Modifier.focusRequester(backButton)) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, tr("戻る")) } },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = AppColors.background, scrolledContainerColor = AppColors.background),
            )
        },
    ) { padding ->
        LazyColumn(
            Modifier.fillMaxSize().padding(top = padding.calculateTopPadding()),
            contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 8.dp, bottom = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding() + 32.dp),
            verticalArrangement = Arrangement.spacedBy(24.dp),
        ) {
            item {
                SettingsGroup(tr("記録")) {
                    ActionRow(
                        Icons.Outlined.LocationOn,
                        tr("位置情報の記録"),
                        subtitle = CaptureStatusText.settingsSubtitle(state.autoCapture, state.online),
                        trailing = { RowSwitch(state.autoCapture) },
                        checked = state.autoCapture,
                        onClick = actions.onCapture,
                    )
                    if (state.autoCapture && !state.online) {
                        GroupDivider()
                        Text(
                            CaptureStatusText.OFFLINE_FOOTER,
                            style = MaterialTheme.typography.bodySmall,
                            color = AppColors.inkSecondary,
                            modifier = Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
                        )
                    }
                    GroupDivider()
                    // Anything short of "all the time" still records, so it is a warning rather than an error.
                    val locationReady = state.locationAccess == LocationAccess.ALWAYS
                    ActionRow(
                        if (locationReady) Icons.Outlined.MyLocation else Icons.Outlined.WarningAmber,
                        tr("位置情報の許可"),
                        tint = if (locationReady) AppColors.green else AppColors.amber,
                        subtitle = when (state.locationAccess) {
                            LocationAccess.ALWAYS -> tr("常に許可されています。アプリを閉じている間も記録できます")
                            LocationAccess.WHILE_IN_USE -> tr("「常に許可」になっていません。端末の再起動後やシステムがアプリを終了した後に、Remoを開くまで記録が止まることがあります")
                            LocationAccess.APPROXIMATE -> tr("おおよその位置だけが許可されています。滞在や移動を正しく記録するには「正確な位置情報」が必要です")
                            LocationAccess.NONE -> tr("位置情報が許可されていません。記録するには許可が必要です")
                        },
                        trailing = {
                            TrailingLabel(
                                when (state.locationAccess) {
                                    LocationAccess.ALWAYS -> tr("許可済み")
                                    LocationAccess.WHILE_IN_USE -> tr("常に許可する")
                                    LocationAccess.APPROXIMATE -> tr("正確にする")
                                    LocationAccess.NONE -> tr("許可する")
                                },
                                emphasized = !locationReady,
                            )
                        },
                        onClick = actions.onLocationAccess,
                    )
                    GroupDivider()
                    val photosReady = state.photoAccess && state.photoLocationAccess
                    ActionRow(
                        Icons.Outlined.PhotoLibrary,
                        tr("写真と動画"),
                        subtitle = when {
                            !state.photoAccess -> tr("撮影日時と位置をタイムラインに表示するには許可が必要です")
                            !state.photoLocationAccess -> tr("写真の位置情報へのアクセスを許可してください")
                            else -> tr("撮影日時と位置を読み込んでいます")
                        },
                        trailing = { TrailingLabel(if (photosReady) tr("許可済み") else tr("許可する"), emphasized = !photosReady) },
                        onClick = actions.onPhotos,
                    )
                    state.sleepAccess?.let { sleepAccess ->
                        GroupDivider()
                        ActionRow(
                            Icons.Outlined.Bedtime,
                            tr("睡眠"),
                            subtitle = if (sleepAccess) tr("ヘルスコネクトの睡眠をタイムラインに表示し、ログイン中はバックアップしています") else tr("ヘルスコネクトの睡眠をタイムラインに表示します。許可するとログイン中はバックアップも行います"),
                            trailing = { TrailingLabel(if (sleepAccess) tr("許可済み") else tr("許可する"), emphasized = !sleepAccess) },
                            onClick = actions.onSleep,
                        )
                    }
                }
            }
            item {
                if (state.user == null) BackupSignInCard(actions.onOpenAuth) else SettingsGroup(tr("バックアップ")) {
                    val backedUp = state.lastBackupAt != null
                    // Everything else may be backed up, but a refused record is
                    // not: the status must not claim a complete backup.
                    val statusText = if (state.syncStatus == BackupCoordinator.STATUS_DONE && state.rejectedCount > 0) {
                        tr("バックアップ済み（{0}件は送信できません）", state.rejectedCount)
                    } else {
                        tr(state.syncStatus)
                    }
                    val backUpNow = tr("今すぐバックアップ")
                    ActionRow(
                        if (backedUp) Icons.Outlined.CloudDone else Icons.Outlined.CloudUpload,
                        statusText,
                        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                        subtitle = listOfNotNull(
                            state.lastBackupAt?.let { tr("最終バックアップ {0}", formatBackupTime(it)) } ?: tr("まだバックアップされていません"),
                            state.rejectedCount.takeIf { it > 0 }?.let { tr("バックアップできない記録 {0}件", it) },
                        ).joinToString("\n"),
                        trailing = { TextButton(onClick = actions.onBackup, modifier = Modifier.semantics { contentDescription = backUpNow }) { Text(tr("今すぐ")) } },
                        onClick = null,
                    )
                    GroupDivider()
                    // Turning it on records voices too, so it is confirmed first.
                    val toggleVideoClips = { if (state.videoClips) actions.onVideoClips(false) else confirmVideoClips = true }
                    ActionRow(
                        Icons.Outlined.Videocam,
                        tr("動画も低解像度でバックアップ"),
                        subtitle = tr("Wi-Fi接続時に、先頭60秒までを音声つきでクラウドへ保存します"),
                        trailing = { RowSwitch(state.videoClips) },
                        checked = state.videoClips,
                        onClick = { toggleVideoClips() },
                    )
                    GroupDivider()
                    ActionRow(Icons.Outlined.Key, tr("AIツールとの接続（MCP）"), subtitle = tr("バックアップした滞在・移動・写真をAIツールから読み取り、編集できるようにします"), trailing = { Chevron() }, onClick = actions.onApiTokens)
                }
            }
            if (state.user != null) item {
                SettingsGroup(tr("アカウント")) {
                    ActionRow(Icons.Outlined.Person, state.user.email.ifBlank { tr("アカウント") }, subtitle = tr("ログイン中"), onClick = null)
                    GroupDivider()
                    ActionRow(Icons.Outlined.MailOutline, tr("メールアドレスを変更"), trailing = { Chevron() }, onClick = actions.onChangeEmail)
                    GroupDivider()
                    ActionRow(Icons.Outlined.Lock, tr("パスワードを変更"), trailing = { Chevron() }, onClick = actions.onChangePassword)
                    GroupDivider()
                    ActionRow(Icons.AutoMirrored.Outlined.Logout, tr("ログアウト"), onClick = actions.onSignOut)
                    GroupDivider()
                    ActionRow(Icons.Outlined.PersonRemove, tr("アカウントを削除"), tint = AppColors.danger, onClick = actions.onDeleteAccount)
                }
            }
            item {
                SettingsGroup(tr("表示")) {
                    ChoiceRow(Icons.Outlined.Contrast, tr("テーマ"), AppTheme.entries, Preferences.theme, { it.label }) {
                        actions.onDisplaySettings(DisplaySettings(theme = it))
                    }
                    GroupDivider()
                    ChoiceRow(Icons.Outlined.Language, tr("言語"), AppLanguage.entries, Preferences.language, { it.label }) {
                        actions.onDisplaySettings(DisplaySettings(language = it))
                    }
                }
            }
            item {
                SettingsGroup(tr("データ")) {
                    ActionRow(Icons.Outlined.IosShare, tr("JSONをエクスポート"), subtitle = tr("期間を指定して位置と写真の情報、許可している場合は睡眠、記録の診断ログを書き出します"), trailing = { Chevron() }, onClick = actions.onExport)
                    GroupDivider()
                    ActionRow(Icons.Outlined.FileOpen, tr("JSONをインポート"), subtitle = tr("書き出したファイルから記録を読み込みます"), trailing = { Chevron() }, onClick = actions.onImport)
                }
            }
            item {
                SettingsGroup(tr("法的情報")) {
                    ActionRow(Icons.Outlined.Description, tr("オープンソースライセンス"), trailing = { Chevron() }, onClick = { licenses = LicenseKind.OpenSource })
                    GroupDivider()
                    ActionRow(Icons.Outlined.Category, tr("同梱アセット"), trailing = { Chevron() }, onClick = { licenses = LicenseKind.BundledAssets })
                }
            }
            item {
                SettingsGroup(tr("削除")) {
                    ActionRow(Icons.Outlined.DeleteOutline, tr("すべての記録を削除"), tint = AppColors.danger, onClick = actions.onDeleteAll)
                }
            }
            item {
                Text(
                    tr("Remo {0}\n記録は端末に保存されます。ログイン中は、記録と、写真・動画の縮小画像をバックアップします", BuildConfig.VERSION_NAME),
                    style = MaterialTheme.typography.bodySmall,
                    color = AppColors.inkTertiary,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        }
    }
}

@Composable
private fun VideoClipConfirmDialog(onDismiss: () -> Unit, onConfirm: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { DialogTitle(tr("動画をバックアップしますか？")) },
        text = {
            Text(
                tr("動画の先頭60秒までを、低解像度で音声も含めてクラウドへ保存します。周りの会話なども残ります。Wi-Fi接続時だけ送信し、元の動画は送信しません。オフにしても保存済みの動画は残り、タイムラインの記録を削除すると消えます。"),
                modifier = Modifier.verticalScroll(rememberScrollState()),
                style = MaterialTheme.typography.bodyMedium,
                color = AppColors.inkSecondary,
            )
        },
        confirmButton = { TextButton(onClick = { onDismiss(); onConfirm() }) { Text(tr("オンにする")) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text(tr("キャンセル")) } },
    )
}

@Composable
private fun SettingsGroup(title: String, content: @Composable ColumnScope.() -> Unit) {
    Column {
        SectionLabel(title, Modifier.padding(start = 4.dp, bottom = 8.dp))
        Surface(shape = MaterialTheme.shapes.large, color = AppColors.surface) {
            Column(content = content)
        }
    }
}

/** A row that chooses one of a few values from a menu. */
@Composable
private fun <T> ChoiceRow(icon: ImageVector, title: String, options: List<T>, selected: T, label: (T) -> String, onSelect: (T) -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    ActionRow(
        icon,
        title,
        trailing = {
            Box {
                TrailingLabel(label(selected), emphasized = false)
                DropdownMenu(expanded, { expanded = false }, containerColor = AppColors.surface) {
                    options.forEach { option ->
                        DropdownMenuItem(
                            text = { Text(label(option)) },
                            trailingIcon = if (option == selected) ({ Icon(Icons.Outlined.Check, null) }) else null,
                            modifier = Modifier.semantics { this.selected = option == selected },
                            onClick = {
                                expanded = false
                                if (option != selected) onSelect(option)
                            },
                        )
                    }
                }
            }
        },
        onClick = { expanded = true },
    )
}

/** The look of a row's switch; the row itself is what toggles. */
@Composable
private fun RowSwitch(checked: Boolean) = Switch(
    checked = checked,
    onCheckedChange = null,
    modifier = Modifier.minimumInteractiveComponentSize(),
    colors = SwitchDefaults.colors(checkedTrackColor = AppColors.green, uncheckedTrackColor = AppColors.surfaceMuted),
)

@Composable
private fun GroupDivider() = HorizontalDivider(Modifier.padding(start = 56.dp), color = AppColors.outline)

@Composable
private fun Chevron() = Icon(Icons.Outlined.ChevronRight, null, tint = AppColors.inkTertiary, modifier = Modifier.size(20.dp))

@Composable
private fun TrailingLabel(text: String, emphasized: Boolean) {
    Text(text, style = MaterialTheme.typography.labelLarge, color = if (emphasized) AppColors.green else AppColors.inkTertiary)
}

@Composable
private fun BackupSignInCard(onOpenAuth: () -> Unit) {
    Column {
        SectionLabel(tr("バックアップ"), Modifier.padding(start = 4.dp, bottom = 8.dp))
        Surface(shape = MaterialTheme.shapes.large, color = AppColors.surface) {
            Column(Modifier.padding(16.dp)) {
                Row(horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                    Icon(Icons.Outlined.CloudUpload, null, tint = AppColors.green, modifier = Modifier.size(24.dp))
                    Column(Modifier.weight(1f)) {
                        Text(tr("クラウドにバックアップ"), style = MaterialTheme.typography.titleSmall, color = AppColors.ink)
                        Text(tr("ログインすると記録と、写真・動画の縮小画像をバックアップします。元の写真と動画は送信しません。"), style = MaterialTheme.typography.bodySmall, color = AppColors.inkSecondary, modifier = Modifier.padding(top = 2.dp))
                    }
                }
                Button(onClick = onOpenAuth, modifier = Modifier.fillMaxWidth().padding(top = 16.dp).heightIn(min = 48.dp)) { Text(tr("ログイン・新規登録")) }
            }
        }
    }
}

@Composable
internal fun AccountDeletionDialog(onDismiss: () -> Unit, onDelete: suspend (String) -> String?) {
    val scope = rememberCoroutineScope()
    var password by remember { mutableStateOf("") }
    var error by remember { mutableStateOf<String?>(null) }
    var deleting by remember { mutableStateOf(false) }
    val passwordField = remember { FocusRequester() }
    val focusLater = rememberKeyboardFocus()
    fun delete() {
        if (password.isEmpty() || deleting) return
        deleting = true
        scope.launch {
            error = onDelete(password)
            deleting = false
            // The field was disabled meanwhile, which dropped its focus.
            if (error != null) focusLater(passwordField)
        }
    }
    AlertDialog(
        onDismissRequest = { if (!deleting) onDismiss() },
        icon = { Icon(Icons.Outlined.PersonRemove, null, tint = AppColors.danger) },
        title = { DialogTitle(tr("アカウントを削除しますか？"), TextAlign.Center) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(tr("アカウントとクラウドのバックアップを削除します。この操作は元に戻せません。この端末の記録は残ります。"), style = MaterialTheme.typography.bodyMedium, color = AppColors.inkSecondary)
                OutlinedTextField(
                    value = password,
                    onValueChange = { password = it; error = null },
                    label = { Text(tr("パスワード")) },
                    singleLine = true,
                    enabled = !deleting,
                    isError = error != null,
                    supportingText = error?.let { { Text(it, Modifier.semantics { liveRegion = LiveRegionMode.Polite }) } },
                    visualTransformation = PasswordVisualTransformation(),
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, imeAction = ImeAction.Done),
                    keyboardActions = KeyboardActions(onDone = { delete() }),
                    modifier = Modifier.fillMaxWidth().focusRequester(passwordField).then(error?.let { message -> Modifier.semantics { error(message) } } ?: Modifier),
                )
            }
        },
        confirmButton = {
            TextButton(
                enabled = password.isNotEmpty() && !deleting,
                onClick = ::delete,
            ) { Text(if (deleting) tr("削除中…") else tr("削除する"), color = if (password.isNotEmpty() && !deleting) AppColors.danger else AppColors.inkTertiary) }
        },
        dismissButton = { TextButton(enabled = !deleting, onClick = onDismiss) { Text(tr("キャンセル")) } },
    )
}

@Composable
internal fun ExportRangeDialog(
    startDate: String,
    endDate: String,
    /** Null while the records of the range are being counted. */
    locationCount: Int?,
    photoCount: Int?,
    onStartDateChange: (String) -> Unit,
    onEndDateChange: (String) -> Unit,
    onDismiss: () -> Unit,
    onExport: () -> Unit,
) {
    var editing by remember { mutableStateOf<String?>(null) }
    val invalid = startDate > endDate
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { DialogTitle(tr("JSONをエクスポート")) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                DateField(tr("開始日"), startDate) { editing = "start" }
                DateField(tr("終了日"), endDate) { editing = "end" }
                Text(
                    if (invalid) tr("終了日は開始日以降にしてください") else if (locationCount == null || photoCount == null) tr("件数を確認しています…") else tr("位置 {0}件 · 写真と動画 {1}件", locationCount, photoCount),
                    style = MaterialTheme.typography.bodySmall,
                    color = if (invalid) AppColors.danger else AppColors.inkSecondary,
                    modifier = Modifier.padding(top = 4.dp, start = 4.dp).semantics { liveRegion = LiveRegionMode.Polite },
                )
            }
        },
        confirmButton = { TextButton(onClick = onExport, enabled = !invalid) { Text(tr("書き出す")) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text(tr("キャンセル")) } },
    )
    editing?.let { field ->
        RemoDatePickerDialog(if (field == "start") startDate else endDate, onDismiss = { editing = null }) {
            if (field == "start") onStartDateChange(it) else onEndDateChange(it)
            editing = null
        }
    }
}

@Composable
private fun DateField(label: String, value: String, onClick: () -> Unit) {
    Row(
        Modifier.fillMaxWidth().clip(MaterialTheme.shapes.medium).background(AppColors.surfaceMuted).clickable(onClickLabel = tr("{0}を変更", label), role = Role.Button, onClick = onClick).padding(horizontal = 16.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f)) {
            Text(label, style = MaterialTheme.typography.labelMedium, color = AppColors.inkSecondary)
            Text(formatDate(value), style = MaterialTheme.typography.bodyLarge, color = AppColors.ink)
        }
        Icon(Icons.Outlined.CalendarMonth, null, tint = AppColors.inkSecondary, modifier = Modifier.size(20.dp))
    }
}
