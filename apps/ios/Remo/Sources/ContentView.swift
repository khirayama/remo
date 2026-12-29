import CoreLocation
import Combine
import MapKit
import Photos
import SwiftUI
import UniformTypeIdentifiers
import UIKit

func hasUsableCoordinates(_ latitude: Double?, _ longitude: Double?) -> Bool {
    guard let latitude, let longitude,
          latitude.isFinite, longitude.isFinite,
          (-90...90).contains(latitude), (-180...180).contains(longitude)
    else { return false }
    return !(latitude == 0 && longitude == 0)
}

enum EventSource: String, Codable {
    case location
    case photo
}

enum MediaType: String, Codable {
    case photo
    case video
}

enum PhotoLocationSource: String, Codable {
    case exif
    case inferred
    case manual
    case removed
}

struct LogEntry: Codable, Identifiable, Equatable {
    let id: String
    var startedAt: Date
    var latitude: Double?
    var longitude: Double?
    var originalLatitude: Double?
    var originalLongitude: Double?
    var locationSource: PhotoLocationSource?
    var photoLocationAutoPlacementDisabled: Bool?
    var accuracyMeters: Double?
    var mediaType: MediaType?
    var photoCount: Int
    var source: EventSource
    var updatedAt: Date
    /// What the device clock said, only when `startedAt` was corrected to another time.
    var deviceStartedAt: Date?
    /// Where this fix lies on the monotonic clock and how `startedAt` was
    /// found. They only mean something on this device: never exported or uploaded.
    var clockBoot: String?
    var clockMonoMs: Int64?
    var clockBasis: ClockBasis?
    /// Set only on the copy shown on screen when a photo's position was filled
    /// in from the location log; never stored, exported or uploaded.
    var isAutoPlaced = false

    private enum CodingKeys: String, CodingKey {
        case id, startedAt, latitude, longitude, originalLatitude, originalLongitude, locationSource, photoLocationAutoPlacementDisabled, accuracyMeters, mediaType, photoCount, source, updatedAt, deviceStartedAt
    }

    init(id: String = UUID().uuidString, startedAt: Date = Date(), latitude: Double? = nil, longitude: Double? = nil, originalLatitude: Double? = nil, originalLongitude: Double? = nil, locationSource: PhotoLocationSource? = nil, photoLocationAutoPlacementDisabled: Bool? = false, accuracyMeters: Double? = nil, mediaType: MediaType? = nil, photoCount: Int = 0, source: EventSource = .location, updatedAt: Date = Date(), deviceStartedAt: Date? = nil, clockBoot: String? = nil, clockMonoMs: Int64? = nil, clockBasis: ClockBasis? = nil) {
        self.id = id
        self.startedAt = startedAt
        self.latitude = hasUsableCoordinates(latitude, longitude) ? latitude : nil
        self.longitude = hasUsableCoordinates(latitude, longitude) ? longitude : nil
        self.originalLatitude = hasUsableCoordinates(originalLatitude, originalLongitude) ? originalLatitude : nil
        self.originalLongitude = hasUsableCoordinates(originalLatitude, originalLongitude) ? originalLongitude : nil
        self.locationSource = locationSource
        self.photoLocationAutoPlacementDisabled = photoLocationAutoPlacementDisabled
        self.accuracyMeters = accuracyMeters.flatMap { $0.isFinite && (0...1_000_000).contains($0) ? $0 : nil }
        self.mediaType = source == .photo ? mediaType ?? .photo : nil
        self.photoCount = max(0, photoCount)
        self.source = source
        self.updatedAt = updatedAt
        self.deviceStartedAt = source == .location && deviceStartedAt != startedAt ? deviceStartedAt : nil
        self.clockBoot = clockBoot
        self.clockMonoMs = clockMonoMs
        self.clockBasis = clockBasis
    }

    var displayTitle: String { source == .photo ? tr("写真") : tr("位置情報") }
}

/// The app's single timeline. The UI, the location service and background
/// refresh share this instance. The records themselves live in [LogDatabase]
/// and are read from there when needed; `revision` changes whenever stored
/// records change, and screens reload what they show from it.
@MainActor
final class LogStore: ObservableObject {
    static let shared = LogStore(database: .shared)

    @Published private(set) var revision = 0
    /// Set when a write could not be stored (for example, the disk is full).
    @Published var writeFailed = false
    let database: LogDatabase

    /// False when the database could not be opened (disk full, corrupt file):
    /// nothing is stored and the home screen says so.
    var storageAvailable: Bool { database.isAvailable }

    init(database: LogDatabase) {
        self.database = database
        database.onChange = { [weak self] in Task { @MainActor [weak self] in self?.revision += 1 } }
        database.onWriteFailure = { [weak self] in Task { @MainActor [weak self] in self?.writeFailed = true } }
    }

    func add(_ entry: LogEntry) { database.upsert([entry]) }

    /// Writes a location sample just taken, at [monoMs] on the monotonic clock.
    func addCaptured(_ entry: LogEntry, monoMs: Int64) { database.addCaptured(entry, boot: DeviceTime.bootSession, monoMs: monoMs) }

    /// Writes the photo records of a library scan.
    func upsertScanned(_ entries: [LogEntry]) { database.upsertScanned(entries) }

    /// Stores imported records in batches, so a large file is not one long transaction.
    func importAll(_ entries: [LogEntry]) {
        for start in stride(from: 0, to: entries.count, by: 2_000) {
            database.upsert(Array(entries[start..<min(start + 2_000, entries.count)]))
        }
    }

    func delete(_ entry: LogEntry) {
        database.delete([entry.id])
        // The record is gone for good: its archived photos must not bring it
        // back on the next scan.
        if entry.source == .photo { PhotoIndexDatabase.shared.removeArchived(eventIDs: [entry.id]) }
    }

    func deleteAll(_ ids: Set<String>) { database.delete(Array(ids)) }

    func clearAll() { database.clear() }
}

/// The names the user gave to places, shown instead of the geocoder's label.
@MainActor
final class NamedPlaces: ObservableObject {
    static let shared = NamedPlaces()
    @Published private(set) var places: [NamedPlace] = []

    func reload(from database: LogDatabase = .shared) {
        let loaded = database.places()
        if loaded != places { places = loaded }
    }

    /// The named place at `coordinate`: the nearest anchor whose radius reaches it.
    func place(at coordinate: CLLocationCoordinate2D) -> NamedPlace? {
        matchPlace(places, coordinate)?.place
    }

    /// The label to show for a place: the user's name for it when there is one, over the geocoder's.
    func label(_ label: StayPlaceLabel?, at coordinate: CLLocationCoordinate2D) -> StayPlaceLabel? {
        guard let name = place(at: coordinate)?.name else { return label }
        return StayPlaceLabel(placeName: name, address: label?.address ?? label?.placeName)
    }
}

struct StayPlaceLabel: Equatable {
    let placeName: String?
    let address: String?

    var primary: String { placeName ?? address ?? tr("滞在ポイント") }

    /// A name to offer when the user names the place: a building or shop. The
    /// geocoder also answers with the street or town, which the address repeats.
    var suggestedName: String? {
        guard let placeName, let address, !address.contains(placeName) else { return nil }
        return placeName
    }
}

/// Resolves place names through the device geocoder in Japanese, one request
/// per recurring place, and shares the result with every visit to that place.
@MainActor
final class StayPlaceLabelResolver: ObservableObject {
    /// Keyed by `StayPlace.id` and by every visit's `StayCluster.id`.
    @Published private(set) var labels: [String: StayPlaceLabel] = [:]
    private static var cache: [String: StayPlaceLabel] = [:]
    /// Offline lookups fail without an answer; don't retry every row for a minute.
    private static var failureGate = GeocodeFailureGate()

    /// One place's label, shared with the per-day cache; used by lazily shown rows.
    static func label(for coordinate: CLLocationCoordinate2D) async -> StayPlaceLabel? {
        // A name the user gave to the place replaces the geocoder's, and still
        // shows while offline because it is stored on the device.
        NamedPlaces.shared.label(await geocoded(coordinate), at: coordinate)
    }

    /// Lets the next display retry the places the geocoder could not name offline.
    static func invalidateFailures() {
        failureGate.reset()
    }

    private static func geocoded(_ coordinate: CLLocationCoordinate2D) async -> StayPlaceLabel? {
        let key = String(format: "%.4f,%.4f", coordinate.latitude, coordinate.longitude)
        if let cached = cache[key] { return cached }
        // CLGeocoder needs the network. Skip the request entirely while offline
        // so a row does not wait for a timeout.
        guard ConnectivityMonitor.shared.isOnline else { return nil }
        let now = Date()
        guard failureGate.shouldAttempt(key, now: now) else { return nil }
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        guard let placemark = try? await CLGeocoder().reverseGeocodeLocation(location, preferredLocale: RemoFormat.addressLocale).first,
              let label = stayPlaceLabel(placemark) else {
            failureGate.recordFailure(key, now: Date())
            return nil
        }
        failureGate.recordSuccess(key)
        cache[key] = label
        return label
    }

    func resolve(_ places: [StayPlace]) async {
        var resolved: [String: StayPlaceLabel] = [:]
        func assign(_ label: StayPlaceLabel, to place: StayPlace) {
            resolved[place.id] = label
            place.visits.forEach { resolved[$0.id] = label }
        }
        for place in places {
            guard !Task.isCancelled else { return }
            guard let label = await Self.label(for: place.coordinate) else { continue }
            assign(label, to: place)
            labels = labels.merging(resolved) { _, new in new }
        }
        if !Task.isCancelled { labels = resolved }
    }
}

private let houseNumberPattern = try! NSRegularExpression(pattern: "^[0-9\\s\\-－−‐ー丁目番地号の]+$")

/// Normalizes full-width digits and hyphens so "丸の内１丁目９−１" reads "丸の内1丁目9-1".
func normalizeAddressText(_ value: String) -> String {
    var result = ""
    for scalar in value.unicodeScalars {
        switch scalar.value {
        case 0xFF10...0xFF19: result.unicodeScalars.append(UnicodeScalar(scalar.value - 0xFF10 + 0x30)!)
        case 0xFF0D, 0x2212, 0x2010: result.append("-")
        default: result.unicodeScalars.append(scalar)
        }
    }
    return result.trimmingCharacters(in: .whitespacesAndNewlines)
}

func isHouseNumber(_ value: String) -> Bool {
    houseNumberPattern.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
}

/// Short display label like Android's: the place or street as the title and the
/// address without country, postal code or prefecture ("千代田区丸の内1丁目9-1").
func stayPlaceLabel(_ placemark: CLPlacemark) -> StayPlaceLabel? {
    let parts = [placemark.locality, placemark.subLocality, placemark.thoroughfare, placemark.subThoroughfare]
        .compactMap { $0.map(normalizeAddressText) }
        .filter { !$0.isEmpty }
    var address = ""
    for part in parts where !address.contains(part) {
        address = part.hasPrefix(address) && !address.isEmpty ? part : address + part
    }
    let addressLine = address.isEmpty ? nil : address
    let thoroughfare = placemark.thoroughfare.map(normalizeAddressText)
    let candidates = [placemark.areasOfInterest?.first, placemark.name, placemark.thoroughfare, placemark.subLocality, placemark.locality]
        .compactMap { $0.map(normalizeAddressText) }
    // Geocoders often return the street address itself as the name
    // ("丸の内1丁目9-1"); prefer the street in that case, like Android.
    let placeName = candidates.first { name in
        guard !name.isEmpty, !isHouseNumber(name), name != addressLine else { return false }
        if let thoroughfare, name != thoroughfare, name.hasPrefix(thoroughfare) { return false }
        if let addressLine, addressLine.hasSuffix(name), name != thoroughfare { return false }
        return true
    }
    guard placeName != nil || addressLine != nil else { return nil }
    return StayPlaceLabel(placeName: placeName, address: addressLine)
}

struct ContentView: View {
    @EnvironmentObject private var auth: AuthStore
    private let preferences = Preferences.shared

    var body: some View {
        Group {
            switch auth.phase {
            case .loading: ProgressView().tint(RemoStyle.green).frame(maxWidth: .infinity, maxHeight: .infinity).background(RemoStyle.background)
            case .signedOut, .signedIn: TrackerHomeView()
            }
        }
        .tint(RemoStyle.green)
        .preferredColorScheme(preferences.theme.colorScheme)
        .environment(\.locale, RemoFormat.locale)
    }
}

/// How far the location permission goes. Recording works from `approximate` up, and each step below `always` loses something.
enum LocationAccess {
    case none
    case approximate
    case whileInUse
    case always

    static var current: LocationAccess {
        let manager = CLLocationManager()
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            if manager.accuracyAuthorization == .reducedAccuracy { return .approximate }
            return manager.authorizationStatus == .authorizedAlways ? .always : .whileInUse
        default:
            return .none
        }
    }
}

private struct TrackerHomeView: View {
    @EnvironmentObject private var auth: AuthStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var store = LogStore.shared
    @ObservedObject private var namedPlaces = NamedPlaces.shared
    @ObservedObject private var corrections = TimelineCorrections.shared
    @StateObject private var automaticCapture = AutomaticCaptureService.shared
    @StateObject private var photoLibrary = PhotoLibraryStore()
    @StateObject private var photoIndexer = PhotoTimelineIndexer()
    @State private var selectedDate = Calendar.current.startOfDay(for: Date())
    /// Only the selected day is kept in memory; it is read again whenever the stored records change.
    @State private var dayRecords: (date: Date, logs: [LogEntry])?
    /// Bumped whenever `dayRecords` is replaced, so the timeline rebuilds from
    /// a cheap key instead of comparing every record on each body evaluation.
    @State private var logsRevision = 0
    /// Bumped when the system clock or time zone changes.
    @State private var timeRevision = 0
    /// The zone `selectedDate` and the export range are days of.
    @State private var dayZone = TimeZone.current
    /// The library revision whose records the last completed scan stored; nil asks for a scan.
    @State private var scannedLibraryRevision: Int?
    @State private var selectedLog: LogEntry?
    @State private var showingSettings = false
    @State private var locationAccess = LocationAccess.current
    @State private var sleepAccess = SleepData.Access.unavailable
    @State private var sleepRevision = 0
    /// Read from HealthKit for the selected day; it is read again whenever the app comes back to the foreground.
    @State private var daySleep: (date: Date, sessions: [SleepSession], moments: [SleepMoment])?
    @State private var syncStatus = "端末に保存済み"
    @State private var status: String?
    @State private var confirmingDeleteAll = false
    @State private var confirmingAccountDeletion = false
    @State private var showingApiTokens = false
    @State private var showingEmailChange = false
    @State private var showingPasswordChange = false
    /// Mirrors the signed-in account's setting so the switch redraws.
    @State private var videoClipEnabled = VideoClipSettings.isEnabled()
    @State private var accountDeletionPassword = ""
    @State private var showingExport = false
    @State private var exportRequested = false
    @State private var exportFile: ExportFile?
    @State private var showingImportPicker = false
    @State private var exportStartDate = Calendar.current.startOfDay(for: Date())
    @State private var exportEndDate = Calendar.current.startOfDay(for: Date())
    @State private var syncInFlight = false
    @State private var syncQueued = false
    // A forced request made while a sync runs must stay forced when it is rerun,
    // or the five-minute throttle would drop it.
    @State private var syncQueuedForce = false
    // Monotonic milliseconds (DeviceTime), so setting the clock back does not pause automatic backup.
    @State private var lastSyncAttemptAt: Int64?
    @State private var lastPullAt: Int64?
    @State private var lastBackupAt: Date? = UserDefaults.standard.object(forKey: "remo.last-backup-at") as? Date
    /// Records the server refused; counted in the backup status and settings.
    @State private var rejectedRecords = 0
    /// A library change arrived while a scan was running; one rerun follows it.
    @State private var photoIndexQueued = false
    @State private var showingStorageError = false
    @State private var showingAuth = false
    /// The records on this device are backed up to another account than the one signed in.
    @State private var ownershipConflict = false
    @State private var confirmingReplace = false
    @State private var showingIntro = !UserDefaults.standard.bool(forKey: introShownKey) && CLLocationManager().authorizationStatus == .notDetermined
    @StateObject private var stayIndex = StayIndexStore()
    @StateObject private var connectivity = ConnectivityMonitor.shared

    private static let introShownKey = "remo.intro.shown"
    private var canLocate: Bool { locationAccess != .none }
    private var capturing: Bool { automaticCapture.isEnabled && canLocate }
    private var signedIn: Bool { auth.phase == .signedIn }

    var body: some View {
        ZStack {
            TimelineHomeView(
                date: $selectedDate,
                logs: dayRecords?.logs ?? [],
                logsDate: dayRecords?.date,
                logsRevision: logsRevision,
                recordsRevision: store.revision,
                timeRevision: timeRevision,
                assetIndex: photoLibrary.assetIndex,
                // Another day's sleep is not shown while the selected day is being read.
                sleep: daySleep.flatMap { $0.date == selectedDate ? $0.sessions : nil } ?? [],
                sleepMoments: daySleep.flatMap { $0.date == selectedDate ? $0.moments : nil } ?? [],
                isCapturing: capturing,
                isOnline: connectivity.isOnline,
                canLocate: canLocate,
                // The timeline shows photos with an estimated position filled in;
                // editing uses the stored record, so an estimate is never taken
                // for the position the photo was taken at.
                onEditPhoto: { selectedLog = store.database.entry(id: $0.id) ?? $0 },
                onOpenSettings: { withMotion(.easeOut(duration: 0.25)) { showingSettings = true } },
                onRenamePlace: renamePlace,
                corrections: corrections.corrections,
                onAddCorrection: addCorrection,
                onRemoveCorrection: removeCorrection,
                onSavePlaces: savePlaces,
                stayIndex: stayIndex,
                showingSettings: showingSettings,
                covered: covered,
            )
            // Settings covers the screen: what is under it takes neither VoiceOver nor the keyboard.
            .disabled(showingSettings)
            .accessibilityHidden(showingSettings)
            if showingSettings {
                SettingsView(state: settingsState, actions: settingsActions)
                    .id(timeRevision)
                    .transition(.move(edge: .trailing))
                    .zIndex(1)
            }
        }
        .overlay(alignment: .bottom) {
            if let status { Snackbar(message: status).zIndex(2) }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: status)
        // The message is not focused, so VoiceOver has to be told about it.
        .onChange(of: status) { _, message in
            if let message { announce(message) }
        }
        .task(id: status) {
            guard status != nil else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { status = nil }
        }
        .task {
            connectivity.start()
            // The system prompts appear without context of their own: on a first
            // launch the intro explains them and starts recording from there.
            if !showingIntro { automaticCapture.startIfPossible(); photoLibrary.requestAccess() }
            if !store.storageAvailable { showingStorageError = true }
            refreshRejectedCount()
            await refreshSleep()
            await indexPhotos(syncAfter: false)
            await sync(force: true)
        }
        .task(id: "\(sleepRevision)@\(selectedDate.timeIntervalSince1970)@\(timeRevision)") {
            let date = selectedDate
            guard sleepAccess.requested, let end = Calendar.current.date(byAdding: .day, value: 1, to: date),
                  let lookahead = Calendar.current.date(byAdding: .day, value: 1, to: end) else { daySleep = nil; return }
            // Also the night that ends the next day: its bedtime belongs to the selected day's replay.
            let sessions = await SleepData.sessions(endingIn: date..<lookahead)
            guard !Task.isCancelled else { return }
            daySleep = (date, sessions.filter { (date..<end).contains($0.endedAt) }, sleepMoments(sessions, in: date..<end))
        }
        .task(id: "\(store.revision)@\(selectedDate.timeIntervalSince1970)@\(timeRevision)") {
            let date = selectedDate, database = store.database
            let logs = await Task.detached(priority: .userInitiated) { database.entries(onDayOf: date) }.value
            guard !Task.isCancelled else { return }
            dayRecords = (date, logs)
            logsRevision += 1
        }
        .onChange(of: photoLibrary.status) { _, _ in Task { await indexPhotos() } }
        .onReceive(photoLibrary.$revision.dropFirst()) { _ in Task { await indexPhotos() } }
        .onReceive(automaticCapture.$status) { _ in locationAccess = .current }
        .onReceive(store.$revision) { _ in
            stayIndex.schedule(database: store.database)
            namedPlaces.reload(from: store.database)
            corrections.reload(from: store.database)
            refreshRejectedCount()
        }
        .onChange(of: store.writeFailed) { _, failed in
            guard failed else { return }
            status = tr("記録を保存できませんでした。端末の空き容量を確認してください")
            store.writeFailed = false
            // The scanned photo records may be what was lost.
            scannedLibraryRevision = nil
        }
        .onEscapeKey(when: showingStorageError) { showingStorageError = false }
        .onEscapeKey(when: confirmingAccountDeletion) { accountDeletionPassword = ""; confirmingAccountDeletion = false }
        .onEscapeKey(when: confirmingDeleteAll) { confirmingDeleteAll = false }
        // Each of its choices changes something, so Esc leaves it up.
        .onEscapeKey(when: ownershipConflict) {}
        .onEscapeKey(when: confirmingReplace) {
            confirmingReplace = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { ownershipConflict = true }
        }
        .alert(tr("記録を保存できません"), isPresented: $showingStorageError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(tr("端末の記録用データベースを開けませんでした。空き容量を確認してから、Remoを開き直してください。記録は保存されません。"))
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            locationAccess = .current
            if !showingIntro { automaticCapture.startIfPossible() }
            // A change of zone that was not announced while suspended is picked up here.
            NSTimeZone.resetSystemTimeZone()
            if TimeZone.current.identifier != dayZone.identifier { systemTimeChanged() }
            photoLibrary.reloadIfChanged()
            // While the app is in the background the access can be taken away and last night's sleep can arrive.
            Task { await auth.refreshAccount(); await refreshSleep(); await indexPhotos(syncAfter: false); await sync(force: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange).receive(on: DispatchQueue.main)) { _ in systemTimeChanged() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange).receive(on: DispatchQueue.main)) { _ in systemTimeChanged() }
        .onReceive(NotificationCenter.default.publisher(for: .remoAutomaticLogSaved)) { _ in Task { await sync() } }
        .fullScreenCover(item: $selectedLog) { log in
            PhotoLocationEditor(
                entry: log,
                // Location samples around the photo: the suggestion reads the track near it.
                allLogs: store.database.entries(from: log.startedAt.addingTimeInterval(-3_600), to: log.startedAt.addingTimeInterval(3_600)),
                onClose: { selectedLog = nil },
                onUpdate: { updated in
                    announce(tr("位置を保存しました"))
                    store.add(updated)
                    selectedLog = updated
                    Task { await sync(force: true) }
                },
                onDelete: { store.delete(log); selectedLog = nil; status = tr("記録を削除しました"); Task { await sync(force: true) } },
            )
        }
        .sheet(isPresented: $showingExport, onDismiss: {
            if exportRequested { exportRequested = false; exportLogs(from: exportStartDate, through: exportEndDate) }
        }) {
            ExportRangeSheet(startDate: $exportStartDate, endDate: $exportEndDate, count: exportCounts) { exportRequested = true }
        }
        .sheet(item: $exportFile) { file in ShareSheet(items: [file.url]).onEscapeKey { exportFile = nil } }
        .sheet(isPresented: $showingApiTokens) {
            ApiTokenSheet {
                syncStatus = sessionExpiredStatus
                status = tr("ログインの有効期限が切れました。設定からもう一度ログインしてください")
                auth.expireSession()
            }
            .environmentObject(auth)
        }
        .sheet(isPresented: $showingEmailChange) { EmailChangeSheet().environmentObject(auth) }
        .sheet(isPresented: $showingPasswordChange) { PasswordChangeSheet().environmentObject(auth) }
        // The system picker closes itself; this keeps Esc from closing settings under it.
        .onEscapeKey(when: showingImportPicker) { showingImportPicker = false }
        .fileImporter(isPresented: $showingImportPicker, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            Task { await importLogs(result) }
        }
        .fullScreenCover(isPresented: $showingAuth) { AuthView(onClose: { showingAuth = false }).environmentObject(auth) }
        .fullScreenCover(isPresented: $showingIntro) {
            IntroView(
                onStart: {
                    UserDefaults.standard.set(true, forKey: Self.introShownKey)
                    showingIntro = false
                    automaticCapture.startIfPossible()
                    photoLibrary.requestAccess()
                },
                onLater: {
                    UserDefaults.standard.set(true, forKey: Self.introShownKey)
                    showingIntro = false
                    if automaticCapture.isEnabled { automaticCapture.toggle() }
                },
            )
        }
        .onChange(of: auth.phase) { previous, phase in
            videoClipEnabled = VideoClipSettings.isEnabled()
            if phase == .signedIn {
                if previous == .signedOut { announce(tr("ログインしました")) }
                showingAuth = false
                lastSyncAttemptAt = nil
                lastPullAt = nil
                Task { await sync(force: true) }
            } else if phase == .signedOut {
                lastSyncAttemptAt = nil
                lastPullAt = nil
                ownershipConflict = false
                if syncStatus != sessionExpiredStatus { syncStatus = "端末に保存済み" }
            }
        }
        .alert(tr("アカウントを削除しますか？"), isPresented: $confirmingAccountDeletion) {
            SecureField(tr("パスワード"), text: $accountDeletionPassword)
            // Return in the password field confirms, as in any dialog with one field.
            Button(tr("削除する"), role: .destructive) { Task { await deleteAccount() } }
                .keyboardShortcut(.defaultAction)
            Button(tr("キャンセル"), role: .cancel) { accountDeletionPassword = "" }
        } message: {
            Text(tr("アカウントとクラウドのバックアップを削除します。この操作は元に戻せません。この端末の記録は残ります。"))
        }
        .alert(tr("すべての記録を削除しますか？"), isPresented: $confirmingDeleteAll) {
            Button(tr("すべて削除"), role: .destructive) { Task { await deleteAllData() } }
            Button(tr("キャンセル"), role: .cancel) {}
        } message: {
            Text(signedIn && !ownershipConflict
                ? tr("この端末とクラウドのバックアップから、位置と写真の記録をすべて削除し、位置情報の記録を停止します。他の端末に保存されている記録は、その端末に残ります。この操作は元に戻せません。削除前に撮った写真は、再び取り込まれません。")
                : tr("この端末から、位置と写真の記録をすべて削除し、位置情報の記録を停止します。この操作は元に戻せません。削除前に撮った写真は、再び取り込まれません。"))
        }
        .alert(tr("別のアカウントの記録があります"), isPresented: $ownershipConflict) {
            Button(tr("このアカウントに保存")) { resolveOwnership(replace: false) }
            // The next alert can only appear once this one has been dismissed.
            Button(tr("記録を削除して切り替える"), role: .destructive) { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { confirmingReplace = true } }
            Button(tr("ログアウト"), role: .cancel) { Task { await auth.signOut() } }
        } message: {
            Text(tr("この端末には、別のアカウントでバックアップしていた記録が残っています。「このアカウントに保存」を選ぶと、残っている記録をログインしたアカウントにもバックアップします。自分の記録でない場合は選ばないでください。"))
        }
        .alert(tr("この端末の記録を削除しますか？"), isPresented: $confirmingReplace) {
            Button(tr("削除して切り替える"), role: .destructive) { resolveOwnership(replace: true) }
            Button(tr("キャンセル"), role: .cancel) { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { ownershipConflict = true } }
        } message: {
            Text(tr("別のアカウントで使っていた記録をこの端末から削除し、ログインしたアカウントの記録を表示します。元のアカウントのバックアップは残ります。削除前に撮った写真は、再び取り込まれません。"))
        }
    }

    private let sessionExpiredStatus = "再ログインが必要です"
    private let storageLimitStatus = "保存上限に達しました · 端末に保存済み"
    private let backedUpStatus = "バックアップ済み"

    /// `syncStatus` holds the Japanese text; it is translated only here.
    private var syncStatusText: String {
        // A refused record is not backed up: the status says so instead of
        // claiming everything is in the backup.
        syncStatus == backedUpStatus && rejectedRecords > 0
            ? tr("バックアップ済み（{0}件は送信できません）", rejectedRecords)
            : tr(syncStatus)
    }

    /// Something is presented over the home screen or settings.
    private var covered: Bool {
        selectedLog != nil || showingExport || exportFile != nil || showingImportPicker || showingApiTokens
            || showingEmailChange || showingPasswordChange || showingAuth || showingIntro || showingStorageError
            || confirmingDeleteAll || confirmingAccountDeletion || ownershipConflict || confirmingReplace
    }

    private var settingsState: SettingsState {
        SettingsState(autoCapture: capturing, isOnline: connectivity.isOnline, locationAccess: locationAccess, photoAccess: photoLibrary.hasAccess, sleepAccess: sleepAccess, syncStatus: syncStatusText, lastBackupAt: lastBackupAt, rejectedRecords: rejectedRecords, videoClipEnabled: videoClipEnabled, email: auth.phase == .signedIn ? auth.user.flatMap { $0.email.isEmpty ? nil : $0.email } ?? tr("ログイン中") : nil)
    }

    private var settingsActions: SettingsActions {
        SettingsActions(
            onBack: { withMotion(.easeOut(duration: 0.25)) { showingSettings = false } },
            onCapture: toggleCapture,
            onLocationAccess: requestLocationAccess,
            onPhotos: requestPhotoAccess,
            onSleep: { Task { await requestSleepAccess() } },
            onExport: {
                exportStartDate = selectedDate
                exportEndDate = selectedDate
                showingExport = true
            },
            onImport: { showingImportPicker = true },
            onDeleteAll: { confirmingDeleteAll = true },
            onBackup: {
                Task {
                    await sync(force: true)
                    // Only a backup the user asked for says how it ended.
                    if !syncInFlight { announce(syncStatusText) }
                }
            },
            onOpenAuth: { showingAuth = true },
            onSignOut: { Task { await auth.signOut() } },
            onDeleteAccount: { accountDeletionPassword = ""; confirmingAccountDeletion = true },
            onChangeEmail: { showingEmailChange = true },
            onChangePassword: { showingPasswordChange = true },
            onDisplaySettings: { choice in Task { await auth.chooseDisplaySettings(choice) } },
            onApiTokens: { showingApiTokens = true },
            onVideoClip: setVideoClip,
        )
    }

    private func setVideoClip(_ enabled: Bool) {
        VideoClipSettings.setEnabled(enabled)
        videoClipEnabled = VideoClipSettings.isEnabled()
        if enabled { VideoClipBackup.shared.start() } else { VideoClipBackup.shared.cancel() }
        VideoClipBackup.schedule()
    }

    /// Day boundaries and labels follow the system clock and time zone.
    private func systemTimeChanged() {
        NSTimeZone.resetSystemTimeZone()
        let zone = TimeZone.current
        if zone.identifier != dayZone.identifier {
            selectedDate = sameCalendarDay(selectedDate, from: dayZone)
            exportStartDate = sameCalendarDay(exportStartDate, from: dayZone)
            exportEndDate = sameCalendarDay(exportEndDate, from: dayZone)
            dayZone = zone
            // The photos are organized by local day.
            photoLibrary.reload()
            scannedLibraryRevision = nil
        }
        timeRevision += 1
        stayIndex.schedule(database: store.database)
    }

    private func refreshRejectedCount() {
        rejectedRecords = store.database.rejectedCount()
    }

    private func dayRange(_ start: Date, _ end: Date) -> (from: Date, to: Date) {
        let from = Calendar.current.startOfDay(for: min(start, end))
        let to = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: max(start, end))) ?? from
        return (from, to)
    }

    /// Counted by the database; the records themselves are not loaded.
    private func exportCounts(_ start: Date, _ end: Date) -> (locations: Int, photos: Int) {
        let range = dayRange(start, end)
        let summary = store.database.summarize(from: range.from, to: range.to)
        return (summary.locations, summary.photos)
    }

    private func toggleCapture() {
        locationAccess = .current
        if capturing {
            automaticCapture.toggle()
            status = tr("位置情報の記録を停止しました")
        } else if canLocate {
            if !automaticCapture.isEnabled { automaticCapture.toggle() }
            status = tr("位置情報の記録を開始しました")
        } else if CLLocationManager().authorizationStatus == .notDetermined {
            if !automaticCapture.isEnabled { automaticCapture.toggle() } else { automaticCapture.startIfPossible() }
        } else {
            status = tr("位置情報の記録には許可が必要です")
            openAppSettings()
        }
    }

    private func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }

    private func requestLocationAccess() {
        locationAccess = .current
        // The system asks only once; after that the choice is changed in the Settings app.
        if locationAccess == .none, CLLocationManager().authorizationStatus == .notDetermined { toggleCapture() } else { openAppSettings() }
    }

    private func refreshSleep() async {
        sleepAccess = await SleepData.access()
        sleepRevision += 1
    }

    private func requestSleepAccess() async {
        if sleepAccess == .notRequested {
            await SleepData.requestAccess()
            await refreshSleep()
            if sleepAccess == .noData { status = tr("睡眠を読み取れません。ヘルスケアに睡眠の記録があるか確認してください") }
        } else if let url = URL(string: "x-apple-health://") {
            // The access to health data is changed in the Health app, not on this app's page in Settings.
            if await !UIApplication.shared.open(url) { status = tr("ヘルスケアアプリでRemoへの共有を確認してください") }
        }
    }

    private func renamePlace(_ coordinate: CLLocationCoordinate2D, _ name: String) {
        let current = namedPlaces.place(at: coordinate)
        store.database.putPlace(NamedPlace(
            id: current?.id ?? UUID().uuidString,
            name: name,
            latitude: current?.latitude ?? coordinate.latitude,
            longitude: current?.longitude ?? coordinate.longitude,
            radiusMeters: current?.radiusMeters,
            anchors: current?.anchors,
            mergedInto: current?.mergedInto,
            // Whole milliseconds, like the backup keeps them.
            updatedAt: Date(timeIntervalSince1970: (Date().timeIntervalSince1970 * 1000).rounded() / 1000),
            deleted: name.isEmpty,
        ))
        announce(name.isEmpty ? tr("場所の名前を削除しました") : tr("場所の名前を保存しました"))
        Task { await sync(force: true) }
    }

    private func savePlaces(_ places: [NamedPlace]) {
        for place in places { store.database.putPlace(place) }
        announce(tr("場所を保存しました"))
        Task { await sync(force: true) }
    }

    private func addCorrection(_ kind: TimelineCorrectionKind, _ startedAt: Date, _ endedAt: Date) {
        store.database.putCorrection(TimelineCorrection(kind: kind, startedAt: startedAt, endedAt: endedAt))
        announce(tr("補正しました"))
        Task { await sync(force: true) }
    }

    private func removeCorrection(_ correction: TimelineCorrection) {
        store.database.deleteCorrection(id: correction.id)
        announce(tr("補正を取り消しました"))
        Task { await sync(force: true) }
    }

    private func resolveOwnership(replace: Bool) {
        guard let account = AuthStore.storedUserID() else { return }
        if replace {
            // As with deleting everything, the photos taken until now belong to the removed records.
            PhotoTimelineIndexer.excludePhotos(takenUpTo: Date())
            clearDevice()
            LifeEventSync.forgetDownloadPosition(account: account)
        }
        store.database.claim(account)
        Task { await sync(force: true) }
    }

    /// Removes everything this device holds: records, photo assignments and the derived stay index.
    private func clearDevice() {
        VideoClipBackup.shared.cancel()
        store.clearAll()
        PhotoTimelineIndexer.forgetAssignments()
        scannedLibraryRevision = nil
        PhotoBackup.clearRemoteCache()
        stayIndex.clear()
        TimelineExportWriter.removeFiles()
    }

    private func sync(force: Bool = false) async {
        guard KeychainToken.load() != nil else {
            if syncStatus != sessionExpiredStatus { syncStatus = "端末に保存済み" }
            return
        }
        // Location notifications can arrive every 10 seconds while moving.
        // Android and Web already limit backup attempts; keep iOS from issuing
        // a round-trip for every local sample as well. Five minutes is the
        // shared cadence; explicit actions still pass force.
        let now = DeviceTime.monotonicMs()
        if !force, let lastSyncAttemptAt, now - lastSyncAttemptAt < 5 * 60 * 1000 {
            return
        }
        guard !syncInFlight else {
            syncQueued = true
            syncQueuedForce = syncQueuedForce || force
            return
        }
        lastSyncAttemptAt = now
        let shouldPull = force || (lastPullAt.map { now - $0 >= 2 * 60 * 1000 } ?? true)
        syncInFlight = true
        syncStatus = "バックアップ中…"
        defer {
            syncInFlight = false
            // Refused places and corrections do not change the store's revision, and a sync can fail after marking them.
            refreshRejectedCount()
            if syncQueued {
                syncQueued = false
                let queuedForce = syncQueuedForce
                syncQueuedForce = false
                Task { await sync(force: queuedForce) }
            }
        }
        do {
            let storageFull: Bool
            switch try await BackupCoordinator.shared.synchronize(pull: shouldPull, database: store.database) {
            case .local:
                syncStatus = "端末に保存済み"
                return
            case .otherAccount:
                syncStatus = "別のアカウントの記録があります"
                ownershipConflict = true
                return
            case let .synced(full):
                storageFull = full
            }
            if shouldPull { lastPullAt = DeviceTime.monotonicMs() }
            await photoLibrary.waitUntilLoaded()
            let photoBackup = try await PhotoBackup.uploadPending(assets: photoLibrary.assets, database: store.database)
            refreshRejectedCount()
            syncStatus = storageFull || photoBackup.storageFull
                ? storageLimitStatus
                : photoBackup.pending
                    ? "写真バックアップ待ち"
                    : backedUpStatus
            // The clips follow their posters, on their own task.
            VideoClipBackup.shared.start()
            if photoBackup.more {
                Task {
                    do { try await Task.sleep(for: .seconds(65)) } catch { return }
                    await sync()
                }
            }
            // What did not fit is not backed up, so the time shown stays.
            if !storageFull && !photoBackup.storageFull {
                lastBackupAt = Date()
                UserDefaults.standard.set(lastBackupAt, forKey: "remo.last-backup-at")
            }
        } catch SyncError.unauthorized {
            // The session ended (expired, or signed out everywhere): say so
            // instead of looking offline, and offer to sign in again.
            syncStatus = sessionExpiredStatus
            status = tr("ログインの有効期限が切れました。設定からもう一度ログインしてください")
            auth.expireSession()
        } catch is CancellationError {
            syncStatus = "端末に保存済み"
        } catch let error as URLError where error.code == .cancelled {
            syncStatus = "端末に保存済み"
        } catch { syncStatus = "オフライン · 端末に保存済み" }
    }

    private func importLogs(_ result: Result<[URL], Error>) async {
        guard case let .success(urls) = result, let url = urls.first else {
            if case let .failure(error) = result { status = error.localizedDescription }
            return
        }
        status = tr("JSONを読み込み中…")
        let hasSecurityScope = url.startAccessingSecurityScopedResource()
        defer { if hasSecurityScope { url.stopAccessingSecurityScopedResource() } }
        do {
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               size > TimelineImport.maximumFileBytes {
                throw TimelineImportError.fileTooLarge
            }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard data.count <= TimelineImport.maximumFileBytes else { throw TimelineImportError.fileTooLarge }
            let imported = try await Task.detached(priority: .userInitiated) { try TimelineImport.decodeDocument(data: data) }.value
            store.importAll(imported.entries)
            store.database.importPlaces(imported.places)
            store.database.importCorrections(imported.corrections)
            if let latest = imported.entries.max(by: { $0.startedAt < $1.startedAt }) {
                selectedDate = Calendar.current.startOfDay(for: latest.startedAt)
            }
            // Before the backup, which can take a while and has messages of its own.
            status = tr("{0}件の記録を読み込みました", imported.entries.count)
            await sync(force: true)
        } catch {
            status = (error as? TimelineImportError)?.localizedDescription ?? tr("インポートに失敗しました")
        }
    }
    private func requestPhotoAccess() { if photoLibrary.status == .notDetermined { photoLibrary.requestAccess() } else { openAppSettings() } }
    private func indexPhotos(syncAfter: Bool = true) async {
        guard photoLibrary.hasAccess else { return }
        // Its revision is what the scan is recorded for.
        await photoLibrary.waitUntilLoaded()
        // A change during a scan is not lost: one rerun follows it.
        guard !photoIndexer.isIndexing else { photoIndexQueued = true; return }
        photoIndexQueued = false
        // Scanning an unchanged library again on every foreground is wasted work.
        let revision = photoLibrary.revision
        guard scannedLibraryRevision != revision else { return }
        let database = store.database
        let photoRecords = database.photoEntries()
        let deletions = PhotoTimelineIndexer.deletionGeneration
        let result = await photoIndexer.indexAll(existingEventIDs: Set(photoRecords.map(\.id)))
        // Everything was deleted while the scan ran: what it found belongs to
        // the removed records, so nothing is written and the library is scanned again.
        guard deletions == PhotoTimelineIndexer.deletionGeneration else {
            photoIndexQueued = false
            await indexPhotos(syncAfter: false)
            return
        }
        store.upsertScanned(inheritPhotoCorrections(result.entries, inheritedFrom: result.inheritedCorrections, current: photoRecords))
        let present = Set(database.photoEntries().map(\.id))
        store.deleteAll(result.staleEventIDs.intersection(present))
        // A cancelled scan, and one that held deletions back for a second look, has to run again.
        if !Task.isCancelled, !PhotoTimelineIndexer.hasDeferredDeletions { scannedLibraryRevision = revision }
        if photoIndexQueued {
            photoIndexQueued = false
            await indexPhotos(syncAfter: false)
        }
        if syncAfter && !result.entries.isEmpty { await sync() }
    }

    /// Writes the export a day at a time, so a year of records is never held in memory.
    private func exportLogs(from startDate: Date, through endDate: Date) {
        let range = dayRange(startDate, endDate)
        let database = store.database
        let includesSleep = sleepAccess.requested
        status = tr("JSONを書き出し中…")
        Task {
            do {
                // nil without the access: the export then has no sleep at all, rather than an empty list.
                let sleep = includesSleep ? await SleepData.sessions(endingIn: range.from..<range.to) : nil
                let url = try await Task.detached(priority: .userInitiated) {
                    try TimelineExportWriter.write(database: database, from: range.from, to: range.to, sleep: sleep)
                }.value
                exportFile = ExportFile(url: url)
                status = nil
            } catch {
                status = tr("エクスポートに失敗しました")
            }
        }
    }
    private func deleteAccount() async {
        let password = accountDeletionPassword
        accountDeletionPassword = ""
        guard !password.isEmpty else { status = tr("パスワードを入力してください"); return }
        status = tr("アカウントを削除中…")
        if let error = await auth.deleteAccount(password: password) {
            status = error
            return
        }
        lastBackupAt = nil
        UserDefaults.standard.removeObject(forKey: "remo.last-backup-at")
        status = tr("アカウントとクラウドのバックアップを削除しました。この端末の記録は残っています")
    }

    private func deleteAllData() async {
        // Without an account, or with another account's records, only this device is cleared.
        let cloud = signedIn && !ownershipConflict
        do {
            try await BackupCoordinator.shared.whileStopped {
                if cloud { try await LifeEventSync.deleteAll() }
                await MainActor.run {
                    // Otherwise the next library scan would bring the deleted photos back.
                    PhotoTimelineIndexer.excludePhotos(takenUpTo: Date())
                    clearDevice()
                }
            }
            if automaticCapture.isEnabled { automaticCapture.toggle() }
            status = tr("すべての記録を削除し、位置情報の記録を停止しました")
        } catch SyncError.unauthorized {
            syncStatus = sessionExpiredStatus
            status = tr("ログインの有効期限が切れたため削除できませんでした。もう一度ログインしてからお試しください")
            auth.expireSession()
        } catch { status = tr("クラウドに接続できないため削除できませんでした") }
    }
}

/// Shown on the first launch, before the system asks for location, motion and
/// photo access: those prompts say nothing about what the app does with them.
private struct IntroView: View {
    let onStart: () -> Void
    let onLater: () -> Void

    var body: some View {
        ViewThatFits(in: .vertical) {
            VStack(alignment: .leading, spacing: 20) {
                Spacer()
                explanation
                Spacer()
                actions
            }
            .padding(24)
            // At large text sizes the explanation scrolls and the two buttons stay in reach.
            VStack(spacing: 0) {
                ScrollView { explanation.padding(24) }
                actions.padding(.horizontal, 24).padding(.vertical, 16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RemoStyle.background)
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(tr("毎日を、静かに。\n自分のために。")).font(RemoFont.display).foregroundStyle(RemoStyle.ink)
                .accessibilityAddTraits(.isHeader)
            Text(tr("Remoは位置と写真を1日の地図にまとめます。はじめに、次の許可を確認します。"))
                .font(RemoFont.bodyLarge).foregroundStyle(RemoStyle.inkSecondary)
            VStack(alignment: .leading, spacing: 16) {
                introRow("location.fill", tr("位置情報"), tr("移動中は10秒、静止中は5分ごとに現在地を記録します。アプリを閉じている間も記録するには、あとで「常に許可」を選んでください。"))
                introRow("figure.walk", tr("モーションとフィットネス"), tr("静止しているかどうかを判定し、バッテリー消費を抑えるために使います。"))
                introRow("photo.on.rectangle", tr("写真"), tr("撮影日時と位置をタイムラインに表示します。元の写真は端末から出ません（ログイン中は縮小画像をバックアップします）。"))
            }
            Text(tr("記録は端末に保存され、ログインしたときだけバックアップされます。記録は設定からいつでも停止できます。"))
                .font(RemoFont.bodySmall).foregroundStyle(RemoStyle.inkTertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var actions: some View {
        VStack(spacing: 20) {
            Button(action: onStart) {
                Text(tr("記録を始める")).font(RemoFont.labelLarge).frame(maxWidth: .infinity).frame(minHeight: 48)
            }
            .background(RemoStyle.green, in: Capsule())
            .foregroundStyle(RemoStyle.onGreen)
            Button(action: onLater) {
                Text(tr("あとで")).font(RemoFont.labelLarge).frame(maxWidth: .infinity).frame(minHeight: 44)
            }
            .foregroundStyle(RemoStyle.green)
        }
    }

    private func introRow(_ systemName: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemName).font(.system(size: 18)).foregroundStyle(RemoStyle.green).frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(RemoFont.titleSmall).foregroundStyle(RemoStyle.ink)
                Text(text).font(RemoFont.bodySmall).foregroundStyle(RemoStyle.inkSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Writes a Remo JSON document for a range of days into a temporary file.
enum TimelineExportWriter {
    private static let filePrefix = "remo-timeline-"

    /// Removes earlier exports: each holds a plain copy of the records it was
    /// made from. The latest one stays while an app it was shared with reads it.
    static func removeFiles() {
        let directory = FileManager.default.temporaryDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(filePrefix) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    static func write(database: LogDatabase, from: Date, to: Date, sleep: [SleepSession]? = nil, calendar: Calendar = .current) throws -> URL {
        let dayFormatter = DateFormatter()
        dayFormatter.calendar = calendar
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.dateFormat = "yyyy-MM-dd"
        let fromKey = dayFormatter.string(from: from)
        let toKey = dayFormatter.string(from: calendar.date(byAdding: .day, value: -1, to: to) ?? from)
        removeFiles()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(filePrefix)\(fromKey)-\(toKey).json")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let encoder = JSONEncoder()
        // With milliseconds, like the web app: a correction covers exact times,
        // and a record rounded down would fall out of its range.
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            let milliseconds = date.millisecondsSince1970
            let fraction = ((milliseconds % 1000) + 1000) % 1000
            let seconds = Date(timeIntervalSince1970: Double((milliseconds - fraction) / 1000)).formatted(.iso8601)
            try container.encode(seconds.dropLast() + String(format: ".%03dZ", fraction))
        }
        encoder.outputFormatting = [.sortedKeys]
        func put(_ text: String) throws { try handle.write(contentsOf: Data(text.utf8)) }

        try put("{\n  \"schemaVersion\": 1,\n  \"exportedAt\": ")
        try handle.write(contentsOf: try encoder.encode(Date()))
        try put(",\n  \"range\": ")
        try handle.write(contentsOf: try encoder.encode(ExportRange(from: fromKey, to: toKey)))
        try put(",\n  \"events\": [")
        var summary = ExportSummary(eventCount: 0, photoRecordCount: 0, photoCount: 0)
        var day = from
        while day < to {
            let next = calendar.date(byAdding: .day, value: 1, to: day) ?? to
            for entry in database.entries(from: day, to: min(next, to)) {
                try put(summary.eventCount == 0 ? "\n    " : ",\n    ")
                try handle.write(contentsOf: try encoder.encode(entry))
                summary.eventCount += 1
                if entry.source == .photo {
                    summary.photoRecordCount += 1
                    summary.photoCount += entry.photoCount
                }
            }
            day = next
        }
        try put("\n  ],\n  \"summary\": ")
        try handle.write(contentsOf: try encoder.encode(summary))
        if let sleep {
            // Read from HealthKit for this export and listed under the day each one ended on; importers ignore it.
            try put(",\n  \"sleep\": ")
            try handle.write(contentsOf: try encoder.encode(sleep))
        }
        // Corrections and names laid over the records in this range.
        try put(",\n  \"places\": ")
        try handle.write(contentsOf: try encoder.encode(database.places().filter { !$0.deleted }.map(ExportPlace.init)))
        try put(",\n  \"corrections\": ")
        try handle.write(contentsOf: try encoder.encode(database.corrections(from: from, to: to).filter { !$0.deleted }.map(ExportCorrection.init)))
        try put("\n}\n")
        return url
    }
}

private struct ExportPlace: Encodable {
    let id: String
    let name: String
    let latitude: Double
    let longitude: Double
    let radiusMeters: Double?
    let anchors: [PlaceAnchor]?
    let mergedInto: String?
    let updatedAt: Int64
    let deleted: Bool

    init(_ place: NamedPlace) {
        id = place.id
        name = place.name
        latitude = place.latitude
        longitude = place.longitude
        radiusMeters = place.radiusMeters
        anchors = place.anchors
        mergedInto = place.mergedInto
        updatedAt = Int64((place.updatedAt.timeIntervalSince1970 * 1000).rounded())
        deleted = place.deleted
    }
}

private struct ExportCorrection: Encodable {
    let id: String
    let kind: String
    let startedAt: Int64
    let endedAt: Int64
    let createdAt: Int64
    let source: String
    let deleted: Bool

    init(_ correction: TimelineCorrection) {
        id = correction.id
        kind = correction.kind.rawValue
        startedAt = Int64((correction.startedAt.timeIntervalSince1970 * 1000).rounded())
        endedAt = Int64((correction.endedAt.timeIntervalSince1970 * 1000).rounded())
        createdAt = correction.createdAt
        source = correction.source.rawValue
        deleted = correction.deleted
    }
}

private struct ExportFile: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

private enum TimelineImportError: LocalizedError {
    case invalidDocument
    case unsupportedVersion
    case noReadableEvents
    case fileTooLarge
    case tooManyEvents

    var errorDescription: String? {
        switch self {
        case .invalidDocument: return tr("RemoのJSONファイルではありません")
        case .unsupportedVersion: return tr("RemoのJSONバージョンが対応していません")
        case .noReadableEvents: return tr("読み込めるタイムライン記録がありません")
        case .fileTooLarge: return tr("JSONファイルが大きすぎます（上限25 MiB）")
        case .tooManyEvents: return tr("JSON内の記録が多すぎます（上限200,000件）")
        }
    }
}

/// What an exported document holds. Importers that only want records can keep
/// using `decode(data:)`; the app also takes the places and corrections.
struct TimelineImportResult {
    let entries: [LogEntry]
    let places: [NamedPlace]
    let corrections: [TimelineCorrection]
}

enum TimelineImport {
    static let maximumFileBytes = 25 * 1024 * 1024
    static let maximumEvents = 200_000
    private static let fractionalISO8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let ISO8601 = ISO8601DateFormatter()
    /// Imported times outside this range (1900-2100) are rejected: a value
    /// outside Int64's range would otherwise trap when exported to milliseconds.
    private static let minimumTimestamp: TimeInterval = -2_208_988_800
    private static let maximumTimestamp: TimeInterval = 4_102_444_800

    private static func int64(_ value: Any?) -> Int64? {
        guard let double = number(value)?.doubleValue, double.isFinite,
              double >= Double(Int64.min), double <= Double(Int64.max) else { return nil }
        return Int64(double.rounded())
    }

    static func decode(data: Data, importedAt: Date = Date()) throws -> [LogEntry] {
        try decodeDocument(data: data, importedAt: importedAt).entries
    }

    static func decodeDocument(data: Data, importedAt: Date = Date()) throws -> TimelineImportResult {
        guard let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TimelineImportError.invalidDocument
        }
        guard (document["schemaVersion"] as? NSNumber)?.intValue == 1 else {
            throw TimelineImportError.unsupportedVersion
        }
        guard let rawEvents = document["events"] as? [[String: Any]] else {
            throw TimelineImportError.invalidDocument
        }
        guard rawEvents.count <= maximumEvents else { throw TimelineImportError.tooManyEvents }

        let events = rawEvents.compactMap { decodeEvent($0, importedAt: importedAt) }
        if events.isEmpty && !rawEvents.isEmpty { throw TimelineImportError.noReadableEvents }
        let places = (document["places"] as? [[String: Any]] ?? []).compactMap(decodePlace)
        let corrections = (document["corrections"] as? [[String: Any]] ?? []).compactMap(decodeCorrection)
        return TimelineImportResult(entries: events.sorted { $0.startedAt > $1.startedAt }, places: places, corrections: corrections)
    }

    static func decodeEvent(_ raw: [String: Any], importedAt: Date) -> LogEntry? {
        // The API's id limit. Truncating instead could merge two records.
        guard let id = (raw["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty, id.count <= 120 else { return nil }
        guard let startedAt = date(raw["startedAt"]) else { return nil }
        let source = EventSource(rawValue: raw["source"] as? String ?? "") ?? .location
        let coordinate = coordinates(raw["latitude"], raw["longitude"])
        let originalCoordinate = coordinates(raw["originalLatitude"], raw["originalLongitude"])
        let mediaType = MediaType(rawValue: raw["mediaType"] as? String ?? "")
        let photoCount = max(0, number(raw["photoCount"])?.intValue ?? 0)
        let accuracy: Double? = {
            guard let value = number(raw["accuracyMeters"])?.doubleValue,
                  value.isFinite, (0...1_000_000).contains(value) else { return nil }
            return value
        }()
        return LogEntry(
            id: id,
            startedAt: startedAt,
            latitude: coordinate?.latitude,
            longitude: coordinate?.longitude,
            originalLatitude: originalCoordinate?.latitude,
            originalLongitude: originalCoordinate?.longitude,
            locationSource: PhotoLocationSource(rawValue: raw["locationSource"] as? String ?? ""),
            photoLocationAutoPlacementDisabled: raw["photoLocationAutoPlacementDisabled"] as? Bool ?? false,
            accuracyMeters: accuracy,
            mediaType: mediaType,
            photoCount: photoCount,
            source: source,
            updatedAt: importedAt,
            deviceStartedAt: date(raw["deviceStartedAt"]),
        )
    }

    private static func decodePlace(_ raw: [String: Any]) -> NamedPlace? {
        guard let id = (raw["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty, id.count <= 120,
              let coordinate = coordinates(raw["latitude"], raw["longitude"]) else { return nil }
        let anchors = (raw["anchors"] as? [[String: Any]] ?? []).compactMap { anchor -> PlaceAnchor? in
            guard let latitude = number(anchor["latitude"])?.doubleValue,
                  let longitude = number(anchor["longitude"])?.doubleValue,
                  hasUsableCoordinates(latitude, longitude) else { return nil }
            let radius = number(anchor["radiusMeters"])?.doubleValue ?? defaultPlaceRadiusMeters
            return PlaceAnchor(latitude: latitude, longitude: longitude, radiusMeters: normalizedPlaceRadius(radius))
        }
        let radius = (number(raw["radiusMeters"])?.doubleValue).map(normalizedPlaceRadius)
        return NamedPlace(
            id: id,
            name: String((raw["name"] as? String ?? "").prefix(80)),
            latitude: coordinate.latitude,
            longitude: coordinate.longitude,
            radiusMeters: radius,
            anchors: anchors.isEmpty && raw["anchors"] == nil ? nil : Array(anchors.prefix(maxPlaceAnchors)),
            mergedInto: raw["mergedInto"] as? String,
            updatedAt: date(raw["updatedAt"]) ?? Date(),
            deleted: raw["deleted"] as? Bool ?? false,
        )
    }

    private static func decodeCorrection(_ raw: [String: Any]) -> TimelineCorrection? {
        guard let id = (raw["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty, id.count <= 120,
              let kind = TimelineCorrectionKind(rawValue: raw["kind"] as? String ?? ""),
              let startedAt = date(raw["startedAt"]), let endedAt = date(raw["endedAt"]), endedAt >= startedAt else { return nil }
        return TimelineCorrection(
            id: id,
            kind: kind,
            startedAt: startedAt,
            // A correction covers at most a day, like the API and the other apps.
            endedAt: min(endedAt, startedAt.addingTimeInterval(maxCorrectionSpan)),
            createdAt: int64(raw["createdAt"]) ?? TimelineCorrection.now,
            source: TimelineCorrectionSource(rawValue: raw["source"] as? String ?? "") ?? .app,
            deleted: raw["deleted"] as? Bool ?? false,
        )
    }

    private static func date(_ value: Any?) -> Date? {
        let parsed: Date?
        if let text = value as? String {
            parsed = fractionalISO8601.date(from: text) ?? ISO8601.date(from: text)
        } else if let numeric = number(value)?.doubleValue, numeric.isFinite {
            parsed = Date(timeIntervalSince1970: abs(numeric) < 10_000_000_000 ? numeric : numeric / 1_000)
        } else {
            parsed = nil
        }
        guard let parsed, parsed.timeIntervalSince1970 >= minimumTimestamp,
              parsed.timeIntervalSince1970 <= maximumTimestamp else { return nil }
        return parsed
    }

    private static func coordinates(_ latitude: Any?, _ longitude: Any?) -> CLLocationCoordinate2D? {
        guard let latitude = number(latitude)?.doubleValue, let longitude = number(longitude)?.doubleValue,
              hasUsableCoordinates(latitude, longitude) else { return nil }
        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    private static func number(_ value: Any?) -> NSNumber? { value as? NSNumber }
}

struct ExportRange: Encodable {
    let from: String
    let to: String
}

struct ExportSummary: Encodable {
    var eventCount: Int
    var photoRecordCount: Int
    var photoCount: Int
}

private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
