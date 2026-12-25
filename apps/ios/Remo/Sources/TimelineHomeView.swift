import CoreLocation
import Photos
import SwiftUI

/// Collapsed sheet: handle + day header + summary chips. Large text makes it taller.
private let sheetPeekContentHeight: CGFloat = 124
/// Height of the controls stacked over the top of the map.
private let mapTopInset: CGFloat = 112

/// Which map the home screen shows: one day's timeline or every place ever stayed at.
enum HomeMode { case day, all }
/// Unassigned photos taken within this gap of each other share one timeline row.
private let photoGroupGap: TimeInterval = 30 * 60

struct PhotoSelection: Identifiable {
    let entries: [LogEntry]
    var id: String { entries.map(\.id).joined(separator: "|") }
}

/// A place whose revisits are shown, with its already resolved label if any.
/// `visits` is set when the place comes from the all-places map, so the sheet
/// shows exactly the visits grouped into that place, within its `period`.
struct PlaceHistoryTarget: Identifiable {
    let coordinate: CLLocationCoordinate2D
    let label: StayPlaceLabel?
    var visits: [StaySummary]?
    var period = PlacePeriod.all
    var id: String { "\(coordinate.latitude),\(coordinate.longitude)" }
}

/// The home screen: the day's map with a persistent bottom sheet, like
/// Android's `TimelineHome` (BottomSheetScaffold).
struct TimelineHomeView: View {
    @Binding var date: Date
    let logs: [LogEntry]
    /// The day `logs` belong to; it trails `date` while a day is being read.
    let logsDate: Date?
    /// Changes whenever `logs` is replaced.
    let logsRevision: Int
    /// Changes whenever stored records do, on any day.
    let recordsRevision: Int
    /// Changes when the system clock or time zone does: every day and time on screen is formatted again.
    let timeRevision: Int
    /// The library organized once per change; rows and markers look up their photo here.
    let assetIndex: PhotoAssetIndex<PHAsset>
    /// Sleep that ended on `date`, read from HealthKit.
    let sleep: [SleepSession]
    /// Bedtimes and wake-ups on `date`, including tonight's bedtime.
    let sleepMoments: [SleepMoment]
    let isCapturing: Bool
    /// Recording continues offline; this only changes what the pill says.
    let isOnline: Bool
    let canLocate: Bool
    let onEditPhoto: (LogEntry) -> Void
    let onOpenSettings: () -> Void
    /// Names the place at a coordinate; an empty name removes it.
    let onRenamePlace: (CLLocationCoordinate2D, String) -> Void
    /// Corrections laid over this device's records.
    let corrections: [TimelineCorrection]
    let onAddCorrection: (TimelineCorrectionKind, Date, Date) -> Void
    let onRemoveCorrection: (TimelineCorrection) -> Void
    let onSavePlaces: ([NamedPlace]) -> Void
    @ObservedObject var stayIndex: StayIndexStore
    @ObservedObject private var namedPlaces = NamedPlaces.shared

    @State private var snapshot = TimelineRenderSnapshot(logs: [])
    @State private var snapshotRevision = 0
    @State private var loadedDate: Date?
    @State private var focus: TimelineMapFocus?
    @State private var cameraRequest: MapCameraRequest?
    /// How far the day's replay has played, from 0 to 1; nil when not replaying.
    @State private var replayProgress: Double?
    @State private var replayPlaying = false
    /// A larger thumbnail of the photo the replay just passed, by cluster id.
    @State private var replayPhotoImage: (id: String, image: UIImage)?
    @State private var expanded = false
    @State private var dragOffset: CGFloat = 0
    /// The measured height of what the collapsed sheet shows.
    @State private var sheetHeaderHeight: CGFloat = 0
    @State private var photoSelection: PhotoSelection?
    @State private var pendingEdit: LogEntry?
    @State private var placesExpanded = false
    @State private var historyTarget: PlaceHistoryTarget?
    /// The unnamed stay being named from its row.
    @State private var namingCoordinate: CLLocationCoordinate2D?
    @State private var draftPlaceName = ""
    @StateObject private var placeResolver = StayPlaceLabelResolver()
    @State private var mode = HomeMode.day
    @State private var period = PlacePeriod.all
    @State private var places: [AllTimeStayPlace]?
    @State private var periodStays: [StaySummary]?
    @State private var selectedPlaceID: String?
    @State private var allPlaceLabels: [String: StayPlaceLabel] = [:]
    @State private var allPlacesCamera = AllPlacesCamera()
    /// Bumped when the network returns so lazily resolved rows retry.
    @State private var labelRevision = 0
    /// Bumped when the corrections or named places change, so rebuilding the
    /// timeline does not depend on a signature built from every record.
    @State private var adjustmentsRevision = 0

    private var loaded: Bool { loadedDate == date }

    /// Everything a rebuild depends on, as cheap values.
    private struct SnapshotKey: Equatable {
        let date: Date
        let logsDate: Date?
        let logsRevision: Int
        let adjustmentsRevision: Int
    }

    var body: some View {
        GeometryReader { proxy in
            let safeTop = proxy.safeAreaInsets.top
            let safeBottom = proxy.safeAreaInsets.bottom
            let fullHeight = proxy.size.height + safeTop + safeBottom
            let peekHeight = max(sheetPeekContentHeight, sheetHeaderHeight) + safeBottom
            // Cap the open sheet so the focused stay or route stays visible above it.
            let maxHeight = max(peekHeight, fullHeight * 0.62)
            let restingHeight = expanded ? maxHeight : peekHeight
            let sheetHeight = min(maxHeight, max(peekHeight, restingHeight - dragOffset))

            ZStack(alignment: .bottom) {
                let insets = UIEdgeInsets(top: safeTop + mapTopInset, left: 0, bottom: expanded ? maxHeight + 20 : peekHeight, right: 0)
                if mode == .all {
                    AllPlacesMapView(
                        places: places,
                        selectedPlaceID: selectedPlaceID,
                        camera: allPlacesCamera,
                        insets: insets,
                        cameraRequest: cameraRequest,
                        showsUserLocation: canLocate,
                        onSelectPlace: selectPlace,
                    )
                    .ignoresSafeArea()
                } else {
                    TimelineMapView(
                        snapshot: snapshot,
                        snapshotRevision: snapshotRevision,
                        loaded: loaded,
                        viewKey: date,
                        assetIndex: assetIndex,
                        stayLabels: placeResolver.labels,
                        focus: focus,
                        insets: insets,
                        cameraRequest: cameraRequest,
                        showsUserLocation: canLocate,
                        replayProgress: replayProgress,
                        onSelectPhotos: { photoSelection = PhotoSelection(entries: $0) },
                    )
                    .ignoresSafeArea()
                }

                mapControls
                    .padding(.top, safeTop + 12)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .ignoresSafeArea()

                sheet(height: sheetHeight, peekHeight: peekHeight, maxHeight: maxHeight, safeBottom: safeBottom)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .ignoresSafeArea(edges: .bottom)

                if mode == .day, let replayProgress, let replay = snapshot.replay {
                    VStack(spacing: 8) {
                        // What the replay calls out as it goes: the photos it just passed and the stay it is in.
                        ReplayPop(id: replayPhoto?.id) {
                            if let cluster = replayPhoto {
                                ReplayPhotoPop(cluster: cluster, image: replayPhotoImage?.id == cluster.id ? replayPhotoImage?.image : nil) {
                                    replayPlaying = false
                                    photoSelection = PhotoSelection(entries: cluster.entries)
                                }
                            }
                        }
                        ReplayPop(id: replaySleep.map { "\($0.wake):\($0.time.timeIntervalSince1970)" }) {
                            if let moment = replaySleep { ReplaySleepPop(moment: moment) }
                        }
                        ReplayPop(id: replayStay?.id) {
                            if let stay = replayStay { ReplayStayPop(stay: stay, label: placeResolver.labels[stay.id]) }
                        }
                        ReplayBar(
                            time: replay.time(at: replayProgress),
                            progress: Binding(get: { replayProgress }, set: { replayPlaying = false; self.replayProgress = $0 }),
                            playing: $replayPlaying,
                            onClose: stopReplay,
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, sheetHeight + 12)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .ignoresSafeArea(edges: .bottom)
                }
            }
        }
        .task(id: replayPhoto?.id) {
            // The marker's thumbnail is too small for the pop, so a larger one is loaded for it.
            guard let cluster = replayPhoto, let first = cluster.entries.first else { return }
            let image: UIImage? = if let asset = assetIndex.nearest(to: first) {
                await PhotoLibraryStore.thumbnail(for: asset, size: CGSize(width: 480, height: 480))
            } else {
                await PhotoBackup.remoteThumbnail(eventID: first.id)
            }
            if let image, !Task.isCancelled { replayPhotoImage = (cluster.id, image) }
        }
        .task(id: replayPlaying) {
            guard replayPlaying else { return }
            if (replayProgress ?? 0) >= 1 { replayProgress = 0 }
            var last = ContinuousClock.now
            while !Task.isCancelled, replayPlaying, let progress = replayProgress, progress < 1 {
                try? await Task.sleep(for: .milliseconds(16))
                let now = ContinuousClock.now
                let elapsed = (now - last) / .seconds(1)
                last = now
                replayProgress = min(1, progress + elapsed / replayPlaybackDuration)
            }
            if replayProgress != nil { replayPlaying = false }
        }
        // Picking an activity in the sheet hands the map back to that activity.
        .onChange(of: focus) { _, focus in if focus != nil { stopReplay() } }
        .onChange(of: snapshotRevision) { _, _ in if snapshot.replay == nil { stopReplay() } }
        .task(id: SnapshotKey(date: date, logsDate: logsDate, logsRevision: logsRevision, adjustmentsRevision: adjustmentsRevision)) {
            // The records of the previous day are still shown while the new day is read.
            guard logsDate == date else { return }
            let requestedDate = date
            let logs = logs
            let corrections = corrections
            let places = namedPlaces.places
            let next = await Task.detached(priority: .userInitiated) {
                TimelineRenderSnapshot(logs: logs, corrections: corrections, places: places)
            }.value
            guard !Task.isCancelled, requestedDate == date else { return }
            snapshot = next
            snapshotRevision += 1
            loadedDate = requestedDate
            await placeResolver.resolve(next.stayPlaces)
        }
        .onChange(of: date) { _, _ in
            focus = nil
            stopReplay()
        }
        // A correction changes the day's stays and route.
        .onChange(of: corrections) { _, _ in
            adjustmentsRevision += 1
        }
        // A renamed place shows its new name everywhere at once.
        .onChange(of: namedPlaces.places) { _, _ in
            adjustmentsRevision += 1
            allPlaceLabels = [:]
            Task { await placeResolver.resolve(snapshot.stayPlaces) }
        }
        // Place names need the network. Retry the ones that failed offline as
        // soon as it is back, instead of waiting for the next day to be opened.
        .onReceive(NotificationCenter.default.publisher(for: .remoConnectivityRestored)) { _ in
            StayPlaceLabelResolver.invalidateFailures()
            allPlaceLabels = [:]
            labelRevision += 1
            Task { await placeResolver.resolve(snapshot.stayPlaces) }
        }
        // A camera request belongs to the map it was made on.
        .onChange(of: mode) { _, _ in
            cameraRequest = nil
            stopReplay()
        }
        .task(id: "\(stayIndex.revision)@\(period.rawValue)@\(adjustmentsRevision)") {
            guard let stays = stayIndex.stays else { return }
            let period = period
            let namedPlaces = namedPlaces.places
            let (filtered, grouped) = await Task.detached(priority: .userInitiated) {
                let filtered = stays.filter { period.includes($0) }
                return (filtered, buildAllTimeStayPlaces(filtered, namedPlaces: namedPlaces))
            }.value
            guard !Task.isCancelled else { return }
            periodStays = filtered
            places = grouped
        }
        .sheet(item: $photoSelection, onDismiss: {
            if let pendingEdit { onEditPhoto(pendingEdit) }
            pendingEdit = nil
        }) { selection in
            PhotoListSheet(entries: selection.entries, assetIndex: assetIndex, onClose: { photoSelection = nil }) { entry in
                pendingEdit = entry
                photoSelection = nil
            }
        }
        .sheet(item: $historyTarget) { target in
            PlaceHistorySheet(stays: stayIndex.stays, staysRevision: stayIndex.revision, target: target, onClose: { historyTarget = nil }, onRename: { onRenamePlace(target.coordinate, $0) }, onSavePlaces: onSavePlaces) { day in
                historyTarget = nil
                mode = .day
                date = day
            }
            .id(timeRevision)
        }
        .placeNameAlert(
            isPresented: Binding(get: { namingCoordinate != nil }, set: { if !$0 { namingCoordinate = nil } }),
            named: nil,
            draft: $draftPlaceName,
        ) { [namingCoordinate] name in
            if let namingCoordinate { onRenamePlace(namingCoordinate, name) }
        }
    }

    /// The photo the replay passed within the last moment of playback.
    private var replayPhoto: PhotoCluster? {
        guard mode == .day, let replayProgress, let replay = snapshot.replay else { return nil }
        let clusters = snapshot.photoClusters.filter { !$0.entries.isEmpty }
        return replay.recentlyReached(clusters.map { $0.entries[0].startedAt }, progress: replayProgress, window: replayPhotoPopDuration).map { clusters[$0] }
    }

    /// The bedtime or wake-up the replay passed within the last moment of playback.
    private var replaySleep: SleepMoment? {
        guard mode == .day, let replayProgress, let replay = snapshot.replay else { return nil }
        return replay.recentlyReached(sleepMoments.map(\.time), progress: replayProgress, window: replayPhotoPopDuration).map { sleepMoments[$0] }
    }

    /// The stay the replay is in.
    private var replayStay: StayCluster? {
        guard mode == .day, let replayProgress, let replay = snapshot.replay else { return nil }
        let time = replay.time(at: replayProgress)
        return snapshot.analysis.stayClusters.first { $0.startedAt <= time && time <= $0.endedAt }
    }

    private func startReplay() {
        focus = nil
        replayProgress = 0
        replayPlaying = true
        cameraRequest = MapCameraRequest(kind: .fitDay)
    }

    private func stopReplay() {
        replayPlaying = false
        replayProgress = nil
    }

    private func selectPlace(_ place: AllTimeStayPlace) {
        selectedPlaceID = place.id
        historyTarget = PlaceHistoryTarget(coordinate: place.coordinate, label: allPlaceLabels[place.id], visits: place.visits, period: period)
    }

    private var mapControls: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    MapControlButton(systemName: "gearshape", label: "設定", action: onOpenSettings)
                    RecordingPill(recording: isCapturing, online: isOnline, action: onOpenSettings)
                }
                ModeToggle(mode: $mode)
            }
            Spacer(minLength: 0)
            if canLocate {
                MapControlButton(systemName: "scope", label: "現在地を表示") { cameraRequest = MapCameraRequest(kind: .currentLocation) }
            }
            if mode == .all {
                MapControlButton(systemName: "arrow.up.left.and.arrow.down.right", label: "すべての滞在場所を表示", enabled: !(places ?? []).isEmpty) {
                    cameraRequest = MapCameraRequest(kind: .fitDay)
                }
            } else {
                MapControlButton(systemName: "play.fill", label: "この日をリプレイ", enabled: snapshot.replay != nil && replayProgress == nil, action: startReplay)
                MapControlButton(systemName: "arrow.up.left.and.arrow.down.right", label: "この日の記録全体を表示", enabled: !snapshot.mapCoordinates.isEmpty) {
                    cameraRequest = MapCameraRequest(kind: .fitDay)
                }
            }
        }
        // The controls lie over the map, so they stop growing before they cover it.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private func sheet(height: CGFloat, peekHeight: CGFloat, maxHeight: CGFloat, safeBottom: CGFloat) -> some View {
        let drag = DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { value in dragOffset = -value.translation.height }
            .onEnded { value in
                let projected = (expanded ? maxHeight : peekHeight) - value.predictedEndTranslation.height
                withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                    expanded = projected > (peekHeight + maxHeight) / 2
                    dragOffset = 0
                }
            }
        return VStack(spacing: 0) {
            VStack(spacing: 0) {
                SheetHandle()
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { expanded.toggle() } }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel(expanded ? "シートを閉じる" : "シートを開く")
                if mode == .all {
                    AllPlacesHeader(period: $period)
                    AllPlacesSummaryRow(places: places, stays: periodStays, progress: stayIndex.progress)
                } else {
                    DayHeader(date: $date).id(timeRevision)
                    DaySummaryRow(summary: DaySummary(snapshot: snapshot, sleep: sleep), loaded: loaded)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            // Any larger, the header would leave no room for the list below it.
            .dynamicTypeSize(...DynamicTypeSize.accessibility3)
            .background(RemoStyle.surface)
            .background(GeometryReader { proxy in
                Color.clear
                    .onAppear { sheetHeaderHeight = proxy.size.height }
                    .onChange(of: proxy.size.height) { _, height in sheetHeaderHeight = height }
            })
            .gesture(drag)

            if mode == .all {
                AllPlacesList(
                    places: places ?? [],
                    selectedPlaceID: selectedPlaceID,
                    labels: $allPlaceLabels,
                    labelRevision: labelRevision,
                    expanded: expanded,
                    bottomPadding: safeBottom + 24,
                    onSelect: { place in
                        selectPlace(place)
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { expanded = false }
                    },
                )
                .id(timeRevision)
                .gesture(drag, including: expanded ? .subviews : .all)
            } else {
            TimelineSheetList(
                date: $date,
                recordsRevision: recordsRevision,
                // Collapsed, the top of the list still shows behind the home indicator.
                showsWeek: height > peekHeight + 1,
                snapshot: snapshot,
                loaded: loaded,
                assetIndex: assetIndex,
                sleep: sleep,
                isCapturing: isCapturing,
                labels: placeResolver.labels,
                selectedActivityID: focus?.activityID,
                expanded: expanded,
                placesExpanded: $placesExpanded,
                bottomPadding: safeBottom + 24,
                corrections: corrections,
                onAddCorrection: onAddCorrection,
                onRemoveCorrection: onRemoveCorrection,
                onFocus: { activity in
                    focus = focus?.activityID == activity.id ? nil : TimelineMapFocus(activity: activity)
                },
                onSelectPhotos: { photoSelection = PhotoSelection(entries: $0) },
                onNamePlace: { coordinate, suggestion in
                    draftPlaceName = suggestion ?? ""
                    namingCoordinate = coordinate
                },
                onOpenHistory: { historyTarget = $0 },
            )
            .id(timeRevision)
            // Collapsed, the whole sheet drags; open, the list scrolls instead.
            .gesture(drag, including: expanded ? .subviews : .all)
            }
        }
        .frame(height: height, alignment: .top)
        .frame(maxWidth: .infinity)
        .background(RemoStyle.surface)
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: RemoRadius.extraLarge, topTrailingRadius: RemoRadius.extraLarge, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 8, y: -1)
    }
}

/// Pops its content up from the replay bar with a little bounce whenever `id`
/// changes, and lets it go when the content is empty.
private struct ReplayPop<Content: View>: View {
    let id: String?
    @ViewBuilder let content: Content

    var body: some View {
        ZStack {
            if id != nil {
                content
                    .id(id)
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.6, anchor: .bottom).combined(with: .opacity),
                        removal: .scale(scale: 0.85, anchor: .bottom).combined(with: .opacity),
                    ))
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.6), value: id)
    }
}

/// The photo the replay just passed, with when it was taken. Tapping opens it.
private struct ReplayPhotoPop: View {
    let cluster: PhotoCluster
    let image: UIImage?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    RemoStyle.surfaceMuted
                    if let image {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: "camera").font(.system(size: 28)).foregroundStyle(RemoStyle.inkTertiary)
                    }
                }
                .frame(width: 148, height: 148)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                // A video's poster frame looks like a photo without its badge.
                .overlay(alignment: .bottomLeading) {
                    if cluster.entries.first?.mediaType == .video {
                        Image(systemName: "play.circle").font(.system(size: 24, weight: .semibold)).foregroundStyle(.white)
                            .padding(8)
                    }
                }
                Text("\(cluster.entries.first.map { formatTime($0.startedAt) } ?? "") · \(mediaSummary(photoCount: cluster.photoCount, videoCount: cluster.videoCount))")
                    .font(RemoFont.labelMedium)
                    .foregroundStyle(RemoStyle.inkSecondary)
                    .padding(.bottom, 2)
            }
            .padding(6)
            .background(RemoStyle.surface, in: RoundedRectangle(cornerRadius: 16))
            .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mediaSummary(photoCount: cluster.photoCount, videoCount: cluster.videoCount))
    }
}

/// Going to bed or getting up, as the replay passes it.
private struct ReplaySleepPop: View {
    let moment: SleepMoment

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: moment.wake ? "sun.max" : "moon.zzz").foregroundStyle(RemoStyle.indigo)
            Text(moment.wake ? "起床" : "就寝").font(RemoFont.titleSmall).foregroundStyle(RemoStyle.ink)
            Text(formatTime(moment.time)).font(RemoFont.titleSmall.monospacedDigit()).foregroundStyle(RemoStyle.inkSecondary)
        }
        .padding(.leading, 12)
        .padding(.trailing, 16)
        .padding(.vertical, 8)
        .background(RemoStyle.surface, in: Capsule())
        .shadow(color: .black.opacity(0.18), radius: 3, y: 1.5)
    }
}

/// The stay the replay is in: where, and from when to when.
private struct ReplayStayPop: View {
    let stay: StayCluster
    let label: StayPlaceLabel?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "mappin.and.ellipse").foregroundStyle(RemoStyle.green)
            VStack(alignment: .leading, spacing: 1) {
                Text(label?.primary ?? "滞在").font(RemoFont.titleSmall).foregroundStyle(RemoStyle.ink).textLines(1)
                Text(stayTimeRange(stay)).font(RemoFont.bodySmall).foregroundStyle(RemoStyle.inkSecondary)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 18)
        .padding(.vertical, 8)
        .background(RemoStyle.surface, in: Capsule())
        .shadow(color: .black.opacity(0.18), radius: 3, y: 1.5)
    }
}

/// Play/pause, the replayed moment's time, a scrubber, and a way out.
private struct ReplayBar: View {
    let time: Date
    @Binding var progress: Double
    @Binding var playing: Bool
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button { playing.toggle() } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 44, height: 44)
            }
            .accessibilityLabel(playing ? "一時停止" : "再生")
            Text(formatTime(time)).font(RemoFont.labelLarge.monospacedDigit())
            Slider(value: $progress, in: 0...1).tint(RemoStyle.tealDark).padding(.horizontal, 12)
            Button(action: onClose) {
                Image(systemName: "xmark").frame(width: 44, height: 44)
            }
            .accessibilityLabel("リプレイを閉じる")
        }
        .foregroundStyle(RemoStyle.ink)
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
        .background(RemoStyle.surface, in: Capsule())
        .shadow(color: .black.opacity(0.18), radius: 3, y: 1.5)
    }
}

private struct RecordingPill: View {
    let recording: Bool
    let online: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Circle().fill(recording ? RemoStyle.mint : RemoStyle.outlineStrong).frame(width: 8, height: 8)
                Text(CaptureStatusText.pill(isRecording: recording, isOnline: online)).font(RemoFont.labelLarge).foregroundStyle(RemoStyle.ink).lineLimit(1).fixedSize()
            }
            .padding(.leading, 12)
            .padding(.trailing, 14)
            .padding(.vertical, 8)
            .background(RemoStyle.surface, in: Capsule())
            .shadow(color: .black.opacity(0.18), radius: 3, y: 1.5)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Header

private struct DayHeader: View {
    @Binding var date: Date
    @State private var showingPicker = false

    private var isToday: Bool { RemoFormat.calendar.isDateInToday(date) || date > Date() }

    var body: some View {
        HStack(spacing: 0) {
            Button { showingPicker = true } label: {
                HStack(spacing: 4) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(formatDayTitle(date)).font(RemoFont.title).foregroundStyle(RemoStyle.ink).textLines(1)
                        Text(formatDaySubtitle(date)).font(RemoFont.labelMedium).foregroundStyle(RemoStyle.inkSecondary)
                    }
                    Image(systemName: "chevron.down").font(.system(size: 13, weight: .semibold)).foregroundStyle(RemoStyle.inkSecondary).frame(width: 20, height: 20)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .contentShape(RoundedRectangle(cornerRadius: RemoRadius.medium))
            }
            .buttonStyle(.plain)
            .accessibilityHint("日付を選択")
            Spacer(minLength: 0)
            if !isToday {
                Button("今日") { date = RemoFormat.calendar.startOfDay(for: Date()) }.buttonStyle(TextActionStyle())
            }
            IconButton(systemName: "chevron.left", label: "前の日") { shift(-1) }
            IconButton(systemName: "chevron.right", label: "次の日", enabled: !isToday) { shift(1) }
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(minHeight: 56)
        .sheet(isPresented: $showingPicker) {
            RemoDatePickerSheet(initial: date) { date = $0 }
        }
    }

    private func shift(_ amount: Int) {
        guard let next = RemoFormat.calendar.date(byAdding: .day, value: amount, to: date) else { return }
        date = min(RemoFormat.calendar.startOfDay(for: next), RemoFormat.calendar.startOfDay(for: Date()))
    }
}

/// Sunday-first weeks, numbered from the one the year 1900 began in.
enum TimelineWeek {
    private static var firstSunday: Date { RemoFormat.calendar.date(from: DateComponents(year: 1899, month: 12, day: 31)) ?? .distantPast }

    static func index(of date: Date) -> Int {
        let calendar = RemoFormat.calendar
        let days = calendar.dateComponents([.day], from: firstSunday, to: calendar.startOfDay(for: date)).day ?? 0
        return max(0, days / 7)
    }

    /// The start of each day of a week, and of the day after it.
    static func days(of index: Int) -> (days: [Date], end: Date) {
        let calendar = RemoFormat.calendar
        let starts = (0...7).map { offset in
            calendar.startOfDay(for: calendar.date(byAdding: .day, value: index * 7 + offset, to: firstSunday) ?? firstSunday)
        }
        return (Array(starts.dropLast()), starts[7])
    }
}

/// The week around the selected day, with a dot under each day that has a
/// record. Swiping sideways browses other weeks without leaving the day.
private struct WeekStrip: View {
    @Binding var date: Date
    let recordsRevision: Int
    @State private var week: Int?

    init(date: Binding<Date>, recordsRevision: Int) {
        _date = date
        self.recordsRevision = recordsRevision
        _week = State(initialValue: TimelineWeek.index(of: date.wrappedValue))
    }

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(0...TimelineWeek.index(of: Date()), id: \.self) { index in
                    WeekRow(week: index, date: $date, recordsRevision: recordsRevision)
                        .containerRelativeFrame(.horizontal)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $week)
        .scrollIndicators(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.bottom, 4)
        .onChange(of: date) { _, date in withAnimation { week = TimelineWeek.index(of: date) } }
    }
}

private struct WeekRow: View {
    let week: Int
    @Binding var date: Date
    let recordsRevision: Int
    @State private var recorded: Set<Date> = []

    var body: some View {
        let (days, end) = TimelineWeek.days(of: week)
        let now = Date()
        HStack(spacing: 0) {
            ForEach(days, id: \.self) { day in
                let selected = day == date, future = day > now, marked = recorded.contains(day)
                Button { date = day } label: {
                    VStack(spacing: 0) {
                        Text(RemoFormat.weekday.string(from: day)).font(RemoFont.labelSmall)
                            .foregroundStyle(selected ? RemoStyle.onGreenContainer : future ? RemoStyle.inkTertiary : RemoStyle.inkSecondary)
                        Text(RemoFormat.dayNumber.string(from: day)).font(RemoFont.titleSmall.monospacedDigit())
                            .foregroundStyle(selected ? RemoStyle.onGreenContainer : future ? RemoStyle.inkTertiary : RemoStyle.ink)
                        Circle().fill(marked ? RemoStyle.green : .clear).frame(width: 5, height: 5).padding(.top, 3)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(selected ? RemoStyle.greenContainer : .clear, in: RoundedRectangle(cornerRadius: RemoRadius.medium, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(future)
                .accessibilityLabel(formatDayTitle(day) + (marked ? "、記録あり" : ""))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        // Seven days share the width of the phone.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, 12)
        .task(id: recordsRevision) {
            let found = await Task.detached(priority: .userInitiated) { LogDatabase.shared.recordedDays(from: days[0], to: end) }.value
            if !Task.isCancelled { recorded = Set(found) }
        }
    }
}

private struct DaySummary {
    let distance: Double
    let stayCount: Int
    let mediaCount: Int
    let sleep: TimeInterval

    init(snapshot: TimelineRenderSnapshot, sleep: [SleepSession]) {
        distance = snapshot.activities.filter { $0.kind == .movement }.reduce(0) { $0 + (($1.distance?.isFinite ?? false) ? $1.distance! : 0) }
        stayCount = snapshot.activities.filter { $0.kind == .stay }.count
        mediaCount = snapshot.displayLogs.filter { $0.source == .photo }.reduce(0) { $0 + $1.photoCount }
        self.sleep = sleep.reduce(0) { $0 + $1.duration }
    }

    var isEmpty: Bool { distance <= 0 && stayCount == 0 && mediaCount == 0 && sleep <= 0 }
}

private struct DaySummaryRow: View {
    let summary: DaySummary
    let loaded: Bool

    var body: some View {
        HStack(spacing: 8) {
            if !loaded {
                Text("読み込み中…").font(RemoFont.bodyMedium).foregroundStyle(RemoStyle.inkTertiary)
            } else if summary.isEmpty {
                Text("記録はありません").font(RemoFont.bodyMedium).foregroundStyle(RemoStyle.inkTertiary)
            } else {
                // All four chips are wider than a phone: the words and some of the spacing go before anything is cut off.
                ViewThatFits(in: .horizontal) {
                    chips(compact: false)
                    chips(compact: true)
                    ScrollView(.horizontal, showsIndicators: false) { chips(compact: false) }
                }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 32)
        .padding(.horizontal, 20)
        .padding(.top, 2)
        .padding(.bottom, 12)
    }

    private func chips(compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 8) {
            if summary.distance >= 1 { SummaryChip(systemName: "point.topleft.down.to.point.bottomright.curvepath", tint: RemoStyle.teal, text: formatDistance(summary.distance), compact: compact) }
            if summary.stayCount > 0 { SummaryChip(systemName: RemoGlyphName.place, tint: RemoStyle.green, text: compact ? "\(summary.stayCount)" : "滞在 \(summary.stayCount)", compact: compact, label: "滞在 \(summary.stayCount)") }
            if summary.mediaCount > 0 { SummaryChip(systemName: "camera", tint: RemoStyle.amber, text: "\(summary.mediaCount)", compact: compact, label: "写真と動画 \(summary.mediaCount)件") }
            if summary.sleep > 0 { SummaryChip(systemName: "moon", tint: RemoStyle.indigo, text: compact ? activityDurationLabel(summary.sleep) : "睡眠 \(activityDurationLabel(summary.sleep))", compact: compact, label: "睡眠 \(activityDurationLabel(summary.sleep))") }
        }
    }
}

/// Chips side by side, or below each other when large text leaves no room.
private struct ChipRow<Chips: View>: View {
    @ViewBuilder let chips: Chips

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { chips }
            VStack(alignment: .leading, spacing: 8) { chips }
        }
    }
}

private struct SummaryChip: View {
    let systemName: String
    let tint: Color
    let text: String
    var compact = false
    /// Read by VoiceOver instead of `text` when the icon carries the meaning ("4" next to a camera).
    var label: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            RemoGlyph(name: systemName, size: 16).foregroundStyle(tint)
            Text(text).font(RemoFont.labelLarge.monospacedDigit()).foregroundStyle(RemoStyle.ink).textLines(1).minimumScaleFactor(0.8)
        }
        .padding(.horizontal, compact ? 7 : 10)
        .frame(minHeight: 32)
        .background(RemoStyle.surfaceMuted, in: RoundedRectangle(cornerRadius: RemoRadius.small, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label ?? text)
    }
}

// MARK: - List

private enum SheetItem: Identifiable {
    /// `sleep` is the sleep spent at this stay.
    case activity(TimelineActivity, sleep: [SleepSession])
    case photos([LogEntry])
    case sleep(SleepSession)

    var id: String {
        switch self {
        case let .activity(activity, _): activity.id
        case let .photos(entries): "photos:\(entries.first?.id ?? "")"
        case let .sleep(session): "sleep:\(session.startedAt.timeIntervalSince1970)"
        }
    }

    var startedAt: Date {
        switch self {
        case let .activity(activity, _): activity.startedAt
        case let .photos(entries): entries.first?.startedAt ?? .distantPast
        case let .sleep(session): session.startedAt
        }
    }
}

private func buildSheetItems(_ snapshot: TimelineRenderSnapshot, sleep: [SleepSession]) -> [SheetItem] {
    let assigned = Set(snapshot.activities.flatMap { $0.photos.map(\.id) })
    let loose = snapshot.displayLogs.filter { $0.source == .photo && !assigned.contains($0.id) }
    // Sleep is shown inside the stay it was spent at; a night without a recorded stay gets a row of its own.
    let stays = snapshot.activities.filter { $0.kind == .stay }
    func overlap(_ stay: TimelineActivity, _ session: SleepSession) -> TimeInterval {
        min(stay.endedAt, session.endedAt).timeIntervalSince(max(stay.startedAt, session.startedAt))
    }
    var sleepByStay: [String: [SleepSession]] = [:]
    var looseSleep: [SleepSession] = []
    for session in sleep {
        if let stay = stays.max(by: { overlap($0, session) < overlap($1, session) }), overlap(stay, session) > 0 {
            sleepByStay[stay.id, default: []].append(session)
        } else {
            looseSleep.append(session)
        }
    }
    let items = snapshot.activities.map { SheetItem.activity($0, sleep: sleepByStay[$0.id] ?? []) } + loose.map { SheetItem.photos([$0]) } + looseSleep.map(SheetItem.sleep)
    let ordered = items.sorted { first, second in
        if first.startedAt != second.startedAt { return first.startedAt < second.startedAt }
        if case .photos = first { return false }
        if case .photos = second { return true }
        return false
    }
    var result: [SheetItem] = []
    for item in ordered {
        if case let .photos(entries) = item, case let .photos(previous)? = result.last,
           let last = previous.last, item.startedAt.timeIntervalSince(last.startedAt) <= photoGroupGap {
            result[result.count - 1] = .photos(previous + entries)
        } else {
            result.append(item)
        }
    }
    return result
}

private struct TimelineSheetList: View {
    @Binding var date: Date
    let recordsRevision: Int
    let showsWeek: Bool
    let snapshot: TimelineRenderSnapshot
    let loaded: Bool
    let assetIndex: PhotoAssetIndex<PHAsset>
    let sleep: [SleepSession]
    let isCapturing: Bool
    let labels: [String: StayPlaceLabel]
    let selectedActivityID: String?
    let expanded: Bool
    @Binding var placesExpanded: Bool
    let bottomPadding: CGFloat
    let corrections: [TimelineCorrection]
    let onAddCorrection: (TimelineCorrectionKind, Date, Date) -> Void
    let onRemoveCorrection: (TimelineCorrection) -> Void
    let onFocus: (TimelineActivity) -> Void
    let onSelectPhotos: ([LogEntry]) -> Void
    /// Names the place of an unnamed stay, offering a name to start from.
    let onNamePlace: (CLLocationCoordinate2D, String?) -> Void
    let onOpenHistory: (PlaceHistoryTarget) -> Void

    var body: some View {
        let items = buildSheetItems(snapshot, sleep: sleep)
        let outliers = findOutlierCandidates(snapshot.analysis)
        let dayCorrections = dayCorrections()
        let previousStays = previousStays(in: items)
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0).id("top")
                    WeekStrip(date: $date, recordsRevision: recordsRevision)
                        .opacity(showsWeek ? 1 : 0)
                        .accessibilityHidden(!showsWeek)
                    if !loaded {
                        ProgressView().tint(RemoStyle.green).frame(maxWidth: .infinity).padding(.vertical, 32)
                    } else if items.isEmpty {
                        EmptyTimeline(isCapturing: isCapturing)
                    } else {
                        HStack {
                            SectionLabel("タイムライン")
                            Spacer()
                            Text("\(items.count)件").font(RemoFont.labelMedium).foregroundStyle(RemoStyle.inkTertiary)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                        .padding(.bottom, 4)
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            let isFirst = index == 0, isLast = index == items.count - 1
                            switch item {
                            case let .activity(activity, sleep):
                                ActivityRow(
                                    activity: activity,
                                    sleep: sleep,
                                    label: labels[activity.id],
                                    isFirst: isFirst,
                                    isLast: isLast,
                                    selected: selectedActivityID == activity.id,
                                    assetIndex: assetIndex,
                                    canJoinPrevious: previousStays[activity.id] != nil,
                                    onClick: { onFocus(activity) },
                                    onSelectPhotos: onSelectPhotos,
                                    onNamePlace: unnamedCoordinate(of: activity).map { coordinate in
                                        { onNamePlace(coordinate, labels[activity.id]?.suggestedName) }
                                    },
                                    onJoinPrevious: {
                                        guard let previous = previousStays[activity.id] else { return }
                                        onAddCorrection(.joinStay, previous.startedAt, activity.endedAt)
                                    },
                                    onNotStay: { onAddCorrection(.notStay, activity.startedAt, activity.endedAt) },
                                ) {
                                    if let coordinate = activity.coordinate { onOpenHistory(PlaceHistoryTarget(coordinate: coordinate, label: labels[activity.id])) }
                                }
                            case let .photos(entries):
                                PhotoGroupRow(entries: entries, isFirst: isFirst, isLast: isLast, assetIndex: assetIndex) { onSelectPhotos(entries) }
                            case let .sleep(session):
                                SleepRow(session: session, isFirst: isFirst, isLast: isLast)
                            }
                        }
                    }
                    if loaded, !outliers.isEmpty {
                        OutlierSection(candidates: outliers) { candidate in
                            onAddCorrection(.exclude, candidate.startedAt, candidate.endedAt)
                        }
                    }
                    if loaded, !dayCorrections.isEmpty {
                        CorrectionsSection(corrections: dayCorrections, onRemove: onRemoveCorrection)
                    }
                    if loaded, !snapshot.stayPlaces.isEmpty {
                        StayPlacesSection(places: snapshot.stayPlaces, labels: labels, expanded: $placesExpanded, onOpenHistory: onOpenHistory)
                    }
                }
                .padding(.bottom, bottomPadding)
            }
            .scrollDisabled(!expanded)
            .scrollIndicators(.hidden)
            // A collapsed sheet should always show the day header, not a mid-list row.
            .onChange(of: expanded) { _, value in if !value { withAnimation { reader.scrollTo("top", anchor: .top) } } }
            .onChange(of: date) { _, _ in reader.scrollTo("top", anchor: .top) }
        }
    }

    /// Where a stay is, when the user has not named the place yet.
    private func unnamedCoordinate(of activity: TimelineActivity) -> CLLocationCoordinate2D? {
        guard activity.kind == .stay, let coordinate = activity.coordinate, NamedPlaces.shared.place(at: coordinate) == nil else { return nil }
        return coordinate
    }

    /// The stay earlier on the same day that joins to each stay.
    private func previousStays(in items: [SheetItem]) -> [String: TimelineActivity] {
        var previous: [String: TimelineActivity] = [:]
        var lastStay: TimelineActivity?
        for item in items {
            guard case let .activity(activity, _) = item, activity.kind == .stay else { continue }
            if let lastStay { previous[activity.id] = lastStay }
            lastStay = activity
        }
        return previous
    }

    /// Corrections that overlap this day, oldest first.
    private func dayCorrections() -> [TimelineCorrection] {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: date)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start
        return corrections
            .filter { !$0.deleted && $0.startedAt < end && $0.endedAt >= start }
            .sorted { $0.startedAt < $1.startedAt }
    }
}

// Row geometry shared by every timeline entry so the rail stays continuous:
// 44pt time column, 8pt gap, 32pt badge column (rail at its center), 8pt gap.
private let rowHorizontalPadding: CGFloat = 12
private let rowCenterY: CGFloat = 24

private struct TimelineRowFrame<Badge: View, Content: View>: View {
    let startedAt: Date
    let endedAt: Date?
    let isFirst: Bool
    let isLast: Bool
    @ViewBuilder let badge: Badge
    @ViewBuilder let content: Content
    /// A time is about 33pt wide at the usual size and grows with the text,
    /// up to the size where it would leave no room for the record.
    @ScaledMetric(relativeTo: .caption) private var timeWidth: CGFloat = 36

    var body: some View {
        let timeColumnWidth = min(max(44, timeWidth), 84)
        let railX = rowHorizontalPadding + timeColumnWidth + 8 + 16
        return HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .trailing, spacing: 0) {
                Text(formatTime(startedAt)).font(RemoFont.labelMedium.monospacedDigit()).foregroundStyle(RemoStyle.ink).lineLimit(1)
                if let endedAt {
                    Text(formatTime(endedAt)).font(RemoFont.labelSmall.monospacedDigit()).foregroundStyle(RemoStyle.inkTertiary).lineLimit(1)
                }
            }
            .minimumScaleFactor(0.5)
            .frame(width: timeColumnWidth, alignment: .trailing)
            .padding(.top, 16)
            badge.padding(.top, 8).padding(.horizontal, 8)
            content.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
        }
        .padding(.horizontal, rowHorizontalPadding)
        .background(alignment: .topLeading) {
            GeometryReader { proxy in
                let top = isFirst ? rowCenterY : 0
                let bottom = isLast ? rowCenterY : proxy.size.height
                if bottom > top {
                    Rectangle().fill(RemoStyle.outline).frame(width: 2, height: bottom - top).offset(x: railX - 1, y: top)
                }
            }
        }
    }
}

private struct RowCard<Content: View>: View {
    let selected: Bool
    let selectedColor: Color
    let action: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) { content }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(selected ? selectedColor : .clear, in: RoundedRectangle(cornerRadius: RemoRadius.medium, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: RemoRadius.medium, style: .continuous))
        }
        .buttonStyle(CardPressStyle())
    }
}

private struct CardPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.overlay(
            RoundedRectangle(cornerRadius: RemoRadius.medium, style: .continuous).fill(RemoStyle.ink.opacity(configuration.isPressed ? 0.06 : 0)),
        )
    }
}

private struct RowTitle: View {
    let title: String
    let trailing: String?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // Beside large text the title would be left a character wide.
        let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 8))
        layout {
            Text(title).font(RemoFont.titleSmall).foregroundStyle(RemoStyle.ink).textLines(1).frame(maxWidth: .infinity, alignment: .leading)
            if let trailing { Text(trailing).font(RemoFont.labelMedium.monospacedDigit()).foregroundStyle(RemoStyle.inkSecondary) }
        }
    }
}

private struct RowSubtitle: View {
    let text: String
    var body: some View {
        Text(text).font(RemoFont.bodySmall).foregroundStyle(RemoStyle.inkSecondary).textLines(1).padding(.top, 2)
    }
}

private struct ActivityRow: View {
    let activity: TimelineActivity
    let sleep: [SleepSession]
    let label: StayPlaceLabel?
    let isFirst: Bool
    let isLast: Bool
    let selected: Bool
    let assetIndex: PhotoAssetIndex<PHAsset>
    /// Whether a stay earlier on the same day can be joined to this one.
    let canJoinPrevious: Bool
    let onClick: () -> Void
    let onSelectPhotos: ([LogEntry]) -> Void
    /// Present for a stay at a place without a name.
    let onNamePlace: (() -> Void)?
    let onJoinPrevious: () -> Void
    let onNotStay: () -> Void
    let onOpenHistory: () -> Void

    private var isStay: Bool { activity.kind == .stay }

    var body: some View {
        TimelineRowFrame(startedAt: activity.startedAt, endedAt: activity.endedAt, isFirst: isFirst, isLast: isLast) {
            if isStay { IconBadge(systemName: RemoGlyphName.place, tint: RemoStyle.green, container: RemoStyle.greenContainer) }
            else { IconBadge(systemName: "point.topleft.down.to.point.bottomright.curvepath", tint: RemoStyle.teal, container: RemoStyle.tealContainer) }
        } content: {
            RowCard(selected: selected, selectedColor: isStay ? RemoStyle.greenContainer : RemoStyle.tealContainer, action: onClick) {
                if isStay {
                    RowTitle(title: label?.primary ?? "滞在", trailing: activityDurationLabel(activity.duration))
                    if let address = label?.address, address != label?.primary { RowSubtitle(text: address) }
                } else {
                    RowTitle(title: activity.isMostlyUntracked ? "記録なし" : "移動", trailing: activityDurationLabel(activity.duration))
                    RowSubtitle(text: activity.isMostlyUntracked
                        ? "直線距離 \(formatDistance(activity.distance))"
                        : activity.untracked > 0
                            ? "\(formatDistance(activity.distance))・うち記録なし \(activityDurationLabel(activity.untracked))"
                            : formatDistance(activity.distance))
                }
                ForEach(sleep, id: \.startedAt) { SleepLine(session: $0) }
                if !activity.photos.isEmpty {
                    if isStay {
                        StayCover(entries: activity.photos, assetIndex: assetIndex) { onSelectPhotos(activity.photos) }
                    } else {
                        PhotoStrip(entries: activity.photos, assetIndex: assetIndex) { onSelectPhotos(activity.photos) }
                    }
                }
                if isStay, selected {
                    if let onNamePlace {
                        Button(action: onNamePlace) {
                            Label("名前を付ける", systemImage: "pencil")
                        }
                        .buttonStyle(TextActionStyle())
                        .padding(.top, 6)
                        .padding(.leading, -12)
                    }
                    Button(action: onOpenHistory) {
                        Label("この場所の訪問履歴", systemImage: "clock.arrow.circlepath")
                    }
                    .buttonStyle(TextActionStyle())
                    .padding(.top, 6)
                    .padding(.leading, -12)
                    HStack(spacing: 16) {
                        if canJoinPrevious {
                            Button("前の滞在とつなげる", action: onJoinPrevious)
                                .accessibilityHint("2つの滞在を1つにまとめます")
                        }
                        Button("滞在ではない", action: onNotStay)
                            .accessibilityHint("この滞在を移動として扱います")
                    }
                    .buttonStyle(TextActionStyle())
                    .padding(.top, 4)
                    .padding(.leading, -12)
                }
            }
        }
    }
}

/// Runs of fixes that left the route and came back, offered for exclusion. The
/// automatic rules only smooth one or two of them.
private struct OutlierSection: View {
    let candidates: [OutlierCandidate]
    let onExclude: (OutlierCandidate) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(RemoStyle.outline).frame(height: 1).padding(.horizontal, 20)
            HStack(spacing: 12) {
                IconBadge(systemName: "location.slash", tint: RemoStyle.amber, container: RemoStyle.amberContainer)
                VStack(alignment: .leading, spacing: 2) {
                    Text("飛んだ測位 \(candidates.count)か所").font(RemoFont.titleSmall).foregroundStyle(RemoStyle.ink).textLines(1)
                    Text("遠くへ飛んで戻る測位です。除外すると移動の線がなめらかになります。")
                        .font(RemoFont.bodySmall).foregroundStyle(RemoStyle.inkSecondary).textLines(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("除外する") {
                    for candidate in candidates { onExclude(candidate) }
                }
                .buttonStyle(TextActionStyle())
                .accessibilityHint("飛んだ測位をすべて除外します")
            }
            .padding(.leading, 20)
            .padding(.trailing, 16)
            .padding(.vertical, 12)
        }
        .padding(.top, 12)
    }
}

/// The corrections laid over this day, each of which can be undone.
private struct CorrectionsSection: View {
    let corrections: [TimelineCorrection]
    let onRemove: (TimelineCorrection) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(RemoStyle.outline).frame(height: 1).padding(.horizontal, 20)
            HStack(spacing: 8) {
                Text("この日の補正").font(RemoFont.titleSmall).foregroundStyle(RemoStyle.ink)
                Spacer()
                Text("\(corrections.count)件").font(RemoFont.labelMedium).foregroundStyle(RemoStyle.inkTertiary)
            }
            .padding(.leading, 20)
            .padding(.trailing, 16)
            .padding(.top, 14)
            .padding(.bottom, 4)
            ForEach(corrections) { correction in
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(correction.kind.label).font(RemoFont.bodyLarge).foregroundStyle(RemoStyle.ink).textLines(1)
                            if correction.source == .mcp {
                                Text("AI")
                                    .font(RemoFont.labelSmall)
                                    .foregroundStyle(RemoStyle.onGreenContainer)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(RemoStyle.greenContainer, in: Capsule())
                            }
                        }
                        Text("\(formatTime(correction.startedAt))–\(formatTime(correction.endedAt))")
                            .font(RemoFont.bodySmall.monospacedDigit())
                            .foregroundStyle(RemoStyle.inkSecondary)
                            .textLines(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button("取り消す") { onRemove(correction) }
                        .buttonStyle(TextActionStyle())
                        .accessibilityHint("この補正を元に戻します")
                }
                .padding(.leading, 20)
                .padding(.trailing, 16)
                .padding(.vertical, 6)
            }
        }
        .padding(.top, 12)
    }
}

private struct SleepLine: View {
    let session: SleepSession

    var body: some View {
        HStack(spacing: 0) {
            Image(systemName: "moon").font(.system(size: 13, weight: .medium)).foregroundStyle(RemoStyle.indigo).frame(width: 16, height: 16)
            Text("睡眠 \(activityDurationLabel(session.duration))").font(RemoFont.labelLarge.monospacedDigit()).foregroundStyle(RemoStyle.ink).textLines(1).padding(.leading, 6)
            Text("\(formatTime(session.startedAt))–\(formatTime(session.endedAt))").font(RemoFont.bodySmall.monospacedDigit()).foregroundStyle(RemoStyle.inkSecondary).textLines(1).padding(.leading, 8)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RemoStyle.indigoContainer, in: RoundedRectangle(cornerRadius: RemoRadius.small, style: .continuous))
        .padding(.top, 8)
    }
}

private struct SleepRow: View {
    let session: SleepSession
    let isFirst: Bool
    let isLast: Bool

    var body: some View {
        TimelineRowFrame(startedAt: session.startedAt, endedAt: session.endedAt, isFirst: isFirst, isLast: isLast) {
            IconBadge(systemName: "moon", tint: RemoStyle.indigo, container: RemoStyle.indigoContainer)
        } content: {
            RowTitle(title: "睡眠", trailing: activityDurationLabel(session.duration))
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
        }
    }
}

private struct PhotoGroupRow: View {
    let entries: [LogEntry]
    let isFirst: Bool
    let isLast: Bool
    let assetIndex: PhotoAssetIndex<PHAsset>
    let onClick: () -> Void

    var body: some View {
        let first = entries.first!.startedAt, last = entries.last!.startedAt
        TimelineRowFrame(startedAt: first, endedAt: formatTime(first) == formatTime(last) ? nil : last, isFirst: isFirst, isLast: isLast) {
            IconBadge(systemName: "camera", tint: RemoStyle.amber, container: RemoStyle.amberContainer)
        } content: {
            RowCard(selected: false, selectedColor: .clear, action: onClick) {
                RowTitle(title: mediaSummary(entries), trailing: nil)
                if entries.allSatisfy({ !hasUsableCoordinates($0.latitude, $0.longitude) }) { RowSubtitle(text: "位置情報なし") }
                PhotoStrip(entries: entries, assetIndex: assetIndex, onOpen: onClick)
            }
        }
    }
}

/// The entry whose image stands for a stay: the earliest photo, or the earliest video when there is no photo.
func coverEntry(_ entries: [LogEntry]) -> LogEntry? {
    let ordered = entries.sorted { $0.startedAt < $1.startedAt }
    return ordered.first { $0.mediaType != .video } ?? ordered.first
}

/// A stay's photos as one wide picture and their count. Without any image to
/// show, the small tiles say what there is.
private struct StayCover: View {
    let entries: [LogEntry]
    let assetIndex: PhotoAssetIndex<PHAsset>
    let onOpen: () -> Void
    @State private var image: UIImage?
    @State private var missing = false

    var body: some View {
        // A photo still in the library is ready without a download.
        let cover = coverEntry(entries.filter { assetIndex.nearest(to: $0) != nil }) ?? coverEntry(entries)
        let asset = cover.flatMap { assetIndex.nearest(to: $0) }
        let count = entries.reduce(0) { $0 + $1.photoCount }
        let hasVideo = entries.contains { $0.mediaType == .video }
        Group {
            if missing {
                PhotoStrip(entries: entries, assetIndex: assetIndex, onOpen: onOpen)
            } else {
                Button(action: onOpen) {
                    Color.clear
                        .aspectRatio(4 / 3, contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: 240)
                        .overlay {
                            if let image { Image(uiImage: image).resizable().scaledToFill() }
                        }
                        .background(RemoStyle.amberContainer)
                        .overlay(alignment: .bottomLeading) {
                            if cover?.mediaType == .video {
                                Image(systemName: "play.circle").font(.system(size: 26, weight: .semibold)).foregroundStyle(.white).shadow(radius: 2).padding(8)
                            }
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if count > 1 {
                                Text(hasVideo ? mediaSummary(entries) : "\(count)枚")
                                    .font(RemoFont.labelMedium.monospacedDigit()).foregroundStyle(.white)
                                    .padding(.horizontal, 10).padding(.vertical, 4)
                                    .background(.black.opacity(0.55), in: Capsule())
                                    .padding(8)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: RemoRadius.medium, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: RemoRadius.medium, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.top, 10)
                .accessibilityLabel(mediaSummary(entries))
            }
        }
        .task(id: "\(cover?.id ?? "")@\(asset?.localIdentifier ?? "")") {
            guard let cover else { return }
            var loaded: UIImage?
            if let asset { loaded = await PhotoLibraryStore.thumbnail(for: asset, size: CGSize(width: 800, height: 600)) }
            // An original kept only in iCloud has no local image, but its backed-up preview can be shown.
            if loaded == nil { loaded = await PhotoBackup.remoteThumbnail(eventID: cover.id) }
            guard !Task.isCancelled else { return }
            image = loaded
            missing = loaded == nil
        }
    }
}

private struct PhotoStrip: View {
    let entries: [LogEntry]
    let assetIndex: PhotoAssetIndex<PHAsset>
    let onOpen: () -> Void

    var body: some View {
        let visible = Array(entries.prefix(4))
        let hidden = entries.dropFirst(visible.count).reduce(0) { $0 + $1.photoCount }
        HStack(spacing: 6) {
            ForEach(Array(visible.enumerated()), id: \.element.id) { index, entry in
                Button(action: onOpen) {
                    PhotoThumbnail(entry: entry, asset: assetIndex.nearest(to: entry), overlay: index == visible.count - 1 && hidden > 0 ? "+\(hidden)" : nil)
                        .frame(width: 52, height: 52)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 10)
    }
}

private struct StayPlacesSection: View {
    let places: [StayPlace]
    let labels: [String: StayPlaceLabel]
    @Binding var expanded: Bool
    let onOpenHistory: (PlaceHistoryTarget) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(RemoStyle.outline).frame(height: 1).padding(.horizontal, 20)
            Button { withAnimation(.easeOut(duration: 0.2)) { expanded.toggle() } } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("滞在した場所").font(RemoFont.titleSmall).foregroundStyle(RemoStyle.ink)
                        Text("\(places.count)か所 · 同じ場所の滞在はまとめています").font(RemoFont.bodySmall).foregroundStyle(RemoStyle.inkSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 14, weight: .semibold)).foregroundStyle(RemoStyle.inkSecondary).frame(width: 24, height: 24)
                }
                .padding(.leading, 20)
                .padding(.trailing, 16)
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(RowButtonStyle())
            .accessibilityHint(expanded ? "閉じる" : "開く")
            if expanded {
                let ordered = places.sorted { $0.visitCount != $1.visitCount ? $0.visitCount > $1.visitCount : $0.totalDuration > $1.totalDuration }
                ForEach(ordered) { place in
                    Button { onOpenHistory(PlaceHistoryTarget(coordinate: place.coordinate, label: labels[place.id])) } label: {
                        StayPlaceRow(place: place, label: labels[place.id])
                    }
                    .buttonStyle(RowButtonStyle())
                    .accessibilityHint("訪問履歴を表示")
                }
            }
        }
        .padding(.top, 12)
    }
}

private struct StayPlaceRow: View {
    let place: StayPlace
    let label: StayPlaceLabel?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            IconBadge(systemName: RemoGlyphName.place, tint: RemoStyle.green, container: RemoStyle.greenContainer)
            VStack(alignment: .leading, spacing: 0) {
                Text(label?.primary ?? formatCoordinates(latitude: place.coordinate.latitude, longitude: place.coordinate.longitude))
                    .font(RemoFont.titleSmall).foregroundStyle(RemoStyle.ink).textLines(1)
                if let address = label?.address, address != label?.primary { RowSubtitle(text: address) }
                Text("\(place.visitCount)回 · 合計\(activityDurationLabel(place.totalDuration)) · \(place.visits.sorted { $0.startedAt < $1.startedAt }.map { formatTime($0.startedAt) }.joined(separator: " / "))")
                    .font(RemoFont.labelMedium.monospacedDigit())
                    .foregroundStyle(RemoStyle.inkTertiary)
                    .textLines(2)
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(RemoStyle.inkTertiary).frame(maxHeight: .infinity)
        }
        .padding(.leading, 20)
        .padding(.trailing, 16)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }
}

/// All-time visits to one place, grouped by day. Tapping a day opens it.
private extension View {
    /// Names a place, renames it, or removes its name (an empty name).
    func placeNameAlert(isPresented: Binding<Bool>, named: NamedPlace?, draft: Binding<String>, onSave: @escaping (String) -> Void) -> some View {
        alert(named != nil ? "場所の名前を変更" : "場所に名前を付ける", isPresented: isPresented) {
            TextField("名前", text: draft)
            Button("保存") {
                let name = String(draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
                if !name.isEmpty { onSave(name) }
            }
            if named != nil { Button("名前を削除", role: .destructive) { onSave("") } }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("自宅や職場などの名前を付けると、住所の代わりに表示されます。ログイン中は他の端末にも同期されます。")
        }
    }
}

/// What a place's history is built from.
private struct HistorySource: Equatable {
    let staysRevision: Int
    let places: [NamedPlace]
}

private struct PlaceHistorySheet: View {
    let stays: [StaySummary]?
    let staysRevision: Int
    let target: PlaceHistoryTarget
    let onClose: () -> Void
    let onRename: (String) -> Void
    let onSavePlaces: ([NamedPlace]) -> Void
    let onOpenDay: (Date) -> Void
    @State private var history: StayVisitHistory?
    /// The named places when the sheet opened; changing them regroups the visits.
    @State private var openedPlaces: [NamedPlace]?
    @State private var naming = false
    @State private var draftName = ""
    @State private var merging = false
    /// Anchors the last merge had no room for.
    @State private var droppedAnchors = 0
    @ObservedObject private var namedPlaces = NamedPlaces.shared

    private var droppedAnchorsMessage: String { "追加できる基準点は\(maxPlaceAnchors)か所までのため、\(droppedAnchors)か所をまとめられませんでした" }

    var body: some View {
        let named = namedPlaces.place(at: target.coordinate)
        let detail = (named != nil ? target.label?.address ?? target.label?.placeName : target.label?.primary)
            ?? formatCoordinates(latitude: target.coordinate.latitude, longitude: target.coordinate.longitude)
        return VStack(spacing: 0) {
            SheetHandle()
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(named?.name ?? "訪問履歴").font(RemoFont.headline).foregroundStyle(RemoStyle.ink).textLines(1)
                    Text("\(detail) · \(named == nil ? "100m以内の滞在" : "この場所の滞在")")
                        .font(RemoFont.bodySmall).foregroundStyle(RemoStyle.inkSecondary).textLines(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                IconButton(systemName: "pencil", label: named != nil ? "場所の名前を変更" : "場所に名前を付ける") {
                    draftName = named?.name ?? ""
                    naming = true
                }
                IconButton(systemName: "xmark", label: "閉じる", action: onClose)
            }
            .padding(.leading, 20)
            .padding(.trailing, 8)
            .padding(.bottom, 12)
            if let history {
                content(history, named: named)
            } else {
                ProgressView().tint(RemoStyle.green).frame(maxWidth: .infinity).padding(.vertical, 32)
                Spacer(minLength: 0)
            }
        }
        .background(RemoStyle.surface)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.hidden)
        .presentationCornerRadius(RemoRadius.extraLarge)
        .presentationBackground(RemoStyle.surface)
        .task(id: HistorySource(staysRevision: staysRevision, places: namedPlaces.places)) {
            let places = namedPlaces.places
            if openedPlaces == nil { openedPlaces = places }
            // Read from the stay index, so the history matches the all-places
            // map; until the index is ready the sheet shows that it is being prepared.
            if let visits = target.visits, openedPlaces == places { return history = stayVisitHistory(visits: visits) }
            if let stays { history = stayVisitHistory(from: stays.filter { target.period.includes($0) }, target: target.coordinate, places: places) }
        }
        .placeNameAlert(isPresented: $naming, named: named, draft: $draftName, onSave: onRename)
    }

    private func content(_ history: StayVisitHistory, named: NamedPlace?) -> some View {
        // Match the day grouping of `buildStayVisitHistory` and the day timeline.
        let calendar = Calendar.current
        var days: [(day: Date, visits: [StaySummary])] = []
        for visit in history.visits {
            let day = calendar.startOfDay(for: visit.startedAt)
            if days.last?.day == day { days[days.count - 1].visits.append(visit) } else { days.append((day, [visit])) }
        }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let named {
                    placeControls(named)
                    if merging { mergeCandidates(named) }
                }
                ChipRow {
                    SummaryChip(systemName: RemoGlyphName.place, tint: RemoStyle.green, text: "\(history.visits.count)回")
                    SummaryChip(systemName: "calendar", tint: RemoStyle.teal, text: "\(history.dayCount)日")
                    SummaryChip(systemName: "clock.arrow.circlepath", tint: RemoStyle.amber, text: "合計\(activityDurationLabel(history.totalDuration))")
                }
                .padding(.horizontal, 20)
                if let first = history.visits.last {
                    Text("\(formatDate(first.startedAt))から記録")
                        .font(RemoFont.labelMedium).foregroundStyle(RemoStyle.inkTertiary)
                        .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 4)
                }
                ForEach(days, id: \.day) { day in
                    Button { onOpenDay(day.day) } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(formatDate(day.day)).font(RemoFont.titleSmall).foregroundStyle(RemoStyle.ink)
                                ForEach(day.visits) { visit in
                                    RowSubtitle(text: "\(formatTime(visit.startedAt))–\(formatTime(visit.endedAt)) · \(activityDurationLabel(visit.duration))")
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(RemoStyle.inkTertiary)
                        }
                        .padding(.leading, 20)
                        .padding(.trailing, 16)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RowButtonStyle())
                    .accessibilityHint("この日を表示")
                }
            }
            .padding(.bottom, 16)
        }
    }

    /// The radius the place matches at and the anchors added to it.
    private func placeControls(_ named: NamedPlace) -> some View {
        let anchors = placeAnchors(named)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("半径").font(RemoFont.labelMedium).foregroundStyle(RemoStyle.inkSecondary)
                ForEach(placeRadiusChoices, id: \.self) { choice in
                    let selected = Int(anchors[0].radiusMeters) == Int(choice)
                    Button { updateRadius(choice, named) } label: {
                        Text("\(Int(choice))m")
                            .font(RemoFont.labelMedium)
                            .foregroundStyle(selected ? RemoStyle.onGreenContainer : RemoStyle.inkSecondary)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 26)
                            .background(selected ? RemoStyle.greenContainer : RemoStyle.surfaceMuted, in: Capsule())
                            .contentShape(TapArea())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
                Spacer(minLength: 0)
            }
            if droppedAnchors > 0 {
                Text(droppedAnchorsMessage).font(RemoFont.bodySmall).foregroundStyle(RemoStyle.danger).fixedSize(horizontal: false, vertical: true)
            }
            if anchors.count > 1 {
                Text("追加の基準点 \(anchors.count - 1)か所").font(RemoFont.labelMedium).foregroundStyle(RemoStyle.inkSecondary)
                ForEach(Array(anchors.dropFirst().enumerated()), id: \.offset) { index, anchor in
                    HStack(spacing: 8) {
                        Image(systemName: "mappin.and.ellipse").font(.system(size: 12)).foregroundStyle(RemoStyle.inkTertiary)
                        Text("\(formatCoordinates(latitude: anchor.latitude, longitude: anchor.longitude)) · \(Int(anchor.radiusMeters))m")
                            .font(RemoFont.labelMedium.monospacedDigit()).foregroundStyle(RemoStyle.inkSecondary).textLines(1)
                        Spacer(minLength: 0)
                        Button("外す") { removeAnchor(at: index, named) }
                            .buttonStyle(TextActionStyle())
                            .accessibilityHint("この基準点を外します")
                    }
                }
            }
            Button(merging ? "近くの場所をまとめるのをやめる" : "近くの場所をまとめる") {
                withAnimation(.easeOut(duration: 0.2)) { merging.toggle() }
            }
            .buttonStyle(TextActionStyle())
            .disabled(stays == nil)
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
    }

    private struct MergeCandidate: Identifiable {
        let id: String
        let title: String
        let distanceMeters: Double
        let coordinate: CLLocationCoordinate2D
        let place: NamedPlace?
    }

    private func mergeCandidates(_ named: NamedPlace) -> some View {
        let full = (named.anchors ?? []).count >= maxPlaceAnchors
        let candidates = full ? [] : nearbyPlaces(named)
        return VStack(alignment: .leading, spacing: 0) {
            Text("1km以内の、近い順").font(RemoFont.labelMedium).foregroundStyle(RemoStyle.inkTertiary).padding(.horizontal, 20).padding(.bottom, 4)
            if candidates.isEmpty {
                Text(full ? "これ以上基準点を追加できません（\(maxPlaceAnchors)か所まで）" : "まとめられる場所はありません").font(RemoFont.bodySmall).foregroundStyle(RemoStyle.inkSecondary).padding(.horizontal, 20)
            }
            ForEach(candidates) { candidate in
                Button { merge(candidate, into: named) } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(candidate.title).font(RemoFont.bodyLarge).foregroundStyle(RemoStyle.ink).textLines(1)
                            Text("\(formatDistance(candidate.distanceMeters)) · \(candidate.place == nil ? "滞在のまとまり" : "名前付きの場所")")
                                .font(RemoFont.bodySmall).foregroundStyle(RemoStyle.inkSecondary).textLines(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "plus.circle").font(.system(size: 18)).foregroundStyle(RemoStyle.green)
                    }
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 20)
                .accessibilityHint("この場所をまとめます")
            }
        }
        .padding(.bottom, 8)
    }

    /// Unnamed stay groups and other named places within 1km, nearest first.
    private func nearbyPlaces(_ named: NamedPlace) -> [MergeCandidate] {
        var candidates: [MergeCandidate] = []
        if let stays {
            for place in buildAllTimeStayPlaces(stays, namedPlaces: namedPlaces.places) where place.placeId == nil {
                let distance = distanceMeters(place.coordinate, named.coordinate)
                guard distance <= 1000, distance > 0.5 else { continue }
                candidates.append(MergeCandidate(
                    id: place.id,
                    title: formatCoordinates(latitude: place.coordinate.latitude, longitude: place.coordinate.longitude),
                    distanceMeters: distance,
                    coordinate: place.coordinate,
                    place: nil,
                ))
            }
        }
        for place in namedPlaces.places where !place.deleted && place.id != named.id {
            let distance = distanceMeters(place.coordinate, named.coordinate)
            guard distance <= 1000 else { continue }
            candidates.append(MergeCandidate(
                id: "named:\(place.id)",
                title: place.name,
                distanceMeters: distance,
                coordinate: place.coordinate,
                place: place,
            ))
        }
        return candidates.sorted { $0.distanceMeters < $1.distanceMeters }
    }

    /// Whole milliseconds, like the backup keeps them.
    private static var now: Date { Date(timeIntervalSince1970: (Date().timeIntervalSince1970 * 1000).rounded() / 1000) }

    private func updateRadius(_ radius: Double, _ named: NamedPlace) {
        var updated = named
        updated.radiusMeters = normalizedPlaceRadius(radius)
        droppedAnchors = 0
        updated.updatedAt = Self.now
        onSavePlaces([updated])
    }

    private func removeAnchor(at index: Int, _ named: NamedPlace) {
        guard var anchors = named.anchors, anchors.indices.contains(index) else { return }
        anchors.remove(at: index)
        droppedAnchors = 0
        var updated = named
        updated.anchors = anchors
        updated.updatedAt = Self.now
        onSavePlaces([updated])
    }

    /// An unnamed group becomes an anchor; a named place gives every anchor and
    /// is deleted, pointing at the place it was merged into.
    private func merge(_ candidate: MergeCandidate, into named: NamedPlace) {
        var updated = named
        let added = candidate.place.map(placeAnchors) ?? [PlaceAnchor(latitude: candidate.coordinate.latitude, longitude: candidate.coordinate.longitude, radiusMeters: defaultPlaceRadiusMeters)]
        let merged = mergedAnchors(updated.anchors ?? [], adding: added)
        droppedAnchors = merged.dropped
        updated.anchors = merged.anchors
        updated.updatedAt = Self.now
        var places = [updated]
        if var other = candidate.place {
            other.deleted = true
            other.mergedInto = named.id
            other.updatedAt = Self.now
            places.append(other)
        }
        withAnimation(.easeOut(duration: 0.2)) { merging = false }
        if merged.dropped > 0 { AccessibilityNotification.Announcement(droppedAnchorsMessage).post() }
        onSavePlaces(places)
    }
}

// MARK: - All places

private struct ModeToggle: View {
    @Binding var mode: HomeMode

    var body: some View {
        HStack(spacing: 0) {
            ForEach([(HomeMode.day, "日ごと"), (HomeMode.all, "すべて")], id: \.1) { value, label in
                Button { mode = value } label: {
                    Text(label)
                        .font(RemoFont.labelLarge)
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(mode == value ? RemoStyle.onGreenContainer : RemoStyle.inkSecondary)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 30)
                        .background(mode == value ? RemoStyle.greenContainer : .clear, in: Capsule())
                        .contentShape(TapArea())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(mode == value ? .isSelected : [])
            }
        }
        .padding(3)
        .background(RemoStyle.surface, in: Capsule())
        .shadow(color: .black.opacity(0.18), radius: 3, y: 1.5)
    }
}

private struct AllPlacesHeader: View {
    @Binding var period: PlacePeriod

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                title
                Spacer(minLength: 0)
                periods
            }
            VStack(alignment: .leading, spacing: 8) {
                title
                periods
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 20)
        .padding(.trailing, 16)
        .frame(minHeight: 56)
    }

    private var title: some View {
        Text("滞在した場所").font(RemoFont.title).foregroundStyle(RemoStyle.ink).textLines(1)
    }

    private var periods: some View {
        HStack(spacing: 0) {
            ForEach(PlacePeriod.allCases) { value in
                Button { period = value } label: {
                    Text(value.label)
                        .font(RemoFont.labelMedium)
                        .foregroundStyle(period == value ? RemoStyle.onGreenContainer : RemoStyle.inkSecondary)
                        .textLines(1)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 28)
                        .background(period == value ? RemoStyle.greenContainer : .clear, in: Capsule())
                        .contentShape(TapArea())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(period == value ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RemoStyle.surfaceMuted, in: Capsule())
    }
}

private struct AllPlacesSummaryRow: View {
    let places: [AllTimeStayPlace]?
    let stays: [StaySummary]?
    let progress: (done: Int, total: Int)?

    var body: some View {
        HStack(spacing: 8) {
            if let places, let stays {
                if places.isEmpty {
                    Text("この期間の滞在はありません").font(RemoFont.bodyMedium).foregroundStyle(RemoStyle.inkTertiary)
                } else {
                    ChipRow {
                        SummaryChip(systemName: RemoGlyphName.place, tint: RemoStyle.green, text: "\(places.count)か所")
                        SummaryChip(systemName: "calendar", tint: RemoStyle.teal, text: "\(Set(stays.map { stayDayKey($0.startedAt) }).count)日")
                        SummaryChip(systemName: "clock.arrow.circlepath", tint: RemoStyle.amber, text: "滞在 \(stays.count)回")
                    }
                }
            } else {
                ProgressView().tint(RemoStyle.green)
                Text("過去の記録を集計しています…" + (progress.map { $0.total > 0 ? " \($0.done)/\($0.total)日" : "" } ?? ""))
                    .font(RemoFont.bodyMedium.monospacedDigit()).foregroundStyle(RemoStyle.inkSecondary)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 32)
        .padding(.horizontal, 20)
        .padding(.top, 2)
        .padding(.bottom, 12)
    }
}

private struct AllPlacesList: View {
    let places: [AllTimeStayPlace]
    let selectedPlaceID: String?
    @Binding var labels: [String: StayPlaceLabel]
    /// Changes when connectivity returns, so failed lookups run again.
    let labelRevision: Int
    let expanded: Bool
    let bottomPadding: CGFloat
    let onSelect: (AllTimeStayPlace) -> Void

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0).id("top")
                    if !places.isEmpty {
                        HStack {
                            SectionLabel("訪問回数の多い順")
                            Spacer()
                            Text("同じ場所はまとめています").font(RemoFont.labelMedium).foregroundStyle(RemoStyle.inkTertiary)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                        .padding(.bottom, 4)
                    }
                    ForEach(places) { place in
                        Button { onSelect(place) } label: {
                            AllTimePlaceRow(place: place, label: labels[place.id], selected: place.id == selectedPlaceID)
                        }
                        .buttonStyle(RowButtonStyle())
                        .accessibilityHint("訪問履歴を表示")
                        // Lazily resolved, so only places scrolled into view hit the geocoder.
                        .task(id: "\(place.id)@\(labelRevision)") {
                            guard labels[place.id] == nil, let label = await StayPlaceLabelResolver.label(for: place.coordinate) else { return }
                            labels[place.id] = label
                        }
                    }
                }
                .padding(.bottom, bottomPadding)
            }
            .scrollDisabled(!expanded)
            .scrollIndicators(.hidden)
            .onChange(of: expanded) { _, value in if !value { withAnimation { reader.scrollTo("top", anchor: .top) } } }
        }
    }
}

private struct AllTimePlaceRow: View {
    let place: AllTimeStayPlace
    let label: StayPlaceLabel?
    let selected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            IconBadge(systemName: RemoGlyphName.place, tint: RemoStyle.green, container: RemoStyle.greenContainer)
            VStack(alignment: .leading, spacing: 0) {
                Text(label?.primary ?? formatCoordinates(latitude: place.coordinate.latitude, longitude: place.coordinate.longitude))
                    .font(RemoFont.titleSmall).foregroundStyle(RemoStyle.ink).textLines(1)
                if let address = label?.address, address != label?.primary { RowSubtitle(text: address) }
                Text("\(place.visits.count)回 · \(place.dayCount)日 · 合計\(activityDurationLabel(place.totalDuration)) · 最終 \(formatDate(place.lastVisitedAt))")
                    .font(RemoFont.labelMedium.monospacedDigit())
                    .foregroundStyle(RemoStyle.inkTertiary)
                    .textLines(2)
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(RemoStyle.inkTertiary).frame(maxHeight: .infinity)
        }
        .padding(.leading, 20)
        .padding(.trailing, 16)
        .padding(.vertical, 8)
        .background(selected ? RemoStyle.greenContainer : .clear)
        .contentShape(Rectangle())
    }
}

private struct EmptyTimeline: View {
    let isCapturing: Bool

    var body: some View {
        VStack(spacing: 0) {
            IconBadge(systemName: "calendar.badge.exclamationmark", tint: RemoStyle.inkSecondary, container: RemoStyle.surfaceMuted, size: 56, iconSize: 28)
            Text("この日の記録はありません").font(RemoFont.titleSmall).foregroundStyle(RemoStyle.ink).padding(.top, 16)
            Text(isCapturing ? "移動や滞在、撮影した写真がここに並びます。" : "設定で位置情報の記録をオンにすると、移動や滞在がここに並びます。")
                .font(RemoFont.bodySmall)
                .foregroundStyle(RemoStyle.inkSecondary)
                .multilineTextAlignment(.center)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(32)
    }
}

/// Square photo thumbnail with a camera placeholder, video glyph and optional "+N" overlay.
struct PhotoThumbnail: View {
    let entry: LogEntry
    let asset: PHAsset?
    var overlay: String?
    var requestSize: CGFloat = 128
    @State private var image: UIImage?

    var body: some View {
        let isVideo = entry.mediaType == .video
        ZStack {
            RemoStyle.amberContainer
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "camera").font(.system(size: 17)).foregroundStyle(RemoStyle.amber)
            }
            if isVideo {
                Image(systemName: "play.circle").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                    .padding(4).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
            if let overlay {
                Color.black.opacity(0.45)
                Text(overlay).font(RemoFont.labelLarge.monospacedDigit()).foregroundStyle(.white)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: RemoRadius.small, style: .continuous))
        .accessibilityLabel(isVideo ? "動画" : "写真")
        .task(id: asset?.localIdentifier ?? entry.id) {
            image = if let asset {
                await PhotoLibraryStore.thumbnail(for: asset, size: CGSize(width: requestSize * 2, height: requestSize * 2))
            } else {
                await PhotoBackup.remoteThumbnail(eventID: entry.id)
            }
        }
    }
}
