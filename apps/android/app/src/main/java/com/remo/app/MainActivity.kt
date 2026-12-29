package com.remo.app

import android.Manifest
import android.annotation.SuppressLint
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.database.sqlite.SQLiteException
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.KeyEvent
import android.view.KeyboardShortcutGroup
import android.view.Menu
import android.provider.MediaStore
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.LocalActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.produceState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material3.BottomSheetScaffold
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Snackbar
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.rememberBottomSheetScaffoldState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.health.connect.client.HealthConnectClient
import androidx.health.connect.client.PermissionController
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import com.google.android.gms.maps.CameraUpdateFactory
import com.google.android.gms.maps.GoogleMap
import com.google.android.gms.maps.model.LatLng
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.TimeZone

class MainActivity : ComponentActivity() {
    /** Set while the home screen is in front; false when the shortcut has nothing to do there. */
    internal var onShortcut: ((Shortcut) -> Boolean)? = null

    // Ahead of the views: Compose would take Ctrl+arrow as a focus move. Dialogs
    // and sheets are windows of their own, so shortcuts do not reach behind them.
    // Lint takes the override of a public Activity method for a call into androidx.core.
    @SuppressLint("RestrictedApi")
    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        // Compose spends Escape on moving focus out of a group, so it would not reach back.
        if (event.keyCode == KeyEvent.KEYCODE_ESCAPE && onBackPressedDispatcher.hasEnabledCallbacks()) {
            if (event.action == KeyEvent.ACTION_UP && !event.isCanceled) onBackPressedDispatcher.onBackPressed()
            return true
        }
        if (event.action == KeyEvent.ACTION_DOWN) {
            val shortcut = shortcutFor(event.keyCode, event.isCtrlPressed, event.isAltPressed, event.isShiftPressed, event.isMetaPressed)
            if (shortcut != null && onShortcut?.invoke(shortcut) == true) return true
        }
        return super.dispatchKeyEvent(event)
    }

    override fun onProvideKeyboardShortcuts(data: MutableList<KeyboardShortcutGroup>, menu: Menu?, deviceId: Int) {
        super.onProvideKeyboardShortcuts(data, menu, deviceId)
        data.add(keyboardShortcutGroup())
    }

    override fun attachBaseContext(newBase: Context) {
        Preferences.start(newBase)
        super.attachBaseContext(newBase)
        applyOverrideConfiguration(Preferences.configuration())
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        val transparent = android.graphics.Color.TRANSPARENT
        // Bar icons follow the chosen theme, like the rest of the app.
        enableEdgeToEdge(
            statusBarStyle = SystemBarStyle.auto(transparent, transparent),
            navigationBarStyle = SystemBarStyle.auto(transparent, transparent),
        )
        super.onCreate(savedInstanceState)
        val drawnTheme = Preferences.theme
        val drawnLanguage = Preferences.language
        setContent {
            // The map styles and the date picker read them from the resources.
            LaunchedEffect(Preferences.theme, Preferences.language) {
                if (Preferences.theme != drawnTheme || Preferences.language != drawnLanguage) recreate()
            }
            RemoTheme { RemoRoot() }
        }
    }
}

@Composable
private fun RemoRoot(viewModel: AuthViewModel = viewModel()) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    var showAuth by rememberSaveable { mutableStateOf(false) }
    LaunchedEffect(state.signedIn) {
        if (state.signedIn) showAuth = false
    }
    // The address and the settings can change on another device or in a mail.
    LifecycleResumeEffect(Unit) {
        viewModel.refreshAccount()
        onPauseOrDispose { }
    }
    Surface(Modifier.fillMaxSize(), color = AppColors.background) {
        if (!state.initialized) {
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                CircularProgressIndicator(Modifier.size(32.dp), color = AppColors.green, strokeWidth = 3.dp)
            }
            return@Surface
        }
        // Auth sits on top so closing it returns to the same screen and day.
        TrackerHome(
            state.user, viewModel::signOut, viewModel::deleteAccount, viewModel::sessionExpired,
            onChangeEmail = viewModel::changeEmail,
            onChangePassword = viewModel::changePassword,
            onDisplaySettings = viewModel::chooseDisplaySettings,
        ) { showAuth = true }
        // A window of its own: the screen behind is out of reach for TalkBack and
        // Tab, and keyboard focus returns to what opened it.
        if (showAuth && !state.signedIn) {
            Dialog(onDismissRequest = { showAuth = false }, properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
                AuthScreen(state, viewModel) { showAuth = false }
            }
        }
    }
}

@Composable
internal fun TrackerHome(
    user: RemoUser?,
    onSignOut: () -> Unit,
    onDeleteAccount: suspend (String) -> String?,
    onSessionExpired: () -> Unit = {},
    onChangeEmail: suspend (String, String) -> String? = { _, _ -> null },
    onChangePassword: suspend (String, String) -> String? = { _, _ -> null },
    onDisplaySettings: (DisplaySettings) -> Unit = {},
    tasks: TimelineTasks = viewModel(),
    onOpenAuth: () -> Unit,
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val scope = rememberCoroutineScope()
    val store = remember { LogStore.get(context) }
    val snackbar = remember { SnackbarHostState() }
    // These survive a rotation or size change with the rest of the screen.
    var showSettings by rememberSaveable { mutableStateOf(false) }
    // Keyboard focus goes back to the button that opened the settings.
    var returningFromSettings by remember { mutableStateOf(false) }
    var selectedDate by rememberSaveable { mutableStateOf(dayKey(System.currentTimeMillis())) }
    var selectedLog by remember { mutableStateOf<LogEntry?>(null) }
    var selectedPhotos by remember { mutableStateOf<List<LogEntry>?>(null) }
    var mapFocusTarget by remember { mutableStateOf<TimelineMapFocus?>(null) }
    var historyTarget by remember { mutableStateOf<PlaceHistoryTarget?>(null) }
    /** The unnamed stay being named from its row. */
    var namingTarget by remember { mutableStateOf<PlaceHistoryTarget?>(null) }
    var homeMode by rememberSaveable { mutableStateOf(HomeMode.DAY) }
    var placePeriod by rememberSaveable { mutableStateOf(PlacePeriod.ALL) }
    var selectedPlaceId by remember { mutableStateOf<String?>(null) }
    val savedAllPlacesCamera = remember { SavedCamera() }
    var autoCapture by tasks::autoCapture
    val online = rememberOnlineState()
    var lastOnline by remember { mutableStateOf(online) }
    LaunchedEffect(online) {
        // Place names need the network; retry the ones that failed offline as
        // soon as it is back so the visible timeline fills in. The initial
        // composition is not a transition.
        if (online && !lastOnline) invalidatePlaceLabelFailures()
        lastOnline = online
    }
    var locationAccess by remember { mutableStateOf(currentLocationAccess(context)) }
    var locationAccessRequestedAt by remember { mutableLongStateOf(0L) }
    var photoAccess by remember { mutableStateOf(PhotoLibrary.hasAnyAccess(context)) }
    var photoLocationAccess by remember { mutableStateOf(PhotoLibrary.hasMediaLocationAccess(context)) }
    var libraryPhotos by remember { mutableStateOf<List<LibraryPhoto>>(emptyList()) }
    // The library [libraryPhotos] was read from; null until the first read.
    var shownLibrary by remember { mutableStateOf<String?>(null) }
    val sleepAvailable = remember { SleepData.isAvailable(context) }
    var sleepAccess by remember { mutableStateOf(false) }
    var sleepRevision by remember { mutableIntStateOf(0) }
    // The Japanese text, translated where the settings show it.
    var syncStatus by remember { mutableStateOf(if (user == null) BackupCoordinator.STATUS_LOCAL else BackupCoordinator.STATUS_WAITING) }
    var lastBackupAt by remember { mutableStateOf<Long?>(null) }
    // Read again after a sync, which is when the server can refuse a record.
    val rejectedCount by produceState(0, store.revision, syncStatus) { value = ignoringDatabaseError(value) { store.rejectedCount() } }
    // The database could not be opened: nothing is stored, and the screen says so once.
    var showingStorageError by remember { mutableStateOf(false) }
    // Changes when the system time zone moves, so the selected day's boundaries are read again.
    var timeZoneRevision by remember { mutableIntStateOf(0) }
    var status by tasks::status
    var confirmDelete by remember { mutableStateOf(false) }
    var showAccountDeletion by remember { mutableStateOf(false) }
    var showApiTokens by remember { mutableStateOf(false) }
    var showEmailChange by remember { mutableStateOf(false) }
    var showPasswordChange by remember { mutableStateOf(false) }
    var showExportDialog by remember { mutableStateOf(false) }
    var exportStartDate by remember { mutableStateOf(selectedDate) }
    var exportEndDate by remember { mutableStateOf(selectedDate) }
    // Kept while the system's file picker is open, when this process can be ended.
    var pendingExport by rememberSaveable { mutableStateOf<Pair<String, String>?>(null) }
    // The records on this device are backed up to another account than the one signed in.
    var ownershipConflict by remember { mutableStateOf(false) }
    val introPreferences = remember { context.getSharedPreferences("rem_intro", Context.MODE_PRIVATE) }
    var showLocationIntro by remember { mutableStateOf(false) }
    var syncInFlight by remember { mutableStateOf(false) }
    var syncQueued by remember { mutableStateOf(false) }
    // A forced request made while a sync runs must stay forced when it is rerun.
    var syncQueuedForce by remember { mutableStateOf(false) }
    var photoRevision by remember { mutableIntStateOf(0) }
    var photoIndexing by remember { mutableStateOf(false) }
    // A library change during a scan requests one more scan after it finishes.
    var photoIndexQueued by remember { mutableStateOf(false) }
    var photoRefreshJob by remember { mutableStateOf<Job?>(null) }

    val exportLauncher = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/json")) { uri ->
        val range = pendingExport
        pendingExport = null
        if (uri != null && range != null) tasks.export(uri, range.first, range.second)
    }

    val locationPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        locationAccess = currentLocationAccess(context)
        if (hasLocationPermission(context)) {
            AutomaticCaptureService.setEnabled(context, true)
            autoCapture = true
            status = tr("位置情報の記録を開始しました")
        } else {
            // Persist the "off" state: otherwise the switch reads 記録中 after
            // the next resume while nothing is recording, and the first tap
            // would stop capture instead of starting it.
            AutomaticCaptureService.setEnabled(context, false)
            autoCapture = false
            status = tr("位置情報の記録には許可が必要です")
        }
    }
    // Asked from the settings row, which widens what was granted before.
    val locationAccessPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        val before = locationAccess
        locationAccess = currentLocationAccess(context)
        if (locationAccess == before) {
            // The system stops showing a request that was declined before and answers at once; its settings are then the only way.
            if (SystemClock.elapsedRealtime() - locationAccessRequestedAt < 500L) openAppSettings(context)
        } else if (before == LocationAccess.NONE) {
            AutomaticCaptureService.setEnabled(context, true)
            autoCapture = true
            status = tr("位置情報の記録を開始しました")
        }
    }
    val sleepPermission = rememberLauncherForActivityResult(PermissionController.createRequestPermissionResultContract()) { granted ->
        sleepAccess = SleepData.permission in granted
        if (!sleepAccess) status = tr("睡眠の表示にはヘルスコネクトでの許可が必要です")
    }

    fun requestLocation() {
        val permissions = requiredLocationPermissions(context)
        if (autoCapture && hasLocationPermission(context)) {
            AutomaticCaptureService.setEnabled(context, false)
            autoCapture = false
            status = tr("位置情報の記録を停止しました")
        } else if (permissions.isEmpty()) {
            AutomaticCaptureService.setEnabled(context, true)
            autoCapture = true
            status = tr("位置情報の記録を開始しました")
        } else {
            locationPermission.launch(permissions)
        }
    }

    fun requestLocationAccess() {
        val permissions = when (locationAccess) {
            LocationAccess.ALWAYS -> return openAppSettings(context)
            // Only Android 10 and later tell the background apart.
            LocationAccess.WHILE_IN_USE -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) arrayOf(Manifest.permission.ACCESS_BACKGROUND_LOCATION) else return
            LocationAccess.APPROXIMATE -> arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)
            LocationAccess.NONE -> requiredLocationPermissions(context)
        }
        locationAccessRequestedAt = SystemClock.elapsedRealtime()
        locationAccessPermission.launch(permissions)
    }

    fun refreshPhotos() {
        photoAccess = PhotoLibrary.hasAnyAccess(context)
        photoLocationAccess = PhotoLibrary.hasMediaLocationAccess(context)
        scope.launch {
            // Re-reading and re-scanning the whole library on every foreground
            // is wasted work when nothing changed.
            val library = PhotoLibrary.librarySignature(context)
            if (library == shownLibrary && !PhotoLibrary.needsScan(context)) return@launch
            refreshPhotoState(context, scope) { access, locationAccess, photos ->
                photoAccess = access
                photoLocationAccess = locationAccess
                libraryPhotos = photos
                shownLibrary = library
                photoRevision += 1
            }
        }
    }

    val photoPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        refreshPhotos()
    }

    fun requestPhotos() {
        val missing = PhotoLibrary.missingPermissions(context)
        if (missing.isNotEmpty()) {
            photoPermission.launch(missing)
        } else {
            openAppSettings(context)
        }
    }

    suspend fun sync(force: Boolean = false) {
        if (syncInFlight) {
            syncQueued = true
            syncQueuedForce = syncQueuedForce || force
            return
        }
        syncInFlight = true
        syncStatus = "バックアップ中…"
        try {
            syncStatus = BackupCoordinator.synchronize(context, force)
            ownershipConflict = syncStatus == BackupCoordinator.STATUS_OTHER_ACCOUNT
            lastBackupAt = BackupCoordinator.lastSuccessAt(context)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: SessionExpiredException) {
            // The session ended (expired, or signed out everywhere): say so
            // instead of looking offline, and offer to sign in again.
            syncStatus = "再ログインが必要です"
            status = tr("ログインの有効期限が切れました。設定からもう一度ログインしてください")
            onSessionExpired()
        } catch (_: Exception) {
            syncStatus = "オフライン · 端末に保存済み"
        } finally {
            syncInFlight = false
            if (syncQueued) {
                syncQueued = false
                val queuedForce = syncQueuedForce
                syncQueuedForce = false
                scope.launch { sync(queuedForce) }
            }
        }
    }

    val importLauncher = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) tasks.import(uri)
    }

    suspend fun indexPhotos(syncAfter: Boolean = true) {
        if (!photoAccess) return
        // The scan only reruns when the library changed (or was never scanned).
        if (!PhotoLibrary.needsScan(context)) return
        // A scan started from the composition scope must not be cancelled by a
        // key change (that loses the newest change); queue one more instead.
        if (photoIndexing) {
            photoIndexQueued = true
            return
        }
        photoIndexing = true
        val generation = store.generation
        try {
            val photoRecords = store.photoEntries()
            val result = PhotoLibrary.indexAll(context, photoRecords.mapTo(HashSet()) { it.id })
            store.upsertAll(inheritPhotoCorrections(result.entries, result.inheritedCorrections, photoRecords), generation)
            val present = store.photoEntries().mapTo(HashSet()) { it.id }
            store.deleteAll(result.staleEventIds.filter { it in present }, generation)
            if (store.generation != generation) {
                // The records were deleted while scanning, so nothing was written.
                photoIndexQueued = true
            } else {
                PhotoLibrary.markScanned(result)
                if (syncAfter && result.entries.isNotEmpty()) sync()
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            status = tr("写真を読み込めませんでした。次に開いたときに再試行します")
        } finally {
            photoIndexing = false
        }
        if (photoIndexQueued) {
            photoIndexQueued = false
            indexPhotos(syncAfter)
        }
    }

    DisposableEffect(context, lifecycleOwner) {
        val lifecycleObserver = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                refreshPhotos()
                scope.launch { store.reload(); sync() }
            }
        }
        lifecycleOwner.lifecycle.addObserver(lifecycleObserver)
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(lifecycleObserver)
        }
    }

    DisposableEffect(context) {
        val observer = object : ContentObserver(Handler(Looper.getMainLooper())) {
            override fun onChange(selfChange: Boolean) {
                photoRefreshJob?.cancel()
                photoRefreshJob = scope.launch { delay(750); refreshPhotos() }
            }
        }
        context.contentResolver.registerContentObserver(MediaStore.Files.getContentUri("external"), true, observer)
        onDispose { photoRefreshJob?.cancel(); context.contentResolver.unregisterContentObserver(observer) }
    }

    DisposableEffect(context) {
        // A moved time zone changes every local day boundary; the selected day
        // is read again under the new zone.
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) { timeZoneRevision++ }
        }
        ContextCompat.registerReceiver(context, receiver, IntentFilter(Intent.ACTION_TIMEZONE_CHANGED), ContextCompat.RECEIVER_NOT_EXPORTED)
        onDispose { context.unregisterReceiver(receiver) }
    }

    LaunchedEffect(user?.id) {
        syncStatus = if (user == null) BackupCoordinator.STATUS_LOCAL else BackupCoordinator.STATUS_WAITING
        lastBackupAt = BackupCoordinator.lastSuccessAt(context)
        store.reload()
        // The periodic backup only has work while signed in.
        if (user != null) BackupWorker.schedule(context) else BackupWorker.cancel(context)
        if (autoCapture && !hasLocationPermission(context)) {
            // Explain what is recorded before the system asks; the prompt alone has no context.
            if (introPreferences.getBoolean("location_intro_shown", false)) locationPermission.launch(requiredLocationPermissions(context))
            else showLocationIntro = true
        } else if (autoCapture) {
            AutomaticCaptureService.setEnabled(context, true)
        }
        refreshPhotos()
        sync()
    }
    // Run the scan outside this effect's scope: a key change (a new library
    // revision) then requests another scan instead of cancelling the running one.
    LaunchedEffect(photoRevision, photoAccess) {
        if (photoIndexing) photoIndexQueued = true else scope.launch { indexPhotos() }
    }
    LaunchedEffect(Unit) {
        lifecycleOwner.lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            while (isActive) {
                // Uploads from the foreground are batched: the records are the
                // source of truth, so a few minutes is enough unless the user acts.
                delay(5 * 60_000)
                sync()
            }
        }
    }
    LaunchedEffect(tasks.importedDay) {
        tasks.importedDay?.let { selectedDate = it }
        tasks.importedDay = null
    }
    LaunchedEffect(tasks.recordsReplaced) {
        if (!tasks.recordsReplaced) return@LaunchedEffect
        tasks.recordsReplaced = false
        refreshPhotos()
        scope.launch { sync(force = true) }
    }
    LaunchedEffect(status) {
        val message = status ?: return@LaunchedEffect
        snackbar.showSnackbar(message)
        status = null
    }
    // Declared before the content's own handlers, which therefore come first.
    BackHandler(enabled = showSettings) { returningFromSettings = true; showSettings = false }

    // Keep derived lists stable across unrelated sheet/dialog recompositions.
    // This prevents the embedded map from treating every recomposition as a
    // new data set and rebuilding all of its overlays.
    val dayRange = remember(selectedDate, timeZoneRevision) {
        val start = parseDate(selectedDate)
        val end = (start.clone() as Calendar).apply { add(Calendar.DAY_OF_MONTH, 1) }
        start.timeInMillis until end.timeInMillis
    }
    // null while the selected day is still being prepared.
    var corrections by remember { mutableStateOf<List<TimelineCorrection>>(emptyList()) }
    var timeline by remember(selectedDate) { mutableStateOf<TimelineRenderSnapshot?>(null) }
    var readFailed by remember { mutableStateOf(false) }
    LaunchedEffect(dayRange, lifecycleOwner, showSettings) {
        if (showSettings) return@LaunchedEffect
        lifecycleOwner.lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            // Only the selected day is read into memory; it is read again whenever the stored records change.
            snapshotFlow { store.revision }.collectLatest {
                try {
                    val visible = store.entriesBetween(dayRange.first, dayRange.last + 1)
                    // Corrections and places change the timeline, so they are read
                    // with the records instead of from a state that may lag behind.
                    val dayCorrections = store.corrections()
                    val namedPlaces = store.places()
                    corrections = dayCorrections
                    NamedPlaces.places = namedPlaces
                    timeline = withContext(Dispatchers.Default) {
                        prepareTimeline(visible, TimelineAdjustments(dayCorrections, namedPlaces))
                    }
                    readFailed = false
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    // A database that cannot be read must not take the app down;
                    // say so once and keep the screen it had.
                    if (!readFailed) {
                        readFailed = true
                        status = tr("記録を読み込めませんでした。端末の空き容量を確認してください")
                    }
                }
            }
        }
    }
    // While the app is in the background the permissions can change in the system settings and last night's sleep can arrive.
    LaunchedEffect(lifecycleOwner) {
        lifecycleOwner.lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            locationAccess = currentLocationAccess(context)
            // The service turns itself off when permission is revoked or the
            // system refuses a foreground start; reflect that instead of
            // keeping the stale "記録中" state from the first composition.
            autoCapture = AutomaticCaptureService.isEnabled(context)
            // Permission granted in the system settings, or a service the
            // system stopped, resumes when the app comes back to the front.
            if (autoCapture && hasLocationPermission(context)) AutomaticCaptureService.setEnabled(context, true)
            sleepAccess = SleepData.hasAccess(context)
            sleepRevision++
        }
    }
    // Also the night that ends the next day: its bedtime belongs to the selected day's replay.
    val sleepByDay by produceState<Pair<LongRange, List<SleepSession>>?>(null, dayRange, sleepAccess, sleepRevision) {
        value = if (sleepAccess) dayRange to SleepData.sessionsEndingIn(context, dayRange.first..dayRange.last + SLEEP_LOOKAHEAD_MS) else null
    }
    // Another day's sleep is not shown while the selected day is being read.
    val sleepAround = remember(sleepByDay, dayRange) { sleepByDay?.takeIf { it.first == dayRange }?.second.orEmpty() }
    val sleep = remember(sleepAround, dayRange) { sleepAround.filter { it.endedAt in dayRange } }
    val sleepMoments = remember(sleepAround, dayRange) { sleepMoments(sleepAround, dayRange) }
    val stayIndex = rememberStayIndex(context, store)
    // Location samples around the photo being corrected: the suggestion reads the track near it.
    val nearbyLogs by produceState(emptyList<LogEntry>(), selectedLog?.id, selectedLog?.startedAt, store.revision) {
        val entry = selectedLog
        value = if (entry == null) emptyList() else ignoringDatabaseError(emptyList()) { store.entriesBetween(entry.startedAt - NEARBY_WINDOW_MS, entry.startedAt + NEARBY_WINDOW_MS) }
    }
    val persistenceFailed = RemoApplication.persistenceFailed
    LaunchedEffect(persistenceFailed) {
        if (persistenceFailed) {
            status = SAVE_FAILED_MESSAGE
            RemoApplication.persistenceFailed = false
        }
    }
    LaunchedEffect(store.storageAvailable) {
        if (!store.storageAvailable) showingStorageError = true
    }
    val periodStays = remember(stayIndex.stays, placePeriod) { stayIndex.stays?.let { staysInPeriod(it, placePeriod) } }
    val allPlaces by produceState<List<AllTimeStayPlace>?>(null, periodStays, NamedPlaces.places) {
        value = periodStays?.let { stays -> withContext(Dispatchers.Default) { buildAllTimeStayPlaces(stays, NamedPlaces.places) } }
    }
    /** A change the user made. When it cannot be stored the screen says so, as on iOS. */
    fun launchStoreWrite(block: suspend () -> Unit) = scope.launch {
        try {
            block()
        } catch (error: SQLiteException) {
            android.util.Log.e("RemoLogStore", "could not save timeline changes", error)
            status = SAVE_FAILED_MESSAGE
        }
    }
    fun addCorrection(kind: TimelineCorrectionKind, startedAt: Long, endedAt: Long) {
        val start = minOf(startedAt, endedAt)
        val end = maxOf(startedAt, endedAt).coerceAtMost(start + MAX_CORRECTION_SPAN_MS)
        launchStoreWrite {
            store.putCorrection(TimelineCorrection(
                id = java.util.UUID.randomUUID().toString(),
                kind = kind,
                startedAt = start,
                endedAt = end,
                createdAt = System.currentTimeMillis(),
                source = CorrectionSource.APP,
            ))
            sync()
        }
    }
    fun excludeOutliers(candidates: List<OutlierCandidate>) {
        if (candidates.isEmpty()) return
        launchStoreWrite {
            val createdAt = System.currentTimeMillis()
            candidates.forEachIndexed { index, candidate ->
                store.putCorrection(TimelineCorrection(
                    id = java.util.UUID.randomUUID().toString(),
                    kind = TimelineCorrectionKind.EXCLUDE,
                    startedAt = candidate.startedAt,
                    endedAt = candidate.endedAt,
                    createdAt = createdAt + index,
                    source = CorrectionSource.APP,
                ))
            }
            sync()
        }
    }
    fun undoCorrection(correction: TimelineCorrection) {
        if (correction.deleted) return
        launchStoreWrite {
            store.putCorrection(correction.copy(deleted = true))
            sync()
        }
    }
    fun savePlace(place: NamedPlace) {
        launchStoreWrite {
            store.putPlace(place.copy(updatedAt = System.currentTimeMillis()))
            sync(force = true)
        }
    }
    fun mergePlace(target: NamedPlace, other: NamedPlace) {
        if (target.id == other.id) return
        launchStoreWrite {
            val now = System.currentTimeMillis()
            store.putPlace(target.copy(anchors = mergedAnchors(target, placeAnchors(other)).anchors, updatedAt = now))
            store.putPlace(other.copy(deleted = true, mergedInto = target.id, updatedAt = now))
            sync(force = true)
        }
    }
    fun updateLog(updated: LogEntry) {
        selectedLog = updated
        launchStoreWrite { store.upsert(updated); sync() }
    }
    /** Names the place at [coordinate], renames [current], or removes its name (an empty name). */
    fun renamePlace(coordinate: LatLng, current: NamedPlace?, name: String) {
        launchStoreWrite {
            store.putPlace(NamedPlace(
                id = current?.id ?: java.util.UUID.randomUUID().toString(),
                name = name,
                latitude = current?.latitude ?: coordinate.latitude,
                longitude = current?.longitude ?: coordinate.longitude,
                deleted = name.isEmpty(),
                radiusMeters = current?.radiusMeters,
                anchors = current?.anchors.orEmpty(),
                mergedInto = current?.mergedInto,
            ))
            sync(force = true)
        }
    }
    fun openExportDialog() {
        exportStartDate = selectedDate
        exportEndDate = selectedDate
        showExportDialog = true
    }
    fun exportSelectedRange() {
        val from = minOf(exportStartDate, exportEndDate)
        val to = maxOf(exportStartDate, exportEndDate)
        pendingExport = from to to
        showExportDialog = false
        exportLauncher.launch("remo-timeline-$from-$to.json")
    }

    var videoClips by remember(user?.id) { mutableStateOf(VideoClipSetting.isEnabled(context, user?.id)) }
    val mapHandle = remember { arrayOfNulls<GoogleMap>(1) }
    val activity = LocalActivity.current as? MainActivity
    DisposableEffect(activity, showSettings) {
        if (!showSettings) activity?.onShortcut = onShortcut@{ shortcut ->
            when (shortcut) {
                Shortcut.DAY_MODE -> homeMode = HomeMode.DAY
                Shortcut.ALL_MODE -> homeMode = HomeMode.ALL
                Shortcut.SETTINGS -> showSettings = true
                Shortcut.ZOOM_IN -> mapHandle[0]?.show(context, CameraUpdateFactory.zoomIn()) ?: return@onShortcut false
                Shortcut.ZOOM_OUT -> mapHandle[0]?.show(context, CameraUpdateFactory.zoomOut()) ?: return@onShortcut false
                else -> {
                    // The all-places map has no day to move.
                    if (homeMode != HomeMode.DAY) return@onShortcut false
                    selectedDate = shortcutDay(shortcut, selectedDate, dayKey(System.currentTimeMillis())) ?: return@onShortcut false
                    mapFocusTarget = null
                }
            }
            true
        }
        onDispose { activity?.onShortcut = null }
    }
    Box(Modifier.fillMaxSize()) {
        if (showSettings) {
            SettingsScreen(
                SettingsState(
                    autoCapture = autoCapture,
                    online = online,
                    locationAccess = locationAccess,
                    photoAccess = photoAccess,
                    photoLocationAccess = photoLocationAccess,
                    sleepAccess = sleepAccess.takeIf { sleepAvailable },
                    syncStatus = syncStatus,
                    lastBackupAt = lastBackupAt,
                    rejectedCount = rejectedCount,
                    user = user,
                    videoClips = videoClips,
                ),
                SettingsActions(
                    onBack = { returningFromSettings = true; showSettings = false },
                    onCapture = ::requestLocation,
                    onLocationAccess = ::requestLocationAccess,
                    onPhotos = ::requestPhotos,
                    onSleep = { if (sleepAccess) openHealthConnect(context) else sleepPermission.launch(setOf(SleepData.permission)) },
                    onExport = ::openExportDialog,
                    onImport = { importLauncher.launch(arrayOf("application/json", "text/plain")) },
                    onDeleteAll = { confirmDelete = true },
                    onBackup = { scope.launch { sync(force = true) } },
                    onOpenAuth = onOpenAuth,
                    onSignOut = onSignOut,
                    onDeleteAccount = { showAccountDeletion = true },
                    onChangeEmail = { showEmailChange = true },
                    onChangePassword = { showPasswordChange = true },
                    onDisplaySettings = onDisplaySettings,
                    onApiTokens = { showApiTokens = true },
                    onVideoClips = { videoClips = it; VideoClipSetting.setEnabled(context, it) },
                ),
            )
        } else {
            TimelineHome(
                mode = homeMode,
                allPlaces = allPlaces,
                periodStays = periodStays,
                stayIndexProgress = stayIndex.progress,
                stayIndexFailed = stayIndex.error,
                placePeriod = placePeriod,
                selectedPlaceId = selectedPlaceId,
                savedAllPlacesCamera = savedAllPlacesCamera,
                onModeChange = { homeMode = it },
                onPlacePeriodChange = { placePeriod = it },
                onSelectPlace = { place, label ->
                    selectedPlaceId = place.id
                    historyTarget = PlaceHistoryTarget(place.coordinate, label, place.visits)
                },
                selectedDate = selectedDate,
                timeline = timeline,
                libraryPhotos = libraryPhotos,
                sleep = sleep,
                sleepMoments = sleepMoments,
                autoCapture = autoCapture,
                online = online,
                focus = mapFocusTarget,
                corrections = corrections,
                onDateChange = { selectedDate = it; mapFocusTarget = null },
                onFocus = { activity -> mapFocusTarget = if (mapFocusTarget?.activityId == activity.id) null else timelineMapFocus(activity) },
                onSelectPhotos = { selectedPhotos = it },
                recordsRevision = store.revision,
                recordedDays = { from, to -> ignoringDatabaseError(emptyList()) { store.recordedDays(from, to) } },
                onNamePlace = { namingTarget = it },
                onOpenHistory = { historyTarget = it },
                onJoinStay = { startedAt, endedAt -> addCorrection(TimelineCorrectionKind.JOIN_STAY, startedAt, endedAt) },
                onNotStay = { startedAt, endedAt -> addCorrection(TimelineCorrectionKind.NOT_STAY, startedAt, endedAt) },
                onExcludeOutliers = ::excludeOutliers,
                onUndoCorrection = ::undoCorrection,
                onOpenSettings = { showSettings = true },
                focusSettings = returningFromSettings,
                onSettingsFocused = { returningFromSettings = false },
                onMapReady = { mapHandle[0] = it },
            )
        }
        SnackbarHost(snackbar, Modifier.align(Alignment.BottomCenter).navigationBarsPadding().padding(16.dp)) { data ->
            Snackbar(data, shape = MaterialTheme.shapes.medium, containerColor = AppColors.ink, contentColor = MaterialTheme.colorScheme.inverseOnSurface)
        }
    }

    namingTarget?.let { target ->
        PlaceNameDialog(current = null, suggestion = target.label?.suggestedName, onDismiss = { namingTarget = null }) { name ->
            namingTarget = null
            renamePlace(target.coordinate, null, name)
        }
    }
    historyTarget?.let { target ->
        // Read from the stay index once it is ready, so the history matches the all-places map.
        // A place opened from that map shows the visits of the period chosen there.
        val stays = if (target.visits != null) periodStays else stayIndex.stays
        val history by produceState<StayVisitHistory?>(null, target, stays, NamedPlaces.places) {
            // Until the index is ready the sheet shows that it is being prepared.
            value = stays?.let { stayVisitHistoryFromStays(it, target.coordinate, NamedPlaces.places) }
                ?: target.visits?.let(::historyOf)
        }
        PlaceHistorySheet(
            history, target,
            allPlaces = allPlaces,
            onDismiss = { historyTarget = null },
            onRename = { current, name -> renamePlace(target.coordinate, current, name) },
            onUpdatePlace = ::savePlace,
            onMergePlaces = ::mergePlace,
        ) { day ->
            historyTarget = null
            selectedDate = day
            homeMode = HomeMode.DAY
            mapFocusTarget = null
        }
    }
    selectedPhotos?.let { photos ->
        PhotoListSheet(photos, libraryPhotos, timeline?.estimatedPhotoIds.orEmpty(), { selectedPhotos = null }) { photo ->
            selectedPhotos = null
            // The timeline shows photos with an estimated position filled in;
            // editing uses the stored record, so an estimate is never taken for
            // the position the photo was taken at.
            scope.launch { selectedLog = ignoringDatabaseError(photo) { store.entry(photo.id) ?: photo } }
        }
    }
    selectedLog?.let { entry ->
        DetailDialog(entry, nearbyLogs, { selectedLog = null }, ::updateLog) {
            selectedLog = null
            launchStoreWrite {
                store.delete(entry)
                status = tr("記録を削除しました")
                // The tombstone stops this scan from recreating the record;
                // forgetting the archive stops a later scan from resurrecting it.
                if (entry.source == EventSource.PHOTO) withContext(Dispatchers.IO) { PhotoIndexStore.get(context).deleteArchived(entry.id) }
                sync()
            }
        }
    }
    if (showApiTokens && user != null) {
        ApiTokenDialog(
            onDismiss = { showApiTokens = false },
            onSessionExpired = {
                showApiTokens = false
                syncStatus = "再ログインが必要です"
                status = tr("ログインの有効期限が切れました。設定からもう一度ログインしてください")
                onSessionExpired()
            },
        )
    }
    if (showEmailChange && user != null) EmailChangeDialog(user.email, { showEmailChange = false }, onChangeEmail)
    if (showPasswordChange && user != null) PasswordChangeDialog({ showPasswordChange = false }, onChangePassword)
    if (showAccountDeletion) {
        AccountDeletionDialog(
            onDismiss = { showAccountDeletion = false },
            onDelete = { password ->
                onDeleteAccount(password).also { error ->
                    if (error == null) {
                        showAccountDeletion = false
                        lastBackupAt = null
                        syncStatus = "端末に保存済み"
                        status = tr("アカウントとクラウドのバックアップを削除しました")
                    }
                }
            },
        )
    }
    if (showingStorageError) {
        androidx.compose.material3.AlertDialog(
            onDismissRequest = { showingStorageError = false },
            title = { DialogTitle(tr("記録を保存できません")) },
            text = {
                Text(
                    tr("端末の記録用データベースを開けませんでした。空き容量を確認してから、Remoを開き直してください。記録は保存されません。"),
                    style = MaterialTheme.typography.bodyMedium,
                    color = AppColors.inkSecondary,
                    modifier = Modifier.verticalScroll(rememberScrollState()),
                )
            },
            confirmButton = { androidx.compose.material3.TextButton(onClick = { showingStorageError = false }) { Text("OK") } },
        )
    }
    if (confirmDelete) {
        ConfirmDeleteDialog(
            title = tr("すべての記録を削除しますか？"),
            message = if (user != null && !ownershipConflict) tr("この端末とクラウドのバックアップから、位置と写真の記録をすべて削除し、位置情報の記録を停止します。他の端末に保存されている記録は、その端末に残ります。削除前に撮った写真は、再び取り込まれません。この操作は元に戻せません。")
                else tr("この端末から、位置と写真の記録をすべて削除し、位置情報の記録を停止します。削除前に撮った写真は、再び取り込まれません。この操作は元に戻せません。"),
            onDismiss = { confirmDelete = false },
            onConfirm = {
                tasks.deleteAll(onSessionExpired)
            },
            confirmLabel = tr("すべて削除"),
        )
    }
    if (ownershipConflict && user != null) {
        OwnershipDialog(
            email = user.email,
            onMerge = { ownershipConflict = false; launchStoreWrite { BackupCoordinator.adoptRecords(context); sync(force = true) } },
            onReplace = {
                ownershipConflict = false
                tasks.replaceRecords()
            },
            onSignOut = { ownershipConflict = false; onSignOut() },
        )
    }
    if (showLocationIntro) {
        LocationIntroDialog(
            onStart = {
                showLocationIntro = false
                introPreferences.edit().putBoolean("location_intro_shown", true).apply()
                locationPermission.launch(requiredLocationPermissions(context))
            },
            onLater = {
                showLocationIntro = false
                introPreferences.edit().putBoolean("location_intro_shown", true).apply()
                AutomaticCaptureService.setEnabled(context, false)
                autoCapture = false
            },
        )
    }
    if (showExportDialog) {
        val from = minOf(exportStartDate, exportEndDate)
        val to = maxOf(exportStartDate, exportEndDate)
        // Counted by the database; the records themselves are not loaded.
        val summary by produceState<RangeSummary?>(null, from, to, store.revision) {
            value = ignoringDatabaseError(null) { store.summarize(parseDate(from).timeInMillis, parseDate(to).apply { add(Calendar.DAY_OF_MONTH, 1) }.timeInMillis) }
        }
        ExportRangeDialog(
            startDate = exportStartDate,
            endDate = exportEndDate,
            locationCount = summary?.locationCount,
            photoCount = summary?.photoCount,
            onStartDateChange = { exportStartDate = it },
            onEndDateChange = { exportEndDate = it },
            onDismiss = { showExportDialog = false },
            onExport = ::exportSelectedRange,
        )
    }
}

private val SAVE_FAILED_MESSAGE: String get() = tr("記録を保存できませんでした。端末の空き容量を確認してください")

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun TimelineHome(
    mode: HomeMode,
    allPlaces: List<AllTimeStayPlace>?,
    periodStays: List<StaySummary>?,
    stayIndexProgress: StayIndexProgress?,
    stayIndexFailed: Boolean,
    placePeriod: PlacePeriod,
    selectedPlaceId: String?,
    savedAllPlacesCamera: SavedCamera,
    onModeChange: (HomeMode) -> Unit,
    onPlacePeriodChange: (PlacePeriod) -> Unit,
    onSelectPlace: (AllTimeStayPlace, StayPlaceLabel?) -> Unit,
    selectedDate: String,
    timeline: TimelineRenderSnapshot?,
    libraryPhotos: List<LibraryPhoto>,
    sleep: List<SleepSession>,
    sleepMoments: List<SleepMoment>,
    autoCapture: Boolean,
    online: Boolean,
    focus: TimelineMapFocus?,
    corrections: List<TimelineCorrection>,
    onDateChange: (String) -> Unit,
    onFocus: (TimelineActivity) -> Unit,
    onSelectPhotos: (List<LogEntry>) -> Unit,
    recordsRevision: Long,
    recordedDays: suspend (startInclusive: Long, endExclusive: Long) -> List<String>,
    onNamePlace: (PlaceHistoryTarget) -> Unit,
    onOpenHistory: (PlaceHistoryTarget) -> Unit,
    onJoinStay: (startedAt: Long, endedAt: Long) -> Unit,
    onNotStay: (startedAt: Long, endedAt: Long) -> Unit,
    onExcludeOutliers: (List<OutlierCandidate>) -> Unit,
    onUndoCorrection: (TimelineCorrection) -> Unit,
    onOpenSettings: () -> Unit,
    focusSettings: Boolean,
    onSettingsFocused: () -> Unit,
    onMapReady: (GoogleMap) -> Unit,
) {
    val density = LocalDensity.current
    val scaffoldState = rememberBottomSheetScaffoldState()
    val sheetState = scaffoldState.bottomSheetState
    val settingsButton = remember { FocusRequester() }
    val focusLater = rememberKeyboardFocus()
    LaunchedEffect(Unit) {
        if (focusSettings) {
            focusLater(settingsButton)
            onSettingsFocused()
        }
    }
    val listState = rememberLazyListState()
    val placesListState = rememberLazyListState()
    val sheetScope = rememberCoroutineScope()
    val navigationBottom = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
    val statusTop = WindowInsets.statusBars.asPaddingValues().calculateTopPadding()
    // At large font sizes the header and chips grow; the collapsed sheet grows with them.
    var peekRowsHeight by remember { mutableIntStateOf(0) }
    val peekHeight = maxOf(SheetPeekContentHeight, SheetHandleHeight + with(density) { peekRowsHeight.toDp() }) + navigationBottom
    var sheetContentHeight by remember { mutableStateOf(0.dp) }
    // A collapsed sheet should always show the day header, not a mid-list row.
    LaunchedEffect(sheetState.currentValue) {
        if (sheetState.currentValue == SheetValue.PartiallyExpanded) {
            listState.animateScrollToItem(0)
            placesListState.animateScrollToItem(0)
        }
    }
    LaunchedEffect(selectedDate) { listState.scrollToItem(0) }
    BoxWithConstraints(Modifier.fillMaxSize()) {
        // Cap the open sheet so the focused stay or route stays visible above it.
        val sheetMaxHeight = maxHeight * 0.62f
        val expanded = sheetState.targetValue == SheetValue.Expanded
        // Escape and back close the sheet first.
        BackHandler(enabled = expanded) { sheetScope.launch { sheetState.partialExpand() } }
        // Keyboard focus that moves below the fold opens the sheet, so it is never off screen.
        val revealFocus: () -> Unit = { if (sheetState.targetValue != SheetValue.Expanded) sheetScope.launch { sheetState.expand() } }
        BottomSheetScaffold(
            scaffoldState = scaffoldState,
            sheetPeekHeight = peekHeight,
            sheetShape = RoundedCornerShape(topStart = 28.dp, topEnd = 28.dp),
            sheetContainerColor = AppColors.surface,
            sheetShadowElevation = 8.dp,
            sheetDragHandle = { SheetHandle(if (expanded) tr("展開中") else tr("折りたたみ中")) },
            containerColor = AppColors.background,
            sheetContent = {
                val sheetModifier = Modifier.heightIn(max = sheetMaxHeight).onSizeChanged { sheetContentHeight = with(density) { it.height.toDp() } }
                if (mode == HomeMode.ALL) {
                    AllPlacesSheetContent(
                        places = allPlaces,
                        stays = periodStays,
                        progress = stayIndexProgress,
                        failed = stayIndexFailed,
                        period = placePeriod,
                        selectedPlaceId = selectedPlaceId,
                        listState = placesListState,
                        bottomPadding = navigationBottom + 24.dp,
                        modifier = sheetModifier,
                        onPeriodChange = onPlacePeriodChange,
                        onSelectPlace = { place, label ->
                            // Lower the sheet so the selected place is visible above it.
                            sheetScope.launch { sheetState.partialExpand() }
                            onSelectPlace(place, label)
                        },
                        onPeekRowsHeight = { peekRowsHeight = it },
                        onRevealFocus = revealFocus,
                    )
                } else {
                    TimelineSheetContent(
                        selectedDate = selectedDate,
                        timeline = timeline ?: TimelineRenderSnapshot(),
                        loaded = timeline != null,
                        photos = libraryPhotos,
                        sleep = sleep,
                        autoCapture = autoCapture,
                        selectedActivityId = focus?.activityId,
                        corrections = corrections,
                        listState = listState,
                        bottomPadding = navigationBottom + 24.dp,
                        modifier = sheetModifier,
                        onDateChange = onDateChange,
                        onFocus = onFocus,
                        onSelectPhotos = onSelectPhotos,
                        expanded = expanded,
                        recordsRevision = recordsRevision,
                        recordedDays = recordedDays,
                        onNamePlace = onNamePlace,
                        onOpenHistory = onOpenHistory,
                        onJoinStay = onJoinStay,
                        onNotStay = onNotStay,
                        onExcludeOutliers = onExcludeOutliers,
                        onUndoCorrection = onUndoCorrection,
                        onPeekRowsHeight = { peekRowsHeight = it },
                        onRevealFocus = revealFocus,
                    )
                }
            },
        ) {
            val mapPadding = PaddingValues(top = statusTop + MapTopInset, bottom = if (expanded) sheetContentHeight + 20.dp else peekHeight)
            val controls: @Composable BoxScope.() -> Unit = {
                Column(
                    // The end inset keeps a long recording status clear of the buttons on the right.
                    Modifier.align(Alignment.TopStart).statusBarsPadding().padding(start = 12.dp, top = 12.dp, end = 124.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                        MapControlButton(Icons.Outlined.Settings, tr("設定"), modifier = Modifier.focusRequester(settingsButton), onClick = onOpenSettings)
                        RecordingPill(autoCapture, online, onOpenSettings)
                    }
                    ModeToggle(mode, onModeChange)
                }
            }
            if (mode == HomeMode.ALL) {
                AllPlacesMap(
                    places = allPlaces,
                    selectedPlaceId = selectedPlaceId,
                    savedCamera = savedAllPlacesCamera,
                    contentPadding = mapPadding,
                    modifier = Modifier.fillMaxSize(),
                    onSelectPlace = { onSelectPlace(it, null) },
                    onMapReady = onMapReady,
                    overlay = controls,
                )
            } else {
                TimelineMap(
                    timeline = timeline ?: TimelineRenderSnapshot(),
                    loaded = timeline != null,
                    viewKey = selectedDate,
                    photos = libraryPhotos,
                    sleepMoments = sleepMoments,
                    contentPadding = mapPadding,
                    focusTarget = focus,
                    modifier = Modifier.fillMaxSize(),
                    onSelectPhotos = onSelectPhotos,
                    onMapReady = onMapReady,
                    overlay = controls,
                )
            }
        }
    }
}

/** How far past the selected day sleep is read, to find the night that starts on it. */
private const val SLEEP_LOOKAHEAD_MS = 24 * 60 * 60 * 1000L

/** Height of the controls stacked over the top of the map. */
private val MapTopInset = 112.dp

@Composable
private fun RecordingPill(recording: Boolean, online: Boolean, onClick: () -> Unit) {
    Surface(onClick = onClick, modifier = Modifier.semantics { role = Role.Button }, shape = CircleShape, color = AppColors.surface, shadowElevation = 3.dp) {
        Row(Modifier.padding(start = 12.dp, end = 14.dp, top = 8.dp, bottom = 8.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Box(Modifier.size(8.dp).background(if (recording) AppColors.mint else AppColors.outlineStrong, CircleShape))
            Text(CaptureStatusText.pill(recording, online), style = MaterialTheme.typography.labelLarge, color = AppColors.ink)
        }
    }
}

private const val NEARBY_WINDOW_MS = 60 * 60_000L

private fun requiredLocationPermissions(context: Context): Array<String> = buildList {
    add(Manifest.permission.ACCESS_FINE_LOCATION)
    add(Manifest.permission.ACCESS_COARSE_LOCATION)
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) add(Manifest.permission.ACTIVITY_RECOGNITION)
    // The recording notification is how the user sees (and stops) background recording.
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) add(Manifest.permission.POST_NOTIFICATIONS)
}.filter { ContextCompat.checkSelfPermission(context, it) != PackageManager.PERMISSION_GRANTED }.toTypedArray()

private fun openAppSettings(context: Context) {
    context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply { data = Uri.parse("package:${context.packageName}") })
}

private fun openHealthConnect(context: Context) {
    runCatching { context.startActivity(HealthConnectClient.getHealthConnectManageDataIntent(context)) }
}

private fun refreshPhotoState(context: Context, scope: kotlinx.coroutines.CoroutineScope, onLoaded: (Boolean, Boolean, List<LibraryPhoto>) -> Unit) {
    val access = PhotoLibrary.hasAnyAccess(context)
    val locationAccess = PhotoLibrary.hasMediaLocationAccess(context)
    scope.launch {
        val photos = try { withContext(Dispatchers.IO) { PhotoLibrary.queryAll(context).also { LibraryPhotoLookup.forPhotos(it) } } }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { return@launch }
        onLoaded(access, locationAccess, photos)
    }
}

/** Writes a Remo JSON document for the local days [from]..[to], reading one day at a time. */
internal suspend fun writeTimelineExport(
    output: java.io.OutputStream,
    store: LogStore,
    from: String,
    to: String,
    sleep: List<SleepSession>? = null,
    writeDiagnostics: ((android.util.JsonWriter, fromMs: Long, toMs: Long) -> Unit)? = null,
) {
    val writer = android.util.JsonWriter(output.bufferedWriter(Charsets.UTF_8))
    writer.setIndent("  ")
    var eventCount = 0
    var photoRecordCount = 0
    var photoCount = 0
    writer.beginObject()
    writer.name("schemaVersion").value(1)
    writer.name("exportedAt").value(isoTimestamp(System.currentTimeMillis()))
    writer.name("range").beginObject().name("from").value(from).name("to").value(to).endObject()
    writer.name("events").beginArray()
    var day = from
    while (day <= to) {
        for (entry in store.entriesOfDay(day)) {
            eventCount += 1
            if (entry.source == EventSource.PHOTO) { photoRecordCount += 1; photoCount += entry.photoCount }
            writer.beginObject()
            writer.name("id").value(entry.id)
            writer.name("startedAt").value(isoTimestamp(entry.startedAt))
            entry.deviceStartedAt?.let { writer.name("deviceStartedAt").value(isoTimestamp(it)) }
            entry.latitude?.let { writer.name("latitude").value(it) }
            entry.longitude?.let { writer.name("longitude").value(it) }
            entry.originalLatitude?.let { writer.name("originalLatitude").value(it) }
            entry.originalLongitude?.let { writer.name("originalLongitude").value(it) }
            entry.locationSource?.let { writer.name("locationSource").value(it.wireValue) }
            writer.name("photoLocationAutoPlacementDisabled").value(entry.photoLocationAutoPlacementDisabled)
            entry.accuracyMeters?.let { writer.name("accuracyMeters").value(it) }
            entry.mediaType?.let { writer.name("mediaType").value(it.wireValue) }
            writer.name("photoCount").value(entry.photoCount.toLong())
            writer.name("source").value(entry.source.wireValue)
            writer.name("updatedAt").value(isoTimestamp(entry.updatedAt))
            writer.endObject()
        }
        day = shiftDay(day, 1)
    }
    writer.endArray()
    writer.name("places").beginArray()
    for (place in store.places().filterNot(NamedPlace::deleted)) {
        writer.beginObject()
            .name("id").value(place.id)
            .name("name").value(place.name)
            .name("latitude").value(place.latitude)
            .name("longitude").value(place.longitude)
            .name("updatedAt").value(place.updatedAt)
        place.radiusMeters?.let { writer.name("radiusMeters").value(it) }
        if (place.anchors.isNotEmpty()) {
            writer.name("anchors").beginArray()
            for (anchor in place.anchors) {
                writer.beginObject()
                    .name("latitude").value(anchor.latitude)
                    .name("longitude").value(anchor.longitude)
                    .name("radiusMeters").value(anchor.radiusMeters)
                    .endObject()
            }
            writer.endArray()
        }
        writer.endObject()
    }
    writer.endArray()
    val exportStart = parseDate(from).timeInMillis
    val exportEnd = parseDate(shiftDay(to, 1)).timeInMillis
    writer.name("corrections").beginArray()
    for (correction in store.corrections().filterNot(TimelineCorrection::deleted)) {
        if (correction.endedAt < exportStart || correction.startedAt >= exportEnd) continue
        writer.beginObject()
            .name("id").value(correction.id)
            .name("kind").value(correction.kind.wireValue)
            .name("startedAt").value(correction.startedAt)
            .name("endedAt").value(correction.endedAt)
            .name("createdAt").value(correction.createdAt)
            .name("source").value(correction.source.wireValue)
            .endObject()
    }
    writer.endArray()
    writer.name("summary").beginObject()
        .name("eventCount").value(eventCount.toLong())
        .name("photoRecordCount").value(photoRecordCount.toLong())
        .name("photoCount").value(photoCount.toLong())
        .endObject()
    if (sleep != null) {
        // Read from Health Connect for this export and listed under the day each one ended on; importers ignore it.
        writer.name("sleep").beginArray()
        for (session in sleep) {
            writer.beginObject()
                .name("startedAt").value(isoTimestamp(session.startedAt))
                .name("endedAt").value(isoTimestamp(session.endedAt))
                .endObject()
        }
        writer.endArray()
    }
    if (writeDiagnostics != null) {
        // What the recording service decided and why; importers ignore it.
        writer.name("diagnostics")
        writeDiagnostics(writer, parseDate(from).timeInMillis, parseDate(shiftDay(to, 1)).timeInMillis - 1)
    }
    writer.endObject()
    writer.flush()
}

/** The records on this device are backed up to another account than the one that signed in. */
@Composable
private fun OwnershipDialog(email: String, onMerge: () -> Unit, onReplace: () -> Unit, onSignOut: () -> Unit) {
    var confirmReplace by remember { mutableStateOf(false) }
    if (confirmReplace) {
        ConfirmDeleteDialog(
            title = tr("この端末の記録を削除しますか？"),
            message = tr("別のアカウントで使っていた記録をこの端末から削除し、ログインしたアカウントの記録を表示します。元のアカウントのバックアップは残ります。削除前に撮った写真は、再び取り込まれません。"),
            onDismiss = { confirmReplace = false },
            onConfirm = onReplace,
            confirmLabel = tr("削除して切り替える"),
        )
        return
    }
    androidx.compose.material3.AlertDialog(
        // Escape, back or a tap outside must not sign the user out.
        onDismissRequest = {},
        title = { DialogTitle(tr("別のアカウントの記録があります")) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(tr("この端末には、別のアカウントでバックアップしていた記録が残っています。{0} にログインしました。", email.ifBlank { tr("別のアカウント") }), style = MaterialTheme.typography.bodyMedium, color = AppColors.inkSecondary)
                Text(tr("「このアカウントに保存」を選ぶと、残っている記録をこのアカウントにもバックアップします。自分の記録でない場合は選ばないでください。"), style = MaterialTheme.typography.bodyMedium, color = AppColors.inkSecondary)
                androidx.compose.material3.TextButton(onClick = { confirmReplace = true }) { Text(tr("記録を削除して切り替える"), color = AppColors.danger) }
            }
        },
        confirmButton = { androidx.compose.material3.TextButton(onClick = onMerge) { Text(tr("このアカウントに保存")) } },
        dismissButton = { androidx.compose.material3.TextButton(onClick = onSignOut) { Text(tr("ログアウト")) } },
    )
}

/** Shown before the system permission prompts, which appear without any context of their own. */
@Composable
private fun LocationIntroDialog(onStart: () -> Unit, onLater: () -> Unit) {
    androidx.compose.material3.AlertDialog(
        onDismissRequest = onLater,
        title = { DialogTitle(tr("位置情報を記録しますか？")) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(tr("移動中は10秒、静止中は5分ごとに現在地を記録して、1日の移動と滞在を地図にまとめます。アプリを閉じている間も、通知を表示して記録を続けます。"), style = MaterialTheme.typography.bodyMedium, color = AppColors.inkSecondary)
                Text(tr("記録は端末に保存され、ログインしたときだけバックアップされます。次に、位置情報・身体活動（静止の判定に使用）・通知の許可を確認します。記録は設定からいつでも停止できます。"), style = MaterialTheme.typography.bodyMedium, color = AppColors.inkSecondary)
            }
        },
        confirmButton = { androidx.compose.material3.TextButton(onClick = onStart) { Text(tr("記録を始める")) } },
        dismissButton = { androidx.compose.material3.TextButton(onClick = onLater) { Text(tr("あとで")) } },
    )
}

private fun isoTimestamp(value: Long): String = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US).apply {
    timeZone = TimeZone.getTimeZone("UTC")
}.format(Date(value))

/** The import explains what is wrong with a file itself; what the system reports is not meant to be shown. */
internal fun importErrorMessage(error: Throwable): String =
    error.message?.takeIf { error is IllegalArgumentException || error is IllegalStateException } ?: tr("インポートに失敗しました")

internal fun deletionErrorMessage(error: Throwable): String = when {
    error is TokenUnavailableException -> error.message.orEmpty()
    isSessionRejected(error) -> tr("ログインの有効期限が切れたため削除できませんでした。もう一度ログインしてからお試しください")
    error is java.io.IOException || error is ApiException -> tr("クラウドに接続できないため削除できませんでした")
    else -> tr("記録を削除できませんでした")
}
