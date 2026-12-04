import CoreLocation
import Foundation

let photoClusterRadiusMeters = 50.0
let photoLocationSuggestionWindow: TimeInterval = 15 * 60
private let maxDisplayAccuracyMeters = 100.0

struct PhotoCluster: Identifiable {
    let id: String
    let coordinate: CLLocationCoordinate2D
    var entries: [LogEntry]

    var photoCount: Int { entries.filter { $0.mediaType != .video }.reduce(0) { $0 + max(0, $1.photoCount) } }
    var videoCount: Int { entries.filter { $0.mediaType == .video }.reduce(0) { $0 + max(0, $1.photoCount) } }
}

/// `startOpacity` and `opacity` are the line's opacity at `from` and `to`. `endedAt` is when `to` was recorded.
struct RouteSegment: Identifiable {
    let id: String
    let from: CLLocationCoordinate2D
    let to: CLLocationCoordinate2D
    let gap: TimeInterval
    let opacity: Double
    let startOpacity: Double
    let endedAt: Date

    init(id: String, from: CLLocationCoordinate2D, to: CLLocationCoordinate2D, gap: TimeInterval, opacity: Double, startOpacity: Double? = nil, endedAt: Date = .distantPast) {
        self.id = id
        self.from = from
        self.to = to
        self.gap = gap
        self.opacity = opacity
        self.startOpacity = startOpacity ?? opacity
        self.endedAt = endedAt
    }
}

struct RawRouteSegment: Identifiable {
    let id: String
    let from: CLLocationCoordinate2D
    let to: CLLocationCoordinate2D
}

struct StayCluster: Identifiable {
    let id: String
    let coordinate: CLLocationCoordinate2D
    let startedAt: Date
    let endedAt: Date
    let duration: TimeInterval
    let entries: [CorrectedLocation]
    /// The named place the stay matched; its coordinate is the matched anchor's.
    var placeId: String? = nil
    /// Whether a `join_stay` correction made this stay.
    var corrected = false
}

struct StayPlace: Identifiable {
    let id: String
    let coordinate: CLLocationCoordinate2D
    let visits: [StayCluster]

    var visitCount: Int { visits.count }
    var totalDuration: TimeInterval { visits.reduce(0) { $0 + $1.duration } }
}

enum TimelineActivityKind: Equatable {
    case stay
    case movement
}

struct TimelineActivity: Identifiable {
    let id: String
    let kind: TimelineActivityKind
    let startedAt: Date
    let endedAt: Date
    let duration: TimeInterval
    var photos: [LogEntry]
    let coordinate: CLLocationCoordinate2D?
    let from: CLLocationCoordinate2D?
    let to: CLLocationCoordinate2D?
    let path: [CLLocationCoordinate2D]
    let distance: Double?
    let entries: [CorrectedLocation]
    /// Time inside a movement during which nothing was recorded.
    var untracked: TimeInterval = 0
    /// The named place a stay matched, and whether a correction made it.
    var placeId: String? = nil
    var corrected = false

    /// Whether a movement is a hole in the record rather than a recorded trip.
    var isMostlyUntracked: Bool { untracked > 0 && untracked * 2 >= duration }
}

struct CorrectedLocation {
    let entry: LogEntry
    let latitude: Double
    let longitude: Double
    let corrected: Bool
}

struct TimelineAnalysis {
    let correctedPositions: [CorrectedLocation]
    let correctedLocations: [CorrectedLocation]
    let stayClusters: [StayCluster]
}

/// What the user laid over the records of a day.
struct TimelineAdjustments {
    var corrections: [TimelineCorrection] = []
    /// Stays at a named place take the coordinate of the anchor they matched.
    var places: [NamedPlace] = []
}

struct TimelineRenderSnapshot {
    let analysis: TimelineAnalysis
    let displayLogs: [LogEntry]
    let photoClusters: [PhotoCluster]
    let stayPlaces: [StayPlace]
    let activities: [TimelineActivity]
    let routeSegments: [RouteSegment]
    let replay: RouteReplay?
    let mapCoordinates: [CLLocationCoordinate2D]

    init(logs: [LogEntry], corrections: [TimelineCorrection] = [], places: [NamedPlace] = []) {
        let analysis = analyzeTimeline(logs, adjustments: TimelineAdjustments(corrections: corrections, places: places))
        let displayLogs = displayPhotoLogs(logs, locations: analysis.correctedLocations)
        let photoClusters = clusterPhotoLogs(displayLogs)
        let stayPlaces = buildStayPlaces(from: analysis.stayClusters)
        let activities = buildTimelineActivities(displayLogs, analysis: analysis)
        let routeSegments = buildMovementSegments(analysis.correctedPositions, stays: analysis.stayClusters)
        self.analysis = analysis
        self.displayLogs = displayLogs
        self.photoClusters = photoClusters
        self.stayPlaces = stayPlaces
        self.activities = activities
        self.routeSegments = routeSegments
        self.replay = RouteReplay(routeSegments)
        self.mapCoordinates = analysis.correctedLocations.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
            + analysis.stayClusters.map(\.coordinate)
            + photoClusters.map(\.coordinate)
    }
}

struct PhotoLocationSuggestion {
    let latitude: Double
    let longitude: Double
    let timeDistance: TimeInterval
    let distanceFromOriginalMeters: Double?
    let previousID: String?
    let nextID: String?
}

private let maxCorrectionGap: TimeInterval = 15 * 60
private let maxReasonableSpeed = 80.0
private let minSpikeDistance = 250.0
private let localOutlierWindow = 2
private let localNeighborRadiusMeters = 100.0
private let minLocalSpikeDistanceMeters = 35.0
private let maxSpikeRunSamples = 2
// While moving, a stale fix can snap back to where the device was a moment
// ago. Such a fix lies far off the line between its neighbors.
private let movingSpikeMaxSpan: TimeInterval = 2 * 60
private let minMovingSpikeDistanceMeters = 200.0
// A coarse fix (cell tower / Wi-Fi) between two clearly better fixes adds
// nothing but error: its position is taken from the better fixes around it.
private let coarseFixMinAccuracyMeters = 50.0
private let coarseFixNeighborWindow: TimeInterval = 45
// Positioning can flip to a second source that reports a place the device
// left a moment ago, with a confident accuracy. The jump there is far faster
// than the device was actually travelling.
private let minSpeedSpikeDistanceMeters = 60.0
private let speedSpikeRatio = 3.0
private let speedSpikeMarginMps = 3.0
// On foot the same flip lands only a few dozen meters away, every half minute
// or so: one fix behind the fix before it or beyond the fix after it, where
// walking on would not have taken the device. Coarse fixes are left to the
// rules above; indoors they are often the correct ones.
private let walkingSpikeMaxSpeedMps = 3.0
private let minWalkingSpikeDistanceMeters = 30.0
private let walkingSpikeRatio = 2.0
private let walkingSpikeMarginMps = 1.5
// Walks are drawn through the weighted average of five fixes. Ten seconds
// apart, the fixes of seven recorded walks turned by more than 60 degrees at a
// quarter to half of them and made the line 17 to 43% longer than its average.
private let walkSmoothingReach = 2
private let walkSmoothingMaxGap: TimeInterval = 30
private let walkSmoothingMaxSpeedMps = 3.0
private let walkSmoothingMinAccuracyMeters = 5.0
private let walkSmoothingDefaultAccuracyMeters = 20.0
let stayClusterRadiusMeters = 80.0
// Keep detection strict, but tolerate building/station-sized GPS drift when
// grouping separate visits into a recurring place.
let stayPlaceRadiusMeters = 100.0
private let maxStayGap: TimeInterval = 15 * 60
private let minStaySamples = 3
private let minStayDuration: TimeInterval = 5 * 60
// Stationary capture can stop delivering samples for a long time (iOS only
// reports after 50m of movement). A gap that ends where it started is a stay.
private let maxStayBridgeGap: TimeInterval = 12 * 60 * 60
// Any brief departure that returns to the same place is treated as GPS noise.
private let maxStayExcursion: TimeInterval = 3 * 60
// Longer interruptions are kept inside the stay while they stay nearby.
private let stayDriftRadiusMeters = 200.0
// Indoor positioning often flips between two fixes a couple hundred meters
// apart (Wi-Fi vs. GPS). Neighboring stays without a real trip between them
// are one stay; the fixes are not precise enough to tell them apart.
private let stayMergeRadiusMeters = 200.0
private let stayMergeDriftRadiusMeters = 300.0
// Between neighboring stays, a few far fixes among nearby ones are noise; a
// real trip spends most of its samples away.
private let stayMergeMaxFarShare = 0.3
// A stay's coordinate is where its samples are densest, so a minority of
// flipped fixes does not pull it between two places.
private let stayCenterRadiusMeters = 50.0
private let stayCenterCandidates = 64
// A walk that turns around within the cluster radius is not a stay: 30m or
// more of headway (the fixes' own error at least) over 45 seconds to 2 minutes,
// in 70% of the fixes. In 85 recorded stays the share reached 65% once and
// stayed under 55% otherwise; the two walks taken for stays had 78% and 100%.
private let stayHeadwayMinWindow: TimeInterval = 45
private let stayHeadwayMaxWindow: TimeInterval = 2 * 60
private let stayHeadwayMeters = 30.0
private let stayHeadwayMaxShare = 0.7
private let stayHeadwayMinWindows = 8
// A "stay" whose own samples keep landing back at the neighboring stay never
// really left it: the device was flipping between fixes.
private let stayFlipRadiusMeters = 500.0
private let stayFlipShare = 0.2
// Revisit history only analyzes days that came near the place.
// The noise rules above exist for indoor fixes. A run of confident fixes
// that stays away from the place is the device actually leaving it.
private let departureMaxAccuracyMeters = 30.0
private let departureMinSamples = 6
private let departureMinDuration: TimeInterval = 2 * 60
// The detector takes in samples as far as its radius, so a stay would begin
// while the device is still walking up to the place and end after it left.
// Samples at either edge that are away from the final coordinate are movement.
private let stayEdgeRadiusMeters = 50.0
private let maxStayEdgeTrim: TimeInterval = 3 * 60
// A movement with no sample for this long was not recorded during that time.
let untrackedGap: TimeInterval = 10 * 60
private let stayHistorySearchRadiusMeters = 1000.0

private func distanceMeters(_ from: LogEntry, _ to: LogEntry) -> Double {
    guard let fromLatitude = from.latitude, let fromLongitude = from.longitude, let toLatitude = to.latitude, let toLongitude = to.longitude else { return .greatestFiniteMagnitude }
    let earthRadius = 6_371_000.0
    let latitudeDelta = (toLatitude - fromLatitude) * .pi / 180
    let longitudeDelta = (toLongitude - fromLongitude) * .pi / 180
    let fromLatitudeRadians = fromLatitude * .pi / 180
    let toLatitudeRadians = toLatitude * .pi / 180
    let value = sin(latitudeDelta / 2) * sin(latitudeDelta / 2) + sin(longitudeDelta / 2) * sin(longitudeDelta / 2) * cos(fromLatitudeRadians) * cos(toLatitudeRadians)
    return earthRadius * 2 * atan2(sqrt(value), sqrt(1 - value))
}

func distanceMeters(_ from: CLLocationCoordinate2D, _ to: CLLocationCoordinate2D) -> Double {
    let earthRadius = 6_371_000.0
    let latitudeDelta = (to.latitude - from.latitude) * .pi / 180
    let longitudeDelta = (to.longitude - from.longitude) * .pi / 180
    let fromLatitude = from.latitude * .pi / 180
    let toLatitude = to.latitude * .pi / 180
    let value = sin(latitudeDelta / 2) * sin(latitudeDelta / 2)
        + sin(longitudeDelta / 2) * sin(longitudeDelta / 2) * cos(fromLatitude) * cos(toLatitude)
    return earthRadius * 2 * atan2(sqrt(value), sqrt(1 - value))
}

private func median(_ values: [Double]) -> Double {
    values.sorted()[values.count / 2]
}

private func stableLocalAnchor(_ logs: [LogEntry], start: Int, end: Int, position: (Int) -> CLLocationCoordinate2D) -> CLLocationCoordinate2D? {
    guard start >= localOutlierWindow, end + localOutlierWindow < logs.count else { return nil }
    let window = Array(logs[(start - localOutlierWindow)...(end + localOutlierWindow)])
    guard zip(window, window.dropFirst()).allSatisfy({ pair in
        let gap = pair.1.startedAt.timeIntervalSince(pair.0.startedAt)
        return gap > 0 && gap <= maxCorrectionGap
    }) else { return nil }
    // Neighbors that are spikes themselves count where they were corrected to.
    let anchors = (Array((start - localOutlierWindow)..<start) + Array((end + 1)...(end + localOutlierWindow))).map(position)
    let coordinate = CLLocationCoordinate2D(
        latitude: median(anchors.map(\.latitude)),
        longitude: median(anchors.map(\.longitude)),
    )
    guard anchors.allSatisfy({ distanceMeters($0, coordinate) <= localNeighborRadiusMeters }) else { return nil }
    return coordinate
}

private func spikeThreshold(_ entry: LogEntry) -> Double {
    max(minLocalSpikeDistanceMeters, (entry.accuracyMeters ?? 0) * 2)
}

func locationLogs(_ logs: [LogEntry]) -> [LogEntry] {
    logs.filter { $0.source == .location && hasUsableCoordinates($0.latitude, $0.longitude) }
        .sorted { $0.startedAt < $1.startedAt }
}

func positionLogs(_ logs: [LogEntry]) -> [LogEntry] {
    logs.filter { ($0.source == .location || $0.source == .photo) && hasUsableCoordinates($0.latitude, $0.longitude) }
        .sorted { $0.startedAt < $1.startedAt }
}

func displayLocationLogs(_ logs: [LogEntry]) -> [LogEntry] {
    locationLogs(logs).filter { $0.accuracyMeters.map { $0 <= maxDisplayAccuracyMeters } ?? true }
}

private func displayPositionLogs(_ logs: [LogEntry]) -> [LogEntry] {
    positionLogs(logs).filter { $0.accuracyMeters.map { $0 <= maxDisplayAccuracyMeters } ?? true }
}

func suggestPhotoLocation(_ entry: LogEntry, from logs: [LogEntry]) -> PhotoLocationSuggestion? {
    guard entry.source == .photo else { return nil }
    let locations = correctedLocationLogs(logs)
    guard !locations.isEmpty else { return nil }
    let nextIndex = locations.firstIndex { $0.entry.startedAt >= entry.startedAt }
    let previous: CorrectedLocation?
    if let nextIndex = nextIndex {
        previous = nextIndex == 0 ? nil : locations[nextIndex - 1]
    } else {
        previous = locations.last
    }
    let next = nextIndex.map { locations[$0] }
    let previousDistance = previous.map { entry.startedAt.timeIntervalSince($0.entry.startedAt) } ?? .greatestFiniteMagnitude
    let nextDistance = next.map { $0.entry.startedAt.timeIntervalSince(entry.startedAt) } ?? .greatestFiniteMagnitude
    guard previousDistance <= photoLocationSuggestionWindow || nextDistance <= photoLocationSuggestionWindow else { return nil }

    let latitude: Double
    let longitude: Double
    let timeDistance: TimeInterval
    if let previous, let next, previous.entry.id != next.entry.id,
       previousDistance <= photoLocationSuggestionWindow,
       nextDistance <= photoLocationSuggestionWindow {
        let totalGap = next.entry.startedAt.timeIntervalSince(previous.entry.startedAt)
        let ratio = totalGap > 0 ? previousDistance / totalGap : 0
        latitude = previous.latitude + (next.latitude - previous.latitude) * ratio
        longitude = previous.longitude + (next.longitude - previous.longitude) * ratio
        timeDistance = min(previousDistance, nextDistance)
    } else {
        let nearest = previousDistance <= nextDistance ? previous : next
        guard let nearest else { return nil }
        latitude = nearest.latitude
        longitude = nearest.longitude
        timeDistance = min(previousDistance, nextDistance)
    }
    let original = (hasUsableCoordinates(entry.originalLatitude, entry.originalLongitude) ? (entry.originalLatitude!, entry.originalLongitude!) : nil)
        ?? (hasUsableCoordinates(entry.latitude, entry.longitude) ? (entry.latitude!, entry.longitude!) : nil)
    let distanceFromOriginalMeters = original.map { distanceMeters(CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1), CLLocationCoordinate2D(latitude: latitude, longitude: longitude)) }
    return PhotoLocationSuggestion(latitude: latitude, longitude: longitude, timeDistance: timeDistance, distanceFromOriginalMeters: distanceFromOriginalMeters, previousID: previous?.entry.id, nextID: next?.entry.id)
}

private func accuracyMeters(_ entry: LogEntry) -> Double {
    max(entry.accuracyMeters ?? 30, 10)
}

func isLikelyLocationOutlier(_ previous: LogEntry, _ current: LogEntry, _ next: LogEntry) -> Bool {
    let previousGap = current.startedAt.timeIntervalSince(previous.startedAt)
    let nextGap = next.startedAt.timeIntervalSince(current.startedAt)
    guard previousGap > 0, nextGap > 0, previousGap <= maxCorrectionGap, nextGap <= maxCorrectionGap else { return false }

    let distanceToPrevious = distanceMeters(previous, current)
    let distanceToNext = distanceMeters(current, next)
    let distanceBetweenNeighbors = distanceMeters(previous, next)
    let neighborAccuracy = max(accuracyMeters(previous), accuracyMeters(next))
    guard distanceBetweenNeighbors <= max(120, neighborAccuracy * 3) else { return false }

    let shortestJump = min(distanceToPrevious, distanceToNext)
    let largeJump = shortestJump >= max(minSpikeDistance, max(accuracyMeters(current) * 4, neighborAccuracy * 8))
    let highSpeed = distanceToPrevious / previousGap > maxReasonableSpeed || distanceToNext / nextGap > maxReasonableSpeed
    let lowConfidence = current.accuracyMeters.map { $0 >= 100 && shortestJump >= max(minSpikeDistance, $0 * 2) } ?? false
    return largeJump || (highSpeed && shortestJump >= minSpikeDistance) || lowConfidence
}

func correctedPositionLogs(_ logs: [LogEntry]) -> [CorrectedLocation] {
    let locations = displayPositionLogs(logs)
    var corrections: [Int: (latitude: Double, longitude: Double)] = [:]

    // Keep the stricter point-to-point test for very large isolated jumps.
    if locations.count >= 3 {
        for index in 1..<(locations.count - 1) {
            let previous = locations[index - 1]
            let entry = locations[index]
            let next = locations[index + 1]
            guard isLikelyLocationOutlier(previous, entry, next) else { continue }
            let totalGap = next.startedAt.timeIntervalSince(previous.startedAt)
            let ratio = entry.startedAt.timeIntervalSince(previous.startedAt) / totalGap
            corrections[index] = (
                latitude: previous.latitude! + (next.latitude! - previous.latitude!) * ratio,
                longitude: previous.longitude! + (next.longitude! - previous.longitude!) * ratio
            )
        }
    }

    func position(_ index: Int) -> CLLocationCoordinate2D {
        if let correction = corrections[index] { return CLLocationCoordinate2D(latitude: correction.latitude, longitude: correction.longitude) }
        return CLLocationCoordinate2D(latitude: locations[index].latitude!, longitude: locations[index].longitude!)
    }
    func interpolate(_ index: Int, _ before: Int, _ after: Int) -> (latitude: Double, longitude: Double) {
        let from = position(before)
        let to = position(after)
        let ratio = locations[index].startedAt.timeIntervalSince(locations[before].startedAt)
            / locations[after].startedAt.timeIntervalSince(locations[before].startedAt)
        return (
            latitude: from.latitude + (to.latitude - from.latitude) * ratio,
            longitude: from.longitude + (to.longitude - from.longitude) * ratio
        )
    }

    // Speed spikes: one or two fixes reached at a speed the surrounding path
    // rules out. Runs in order, so each fix is judged from an already cleaned
    // predecessor and a real fix is not blamed for the bad one before it. A
    // single fix is tried first: taking two at once would trust the fix after
    // them, which is the bad one when a real fix sits between two spikes.
    if locations.count >= 3 {
        for start in 1..<(locations.count - 1) {
            if corrections[start] != nil { continue }
            for length in 1...maxSpikeRunSamples {
                let end = start + length - 1
                let next = end + 1
                if next >= locations.count || (length > 1 && corrections[end] != nil) { continue }
                let previous = start - 1
                let totalGap = locations[next].startedAt.timeIntervalSince(locations[previous].startedAt)
                let entryGap = locations[start].startedAt.timeIntervalSince(locations[previous].startedAt)
                guard entryGap > 0, totalGap > 0, totalGap <= movingSpikeMaxSpan else { continue }
                let bypassSpeed = distanceMeters(position(previous), position(next)) / totalGap
                let entrySpeed = distanceMeters(
                    position(previous),
                    CLLocationCoordinate2D(latitude: locations[start].latitude!, longitude: locations[start].longitude!),
                ) / entryGap
                if entrySpeed < max(bypassSpeed * speedSpikeRatio, bypassSpeed + speedSpikeMarginMps) { continue }
                let run = Array(start...end)
                let interpolated = run.map { interpolate($0, previous, next) }
                let offPath = zip(run, interpolated).allSatisfy { index, point in
                    let entry = locations[index]
                    let deviation = distanceMeters(
                        CLLocationCoordinate2D(latitude: entry.latitude!, longitude: entry.longitude!),
                        CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude),
                    )
                    return deviation >= max(minSpeedSpikeDistanceMeters, (entry.accuracyMeters ?? 0) * 2)
                }
                guard offPath else { continue }
                for (index, point) in zip(run, interpolated) { corrections[index] = point }
                break
            }
        }
    }

    // A bad fix can be repeated for two samples. Treat a short excursion as a
    // spike only when both sides independently return to one stable cluster.
    if locations.count > localOutlierWindow * 2 {
        for start in localOutlierWindow..<(locations.count - localOutlierWindow) {
            if corrections[start] != nil { continue }
            for length in stride(from: maxSpikeRunSamples, through: 1, by: -1) {
                let end = start + length - 1
                if end + localOutlierWindow >= locations.count { continue }
                guard let anchor = stableLocalAnchor(locations, start: start, end: end, position: position) else { continue }
                let run = locations[start...end]
                guard run.allSatisfy({ entry in
                    guard let latitude = entry.latitude, let longitude = entry.longitude else { return false }
                    return distanceMeters(CLLocationCoordinate2D(latitude: latitude, longitude: longitude), anchor) >= spikeThreshold(entry)
                }) else { continue }
                let previous = locations[start - 1]
                let next = locations[end + 1]
                let totalGap = next.startedAt.timeIntervalSince(previous.startedAt)
                guard totalGap > 0 else { continue }
                for (offset, entry) in run.enumerated() {
                    let ratio = entry.startedAt.timeIntervalSince(previous.startedAt) / totalGap
                    corrections[start + offset] = (
                        latitude: previous.latitude! + (next.latitude! - previous.latitude!) * ratio,
                        longitude: previous.longitude! + (next.longitude! - previous.longitude!) * ratio
                    )
                }
                break
            }
        }
    }

    // Moving spikes: one or two fixes far off the path between their neighbors.
    if locations.count >= 3 {
        for start in 1..<(locations.count - 1) {
            for length in stride(from: maxSpikeRunSamples, through: 1, by: -1) {
                let end = start + length - 1
                guard end + 1 < locations.count else { continue }
                let run = Array(start...end)
                if run.contains(where: { corrections[$0] != nil }) { continue }
                let previous = locations[start - 1]
                let next = locations[end + 1]
                let totalGap = next.startedAt.timeIntervalSince(previous.startedAt)
                guard totalGap > 0, totalGap <= movingSpikeMaxSpan else { continue }
                let step = distanceMeters(previous, next)
                let interpolated = run.map { index in
                    let ratio = locations[index].startedAt.timeIntervalSince(previous.startedAt) / totalGap
                    return (
                        latitude: previous.latitude! + (next.latitude! - previous.latitude!) * ratio,
                        longitude: previous.longitude! + (next.longitude! - previous.longitude!) * ratio
                    )
                }
                let offPath = zip(run, interpolated).allSatisfy { index, point in
                    let entry = locations[index]
                    let deviation = distanceMeters(
                        CLLocationCoordinate2D(latitude: entry.latitude!, longitude: entry.longitude!),
                        CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude),
                    )
                    return deviation >= max(minMovingSpikeDistanceMeters, step * 2, (entry.accuracyMeters ?? 0) * 4)
                }
                guard offPath else { continue }
                for (index, point) in zip(run, interpolated) { corrections[index] = point }
                break
            }
        }
    }

    // Coarse fixes: replaced by the clearly better fixes right before and after.
    if locations.count >= 3 {
        for index in 1..<(locations.count - 1) {
            guard let accuracy = locations[index].accuracyMeters, accuracy >= coarseFixMinAccuracyMeters, corrections[index] == nil else { continue }
            let time = locations[index].startedAt
            func isBetter(_ other: Int) -> Bool { (locations[other].accuracyMeters ?? 30) <= accuracy / 2 }
            var before = index - 1
            while before >= 0, time.timeIntervalSince(locations[before].startedAt) <= coarseFixNeighborWindow, !isBetter(before) { before -= 1 }
            var after = index + 1
            while after < locations.count, locations[after].startedAt.timeIntervalSince(time) <= coarseFixNeighborWindow, !isBetter(after) { after += 1 }
            guard before >= 0, after < locations.count else { continue }
            guard time.timeIntervalSince(locations[before].startedAt) <= coarseFixNeighborWindow,
                  locations[after].startedAt.timeIntervalSince(time) <= coarseFixNeighborWindow,
                  locations[after].startedAt > locations[before].startedAt else { continue }
            corrections[index] = interpolate(index, before, after)
        }
    }

    // Walking spikes: runs last, so the fixes the rules above settled stay as they are.
    if locations.count >= 3 {
        for index in 1..<(locations.count - 1) {
            let accuracy = locations[index].accuracyMeters ?? 0
            if corrections[index] != nil || accuracy >= coarseFixMinAccuracyMeters { continue }
            let totalGap = locations[index + 1].startedAt.timeIntervalSince(locations[index - 1].startedAt)
            let entryGap = locations[index].startedAt.timeIntervalSince(locations[index - 1].startedAt)
            guard entryGap > 0, totalGap > entryGap, totalGap <= movingSpikeMaxSpan else { continue }
            let recorded = CLLocationCoordinate2D(latitude: locations[index].latitude!, longitude: locations[index].longitude!)
            let bypass = distanceMeters(position(index - 1), position(index + 1))
            let bypassSpeed = bypass / totalGap
            if bypassSpeed > walkingSpikeMaxSpeedMps { continue }
            let out = distanceMeters(position(index - 1), recorded)
            let back = distanceMeters(recorded, position(index + 1))
            if out * out + bypass * bypass >= back * back && back * back + bypass * bypass >= out * out { continue }
            if out / entryGap < max(bypassSpeed * walkingSpikeRatio, bypassSpeed + walkingSpikeMarginMps) { continue }
            let interpolated = interpolate(index, index - 1, index + 1)
            let deviation = distanceMeters(recorded, CLLocationCoordinate2D(latitude: interpolated.latitude, longitude: interpolated.longitude))
            if deviation < max(minWalkingSpikeDistanceMeters, accuracy) { continue }
            corrections[index] = interpolated
        }
    }

    return locations.enumerated().map { index, entry in
        guard let correction = corrections[index] else {
            return CorrectedLocation(entry: entry, latitude: entry.latitude!, longitude: entry.longitude!, corrected: false)
        }
        return CorrectedLocation(entry: entry, latitude: correction.latitude, longitude: correction.longitude, corrected: true)
    }
}

func correctedLocationLogs(_ logs: [LogEntry]) -> [CorrectedLocation] {
    correctedPositionLogs(logs.filter { $0.source == .location })
}

private func displayPhotoLogs(_ logs: [LogEntry], locations: [CorrectedLocation]) -> [LogEntry] {
    logs.map { entry in
        guard entry.source == .photo,
              entry.photoLocationAutoPlacementDisabled != true,
              entry.locationSource != .inferred,
              entry.locationSource != .manual,
              entry.locationSource != .removed,
              let suggestion = suggestPhotoLocationFromLocations(entry, locations: locations)
        else { return entry }

        var displayed = entry
        displayed.latitude = suggestion.latitude
        displayed.longitude = suggestion.longitude
        displayed.originalLatitude = entry.originalLatitude ?? entry.latitude
        displayed.originalLongitude = entry.originalLongitude ?? entry.longitude
        displayed.isAutoPlaced = true
        return displayed
    }
}

func displayPhotoLogs(_ logs: [LogEntry]) -> [LogEntry] {
    displayPhotoLogs(logs, locations: correctedLocationLogs(logs))
}

private func suggestPhotoLocationFromLocations(_ entry: LogEntry, locations: [CorrectedLocation]) -> PhotoLocationSuggestion? {
    guard entry.source == .photo else { return nil }
    let nextIndex = locations.firstIndex { $0.entry.startedAt >= entry.startedAt }
    let previous = nextIndex.map { $0 == 0 ? nil : locations[$0 - 1] } ?? locations.last
    let next = nextIndex.map { locations[$0] }
    let previousDistance = previous.map { entry.startedAt.timeIntervalSince($0.entry.startedAt) } ?? .greatestFiniteMagnitude
    let nextDistance = next.map { $0.entry.startedAt.timeIntervalSince(entry.startedAt) } ?? .greatestFiniteMagnitude
    guard previousDistance <= photoLocationSuggestionWindow || nextDistance <= photoLocationSuggestionWindow else { return nil }
    if let previous, let next, previous.entry.id != next.entry.id,
       previousDistance <= photoLocationSuggestionWindow, nextDistance <= photoLocationSuggestionWindow {
        let totalGap = next.entry.startedAt.timeIntervalSince(previous.entry.startedAt)
        let ratio = totalGap > 0 ? previousDistance / totalGap : 0
        return PhotoLocationSuggestion(latitude: previous.latitude + (next.latitude - previous.latitude) * ratio, longitude: previous.longitude + (next.longitude - previous.longitude) * ratio, timeDistance: min(previousDistance, nextDistance), distanceFromOriginalMeters: nil, previousID: previous.entry.id, nextID: next.entry.id)
    }
    guard let nearest = previousDistance <= nextDistance ? previous : next else { return nil }
    return PhotoLocationSuggestion(latitude: nearest.latitude, longitude: nearest.longitude, timeDistance: min(previousDistance, nextDistance), distanceFromOriginalMeters: nil, previousID: previous?.entry.id, nextID: next?.entry.id)
}

func correctedLogEntries(_ logs: [LogEntry]) -> [LogEntry] {
    let correctedByID = Dictionary(uniqueKeysWithValues: correctedLocationLogs(logs).map { ($0.entry.id, $0) })
    return logs.map { entry in
        guard let corrected = correctedByID[entry.id] else { return entry }
        return LogEntry(id: entry.id, startedAt: entry.startedAt, latitude: corrected.latitude, longitude: corrected.longitude, accuracyMeters: entry.accuracyMeters, mediaType: entry.mediaType, photoCount: entry.photoCount, source: entry.source, updatedAt: entry.updatedAt)
    }
}

func clusterPhotoLogs(_ logs: [LogEntry]) -> [PhotoCluster] {
    let photos = logs
        .filter { $0.source == .photo && hasUsableCoordinates($0.latitude, $0.longitude) }
        .sorted { $0.startedAt < $1.startedAt }
    var clusters: [PhotoCluster] = []

    for entry in photos {
        guard let latitude = entry.latitude, let longitude = entry.longitude else { continue }
        let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        if let index = clusters.firstIndex(where: { distanceMeters($0.coordinate, coordinate) <= photoClusterRadiusMeters }) {
            clusters[index].entries.append(entry)
        } else {
            clusters.append(PhotoCluster(id: "photo-cluster:\(entry.id)", coordinate: coordinate, entries: [entry]))
        }
    }
    return clusters
}

private let routeStartOpacity = 0.25
private let routeEndOpacity = 0.95

/// The day's route fades in from its first point to its last, measured along
/// the drawn line, so every day uses the full range and the line reads as
/// going from faint to strong.
func routeOpacity(travelled: Double, total: Double) -> Double {
    guard total > 0 else { return routeEndOpacity }
    let progress = min(1, max(0, travelled / total))
    return routeStartOpacity + (routeEndOpacity - routeStartOpacity) * progress
}

func buildRawRouteSegments(_ logs: [LogEntry]) -> [RawRouteSegment] {
    let locations = positionLogs(logs)
    return zip(locations, locations.dropFirst()).enumerated().map { index, pair in
        RawRouteSegment(
            id: "raw-segment:\(index)",
            from: CLLocationCoordinate2D(latitude: pair.0.latitude!, longitude: pair.0.longitude!),
            to: CLLocationCoordinate2D(latitude: pair.1.latitude!, longitude: pair.1.longitude!),
        )
    }
}

private extension CorrectedLocation {
    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
}

private func locationCenter(_ locations: [CorrectedLocation]) -> CLLocationCoordinate2D {
    CLLocationCoordinate2D(latitude: median(locations.map(\.latitude)), longitude: median(locations.map(\.longitude)))
}

/// Keeps values sorted so the upper median matches `median` without re-sorting.
private struct SortedValues {
    private var values: [Double] = []

    mutating func add(_ value: Double) {
        var low = 0, high = values.count
        while low < high {
            let middle = (low + high) / 2
            if values[middle] <= value { low = middle + 1 } else { high = middle }
        }
        values.insert(value, at: low)
    }

    var median: Double { values[values.count / 2] }
}

/// The per-axis median of a growing set of locations.
private struct MedianCenter {
    private var latitudes = SortedValues()
    private var longitudes = SortedValues()

    init(_ locations: [CorrectedLocation] = []) { addAll(locations) }

    mutating func addAll(_ locations: [CorrectedLocation]) {
        for location in locations {
            latitudes.add(location.latitude)
            longitudes.add(location.longitude)
        }
    }

    var value: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitudes.median, longitude: longitudes.median) }
}

/// Indoor fixes wander as far as their reported accuracy, so allow that much.
private func stayRadiusMeters(_ location: CorrectedLocation) -> Double {
    max(stayClusterRadiusMeters, min(location.entry.accuracyMeters ?? 0, maxDisplayAccuracyMeters))
}

private func isStayRun(_ run: [CorrectedLocation]) -> Bool {
    run.count >= minStaySamples && run[run.count - 1].entry.startedAt.timeIntervalSince(run[0].entry.startedAt) >= minStayDuration
}

/// Split samples into maximal runs whose points stay close to each other.
private func nearbyRuns(_ locations: [CorrectedLocation]) -> [[CorrectedLocation]] {
    var runs: [[CorrectedLocation]] = []
    var current: [CorrectedLocation] = []
    var center = MedianCenter()
    for location in locations {
        if let previous = current.last {
            let gap = location.entry.startedAt.timeIntervalSince(previous.entry.startedAt)
            let radius = stayRadiusMeters(location)
            let nearby = distanceMeters(previous.coordinate, location.coordinate) <= radius
                && distanceMeters(center.value, location.coordinate) <= radius
            if gap >= 0, gap <= maxStayGap, nearby {
                current.append(location)
                center.addAll([location])
                continue
            }
            runs.append(current)
        }
        current = [location]
        center = MedianCenter(current)
    }
    if !current.isEmpty { runs.append(current) }
    return runs
}

/// Whether the samples between two runs at the same place are noise rather
/// than a real departure: a plain data gap, a brief excursion, or a drift
/// that never went far.
private func isStayInterruption(before: CorrectedLocation, after: CorrectedLocation, between: [CorrectedLocation], center: CLLocationCoordinate2D) -> Bool {
    let gap = after.entry.startedAt.timeIntervalSince(before.entry.startedAt)
    if gap > maxStayBridgeGap { return false }
    if gap <= maxStayExcursion { return true }
    return between.allSatisfy { distanceMeters(center, $0.coordinate) <= stayDriftRadiusMeters } && !isConfidentDeparture(between, center: center)
}

/// Whether `samples` hold a sustained run of accurate fixes away from
/// `center`. Indoor flips come back between fixes or report a coarse accuracy.
private func isConfidentDeparture(_ samples: [CorrectedLocation], center: CLLocationCoordinate2D) -> Bool {
    var count = 0
    var startedAt = Date.distantPast
    for location in samples {
        let distance = distanceMeters(center, location.coordinate)
        if distance <= stayClusterRadiusMeters {
            count = 0
            continue
        }
        guard let accuracy = location.entry.accuracyMeters, accuracy <= departureMaxAccuracyMeters,
              distance > stayClusterRadiusMeters + accuracy else { continue }
        if count == 0 { startedAt = location.entry.startedAt }
        count += 1
        if count >= departureMinSamples && location.entry.startedAt.timeIntervalSince(startedAt) >= departureMinDuration { return true }
    }
    return false
}

/// The looser test between two detected stays: mostly nearby fixes, or fixes
/// that keep flipping back to the place, are noise rather than a trip.
private func isNoiseBetweenStays(before: CorrectedLocation, after: CorrectedLocation, between: [CorrectedLocation], center: CLLocationCoordinate2D) -> Bool {
    if isStayInterruption(before: before, after: after, between: between, center: center) { return true }
    if after.entry.startedAt.timeIntervalSince(before.entry.startedAt) > maxStayBridgeGap { return false }
    if isConfidentDeparture(between, center: center) { return false }
    let far = between.filter { distanceMeters(center, $0.coordinate) > stayMergeDriftRadiusMeters }.count
    return far <= Int(Double(between.count) * stayMergeMaxFarShare) || returningShare(between, center: center) >= stayFlipShare
}

/// The median of the samples around the densest sample.
private func stayCenter(_ locations: [CorrectedLocation]) -> CLLocationCoordinate2D {
    let step = max(1, locations.count / stayCenterCandidates)
    var densest = locations[0]
    var densestCount = -1
    for index in stride(from: 0, to: locations.count, by: step) {
        let candidate = locations[index]
        let count = locations.filter { distanceMeters(candidate.coordinate, $0.coordinate) <= stayCenterRadiusMeters }.count
        if count > densestCount {
            densest = candidate
            densestCount = count
        }
    }
    return locationCenter(locations.filter { distanceMeters(densest.coordinate, $0.coordinate) <= stayCenterRadiusMeters })
}

/// Whether the samples stop somewhere. Walking a short way out and back keeps
/// every fix within the cluster radius too, but the fixes keep making headway:
/// most of them are a walk away from the fix taken a minute earlier. Someone
/// who stays moves about now and then, and a jumping fix moves back.
private func isSettled(_ core: [CorrectedLocation]) -> Bool {
    var windows = 0
    var moving = 0
    var to = 0
    for from in core.indices {
        let time = core[from].entry.startedAt
        while to < core.count && core[to].entry.startedAt.timeIntervalSince(time) < stayHeadwayMinWindow { to += 1 }
        if to >= core.count { break }
        if core[to].entry.startedAt.timeIntervalSince(time) > stayHeadwayMaxWindow { continue }
        windows += 1
        let error = (core[from].entry.accuracyMeters ?? 0) + (core[to].entry.accuracyMeters ?? 0)
        if distanceMeters(core[from].coordinate, core[to].coordinate) >= max(stayHeadwayMeters, error) { moving += 1 }
    }
    return windows < stayHeadwayMinWindows || Double(moving) < Double(windows) * stayHeadwayMaxShare
}

private struct StaySpan {
    var core: [CorrectedLocation]
    let start: Int
    var end: Int
}

/// Share of samples recorded at `center`.
private func returningShare(_ samples: [CorrectedLocation], center: CLLocationCoordinate2D) -> Double {
    guard !samples.isEmpty else { return 0 }
    // Spike correction moves an isolated returning fix onto its neighbors, so
    // count the recorded coordinates here.
    let returning = samples.filter { location in
        distanceMeters(center, CLLocationCoordinate2D(latitude: location.entry.latitude!, longitude: location.entry.longitude!)) <= stayClusterRadiusMeters
    }.count
    return Double(returning) / Double(samples.count)
}

/// Whether `stay` keeps returning to `center` while it records fixes elsewhere.
private func isFlippedStay(_ stay: StaySpan, center: CLLocationCoordinate2D, locations: [CorrectedLocation]) -> Bool {
    returningShare(Array(locations[stay.start...stay.end]), center: center) >= stayFlipShare
}

/// Join neighboring stays that have no real trip between them.
private func mergeNearbyStays(_ stays: [StaySpan], locations: [CorrectedLocation]) -> [StaySpan] {
    var merged: [StaySpan] = []
    var center: CLLocationCoordinate2D?
    for stay in stays {
        if let previous = merged.last, let previousCenter = center {
            let between = Array(locations[(previous.end + 1)..<stay.start])
            let stayCenterValue = stayCenter(stay.core)
            let distance = distanceMeters(previousCenter, stayCenterValue)
            let sameStay = distance <= stayMergeRadiusMeters
                || (distance <= stayFlipRadiusMeters
                    && (isFlippedStay(stay, center: previousCenter, locations: locations) || isFlippedStay(previous, center: stayCenterValue, locations: locations)))
            // Accurate fixes that stay away are a second place nearby, not a flip.
            let separatePlace = isConfidentDeparture(Array(locations[stay.start...stay.end]), center: previousCenter)
            if sameStay, !separatePlace, isNoiseBetweenStays(before: locations[previous.end], after: locations[stay.start], between: between, center: previousCenter) {
                merged[merged.count - 1].core += stay.core
                merged[merged.count - 1].end = stay.end
                center = stayCenter(merged[merged.count - 1].core)
                continue
            }
        }
        merged.append(stay)
        center = stayCenter(stay.core)
    }
    return merged
}

/// Drop the approach and the departure from the ends of a stay.
private func trimStayEdges(_ stay: StaySpan, center: CLLocationCoordinate2D, locations: [CorrectedLocation]) -> ClosedRange<Int> {
    func isAway(_ index: Int) -> Bool {
        distanceMeters(center, locations[index].coordinate)
            > max(stayEdgeRadiusMeters, min(locations[index].entry.accuracyMeters ?? 0, maxDisplayAccuracyMeters))
    }
    func time(_ index: Int) -> Date { locations[index].entry.startedAt }
    // The first and last sample of the day have no movement to hand samples to.
    var start = stay.start
    while start > 0, start < stay.end, isAway(start), time(start + 1).timeIntervalSince(time(stay.start)) <= maxStayEdgeTrim { start += 1 }
    var end = stay.end
    while end < locations.count - 1, end > start, isAway(end), time(stay.end).timeIntervalSince(time(end - 1)) <= maxStayEdgeTrim { end -= 1 }
    // A stop shorter than a stay once the walk up to it is taken off is still
    // shown, but without that walk: kept, it would be drawn as a straight line.
    return end - start + 1 >= minStaySamples ? start...end : stay.start...stay.end
}

private func correctedStayClusters(_ locations: [CorrectedLocation]) -> [StayCluster] {
    let runs = nearbyRuns(locations)
    let runCenters = runs.map(locationCenter)
    var runStarts: [Int] = []
    var offset = 0
    for run in runs {
        runStarts.append(offset)
        offset += run.count
    }
    var stays: [StaySpan] = []

    var index = 0
    while index < runs.count {
        // `core` holds the samples at the place; the span also covers the noisy
        // samples in between so they are hidden from the movement line.
        var core = runs[index]
        let first = index
        let start = runStarts[index]
        var end = start + runs[index].count - 1
        index += 1
        var coreCenter = MedianCenter(core)
        var center = coreCenter.value
        var between: [CorrectedLocation] = []
        for next in index..<runs.count {
            let run = runs[next]
            let last = core[core.count - 1]
            if distanceMeters(center, runCenters[next]) <= stayClusterRadiusMeters {
                guard isStayInterruption(before: last, after: run[0], between: between, center: center) else { break }
                core += run
                end = runStarts[next] + run.count - 1
                coreCenter.addAll(run)
                center = coreCenter.value
                between.removeAll()
                index = next + 1
                continue
            }
            // Another stay, or a departure that can no longer count as an interruption.
            if isStayRun(run) { break }
            between += run
            let elapsed = run[run.count - 1].entry.startedAt.timeIntervalSince(last.entry.startedAt)
            if elapsed > maxStayBridgeGap
                || (elapsed > maxStayExcursion && run.contains { distanceMeters(center, $0.coordinate) > stayDriftRadiusMeters }) { break }
        }
        guard isStayRun(core) else { continue }
        if isSettled(core) {
            stays.append(StaySpan(core: core, start: start, end: end))
        } else {
            // The runs it took in may still be stays of their own.
            index = first + 1
        }
    }

    return mergeNearbyStays(stays, locations: locations).enumerated().map { index, stay in
        let center = stayCenter(stay.core)
        let entries = Array(locations[trimStayEdges(stay, center: center, locations: locations)])
        let startedAt = entries[0].entry.startedAt
        let endedAt = entries[entries.count - 1].entry.startedAt
        return StayCluster(
            id: "stay:\(startedAt.timeIntervalSince1970):\(index)",
            coordinate: center,
            startedAt: startedAt,
            endedAt: endedAt,
            duration: max(0, endedAt.timeIntervalSince(startedAt)),
            entries: entries,
        )
    }
}

func buildStayClusters(_ logs: [LogEntry]) -> [StayCluster] {
    // Stay detection intentionally uses quality-filtered, corrected locations;
    // raw coordinate records are never used for stay detection.
    correctedStayClusters(correctedPositionLogs(logs))
}

/// The positions with the walked parts of the route evened out. On foot a fix
/// is as far off as the device gets between two fixes, so the recorded line
/// zigzags along the street. Each fix outside a stay is drawn at the average of
/// itself and up to two fixes on either side, the accurate and the near ones
/// counting most. Both ends of a walk, the fixes next to a hole in the record
/// and anything faster than walking keep their place.
private func smoothedWalks(_ positions: [CorrectedLocation], stays: [StayCluster]) -> [CorrectedLocation] {
    let inStay = Set(stays.flatMap { $0.entries.map { $0.entry.id } })
    // Whether the fixes from `index - reach` to `index + reach` are one stretch of walking.
    func isWalk(_ index: Int, _ reach: Int) -> Bool {
        let from = index - reach
        let to = index + reach
        guard from >= 0, to < positions.count else { return false }
        for other in from...to {
            if inStay.contains(positions[other].entry.id) { return false }
            if other > from {
                let gap = positions[other].entry.startedAt.timeIntervalSince(positions[other - 1].entry.startedAt)
                if !(gap > 0 && gap <= walkSmoothingMaxGap) { return false }
            }
        }
        let seconds = positions[to].entry.startedAt.timeIntervalSince(positions[from].entry.startedAt)
        return distanceMeters(positions[from].coordinate, positions[to].coordinate) <= walkSmoothingMaxSpeedMps * seconds
    }
    return positions.enumerated().map { index, location in
        let reach = isWalk(index, walkSmoothingReach) ? walkSmoothingReach : isWalk(index, 1) ? 1 : 0
        guard reach > 0 else { return location }
        var latitude = 0.0
        var longitude = 0.0
        var total = 0.0
        for other in (index - reach)...(index + reach) {
            let error = max(walkSmoothingMinAccuracyMeters, positions[other].entry.accuracyMeters ?? walkSmoothingDefaultAccuracyMeters)
            let weight = Double(walkSmoothingReach + 1 - abs(other - index)) / (error * error)
            latitude += positions[other].latitude * weight
            longitude += positions[other].longitude * weight
            total += weight
        }
        return CorrectedLocation(entry: location.entry, latitude: latitude / total, longitude: longitude / total, corrected: location.corrected)
    }
}

// MARK: - Corrections and named places

/// Live corrections, oldest first: a newer correction is applied later and wins.
private func activeCorrections(_ corrections: [TimelineCorrection]) -> [TimelineCorrection] {
    corrections
        .filter { !$0.deleted && $0.endedAt >= $0.startedAt }
        .sorted { first, second in
            if first.createdAt != second.createdAt { return first.createdAt < second.createdAt }
            return first.id < second.id
        }
}

private func milliseconds(_ date: Date) -> Int64 {
    Int64((date.timeIntervalSince1970 * 1000).rounded())
}

/// The records without the location samples an `exclude` correction covers. Photos are kept.
func withoutExcludedSamples(_ logs: [LogEntry], corrections: [TimelineCorrection]) -> [LogEntry] {
    let excludes = corrections.filter { $0.kind == .exclude && !$0.deleted }
    guard !excludes.isEmpty else { return logs }
    return logs.filter { entry in
        guard entry.source == .location else { return true }
        return !excludes.contains { entry.startedAt >= $0.startedAt && entry.startedAt <= $0.endedAt }
    }
}

private func stayFromPositions(_ members: [CorrectedLocation]) -> StayCluster {
    let startedAt = members[0].entry.startedAt
    let endedAt = members[members.count - 1].entry.startedAt
    return StayCluster(
        id: "",
        coordinate: stayCenter(members),
        startedAt: startedAt,
        endedAt: endedAt,
        duration: max(0, endedAt.timeIntervalSince(startedAt)),
        entries: members,
        corrected: true,
    )
}

/// Applies `join_stay` and `not_stay` to the detected stays, oldest correction
/// first. A join takes in every stay it overlaps and covers their union with
/// its own range, so it keeps working when detection later moves a stay's
/// edges; the positions in that span become one stay. `not_stay` drops the
/// stays that lie at least half inside its range, which leaves their positions
/// to the movement around them. Ids are given again in time order.
private func applyStayCorrections(_ stays: [StayCluster], positions: [CorrectedLocation], corrections: [TimelineCorrection]) -> [StayCluster] {
    var result = stays
    var changed = false
    for correction in corrections {
        switch correction.kind {
        case .notStay:
            result = result.filter { stay in
                let start = stay.startedAt
                let end = stay.endedAt
                let overlap = min(end, correction.endedAt).timeIntervalSince(max(start, correction.startedAt))
                if end <= start { return !(start >= correction.startedAt && start <= correction.endedAt) }
                return overlap * 2 < end.timeIntervalSince(start)
            }
            changed = true
        case .joinStay:
            var spanStart = correction.startedAt
            var spanEnd = correction.endedAt
            var kept: [StayCluster] = []
            for stay in result {
                if stay.startedAt <= correction.endedAt && stay.endedAt >= correction.startedAt {
                    spanStart = min(spanStart, stay.startedAt)
                    spanEnd = max(spanEnd, stay.endedAt)
                } else {
                    kept.append(stay)
                }
            }
            let members = positions.filter { $0.entry.startedAt >= spanStart && $0.entry.startedAt <= spanEnd }
            if members.isEmpty { continue }
            result = kept + [stayFromPositions(members)]
            changed = true
        case .exclude:
            continue
        }
    }
    guard changed else { return stays }
    return result
        .sorted { $0.startedAt < $1.startedAt }
        .enumerated()
        .map { index, stay in
            StayCluster(
                id: "stay:\(stay.startedAt.timeIntervalSince1970):\(index)",
                coordinate: stay.coordinate,
                startedAt: stay.startedAt,
                endedAt: stay.endedAt,
                duration: stay.duration,
                entries: stay.entries,
                placeId: stay.placeId,
                corrected: stay.corrected,
            )
        }
}

/// Every anchor of a place, its own coordinate first.
func placeAnchors(_ place: NamedPlace) -> [PlaceAnchor] {
    [
        PlaceAnchor(latitude: place.latitude, longitude: place.longitude, radiusMeters: place.radiusMeters ?? defaultPlaceRadiusMeters),
    ] + (place.anchors ?? [])
}

struct PlaceMatch {
    let place: NamedPlace
    let anchor: PlaceAnchor
    let distanceMeters: Double
}

/// The named place at `coordinate`: of the anchors whose radius reaches the
/// point, the nearest one. Deleted places never match.
func matchPlace(_ places: [NamedPlace]?, _ coordinate: CLLocationCoordinate2D) -> PlaceMatch? {
    var best: PlaceMatch?
    for place in places ?? [] where !place.deleted {
        for anchor in placeAnchors(place) {
            let distance = distanceMeters(CLLocationCoordinate2D(latitude: anchor.latitude, longitude: anchor.longitude), coordinate)
            if distance <= anchor.radiusMeters, best == nil || distance < best!.distanceMeters {
                best = PlaceMatch(place: place, anchor: anchor, distanceMeters: distance)
            }
        }
    }
    return best
}

/// Stays at a named place are drawn at the anchor they matched.
private func snapStaysToPlaces(_ stays: [StayCluster], places: [NamedPlace]) -> [StayCluster] {
    guard !places.isEmpty else { return stays }
    return stays.map { stay in
        guard let match = matchPlace(places, stay.coordinate) else { return stay }
        var snapped = stay
        snapped = StayCluster(
            id: stay.id,
            coordinate: CLLocationCoordinate2D(latitude: match.anchor.latitude, longitude: match.anchor.longitude),
            startedAt: stay.startedAt,
            endedAt: stay.endedAt,
            duration: stay.duration,
            entries: stay.entries,
            placeId: match.place.id,
            corrected: stay.corrected,
        )
        return snapped
    }
}

/// Which stays are visits to the place at `target`: when `target` is at a
/// named place, the stays at that place (from any of its anchors); otherwise
/// the stays within `stayPlaceRadiusMeters`.
func visitFilter(target: CLLocationCoordinate2D, places: [NamedPlace]?) -> (Double, Double) -> Bool {
    if let place = matchPlace(places, target)?.place {
        return { latitude, longitude in
            matchPlace(places, CLLocationCoordinate2D(latitude: latitude, longitude: longitude))?.place.id == place.id
        }
    }
    return { latitude, longitude in
        let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        return matchPlace(places, coordinate) == nil && distanceMeters(coordinate, target) <= stayPlaceRadiusMeters
    }
}

// The automatic rules smooth spikes of one or two fixes. A longer run of fixes
// that jumps far away and straight back, faster than any trip, is left on the
// route; it is offered to the user (and AI tools) to exclude.
private let outlierMaxRun = 5
private let outlierMinDistanceMeters = 300.0
private let outlierMinSpeedMps = 30.0
private let outlierMaxNeighborGap: TimeInterval = 5 * 60
private let outlierMaxReturnShare = 0.5

struct OutlierCandidate {
    /// Both ends included: an `exclude` correction for this range removes the run.
    let startedAt: Date
    let endedAt: Date
    let eventIds: [String]
    /// The fix of the run farthest from the route.
    let latitude: Double
    let longitude: Double
    /// How far that fix lies from the nearer of the fixes around the run.
    let distanceMeters: Double
}

/// Runs of one to five location fixes outside any stay that leave the route by
/// at least 300m and come back, faster than 30m/s both ways, while the fixes
/// just before and after the run lie within half that distance of each other.
func findOutlierCandidates(_ analysis: TimelineAnalysis) -> [OutlierCandidate] {
    let locations = analysis.correctedLocations
    let inStay = Set(analysis.stayClusters.flatMap { $0.entries.map { $0.entry.id } })
    let times = locations.map { $0.entry.startedAt }
    var candidates: [OutlierCandidate] = []
    var before = 0
    while before < locations.count - 2 {
        for length in 1...outlierMaxRun {
            let after = before + length + 1
            if after >= locations.count { break }
            let run = Array(locations[(before + 1)..<after])
            if run.allSatisfy({ inStay.contains($0.entry.id) }) { continue }
            let outGap = times[before + 1].timeIntervalSince(times[before])
            let backGap = times[after].timeIntervalSince(times[after - 1])
            if outGap <= 0 || backGap <= 0 || outGap > outlierMaxNeighborGap || backGap > outlierMaxNeighborGap { continue }
            let from = locations[before].coordinate
            let to = locations[after].coordinate
            var farthest = run[0]
            var farthestDistance = -1.0
            var nearest = Double.greatestFiniteMagnitude
            for location in run {
                let distance = min(distanceMeters(from, location.coordinate), distanceMeters(location.coordinate, to))
                nearest = min(nearest, distance)
                if distance > farthestDistance {
                    farthest = location
                    farthestDistance = distance
                }
            }
            if nearest < outlierMinDistanceMeters { continue }
            if distanceMeters(from, run[0].coordinate) / outGap < outlierMinSpeedMps { continue }
            if distanceMeters(run[run.count - 1].coordinate, to) / backGap < outlierMinSpeedMps { continue }
            if distanceMeters(from, to) > nearest * outlierMaxReturnShare { continue }
            candidates.append(OutlierCandidate(
                startedAt: times[before + 1],
                endedAt: times[after - 1],
                eventIds: run.map { $0.entry.id },
                latitude: farthest.latitude,
                longitude: farthest.longitude,
                distanceMeters: farthestDistance,
            ))
            before = after - 1
            break
        }
        before += 1
    }
    return candidates
}

func analyzeTimeline(_ logs: [LogEntry], adjustments: TimelineAdjustments = TimelineAdjustments()) -> TimelineAnalysis {
    let corrections = activeCorrections(adjustments.corrections)
    let corrected = correctedPositionLogs(withoutExcludedSamples(logs, corrections: corrections))
    // Stays are detected on the corrected positions; smoothing only changes how the walks between them are drawn.
    let stayClusters = snapStaysToPlaces(applyStayCorrections(correctedStayClusters(corrected), positions: corrected, corrections: corrections), places: adjustments.places)
    let correctedPositions = smoothedWalks(corrected, stays: stayClusters)
    return TimelineAnalysis(
        correctedPositions: correctedPositions,
        correctedLocations: correctedPositions.filter { $0.entry.source == .location },
        stayClusters: stayClusters,
    )
}

/// Group separate stay intervals into recurring places for display.
func buildStayPlaces(_ logs: [LogEntry]) -> [StayPlace] {
    buildStayPlaces(from: buildStayClusters(logs))
}

func buildStayPlaces(from stays: [StayCluster]) -> [StayPlace] {
    var places: [StayPlace] = []
    for stay in stays {
        // Stays at one named place are one place, however far apart its anchors are.
        let nearest = places.enumerated().map { index, place -> (index: Int, distance: Double) in
            let distance: Double
            if stay.placeId != nil || place.visits.first?.placeId != nil {
                distance = place.visits.first?.placeId == stay.placeId ? 0 : .greatestFiniteMagnitude
            } else {
                distance = distanceMeters(place.coordinate, stay.coordinate)
            }
            return (index, distance)
        }.min { $0.distance < $1.distance }
        if let nearest, nearest.distance <= stayPlaceRadiusMeters {
            let place = places[nearest.index]
            let visits = place.visits + [stay]
            let coordinate = CLLocationCoordinate2D(
                latitude: median(visits.map { $0.coordinate.latitude }),
                longitude: median(visits.map { $0.coordinate.longitude }),
            )
            places[nearest.index] = StayPlace(id: place.id, coordinate: coordinate, visits: visits)
        } else {
            places.append(StayPlace(id: "stay-place:\(stay.id)", coordinate: stay.coordinate, visits: [stay]))
        }
    }
    return places.sorted {
        if $0.visitCount != $1.visitCount { return $0.visitCount > $1.visitCount }
        return ($0.visits.last?.startedAt ?? .distantPast) > ($1.visits.last?.startedAt ?? .distantPast)
    }
}

/// Every stay near one place across all recorded days, newest first.
struct StayVisitHistory {
    let visits: [StaySummary]
    let dayCount: Int
    let totalDuration: TimeInterval
}

/// Collect revisits to the place at `target`. Stays are detected per day,
/// exactly like the day timeline, so every visit matches what that day shows.
func buildStayVisitHistory(_ logs: [LogEntry], target: CLLocationCoordinate2D, places: [NamedPlace]? = nil, corrections: [TimelineCorrection] = [], calendar: Calendar = .current) -> StayVisitHistory {
    let days = Dictionary(grouping: logs) { calendar.startOfDay(for: $0.startedAt) }
    let isVisit = visitFilter(target: target, places: places)
    let visits = days.values
        .filter { entries in
            entries.contains { entry in
                guard let latitude = entry.latitude, let longitude = entry.longitude, hasUsableCoordinates(latitude, longitude) else { return false }
                return distanceMeters(CLLocationCoordinate2D(latitude: latitude, longitude: longitude), target) <= stayHistorySearchRadiusMeters
            }
        }
        .flatMap { analyzeTimeline($0, adjustments: TimelineAdjustments(corrections: corrections)).stayClusters }
        .filter { isVisit($0.coordinate.latitude, $0.coordinate.longitude) }
        .sorted { $0.startedAt > $1.startedAt }
    return stayVisitHistory(visits: visits.map(\.summary), calendar: calendar)
}

private struct TimelineNode {
    let stay: StayCluster?
    let location: CorrectedLocation?

    var startedAt: Date { stay?.startedAt ?? location!.entry.startedAt }
    var endedAt: Date { stay?.endedAt ?? location!.entry.startedAt }
    var coordinate: CLLocationCoordinate2D { stay?.coordinate ?? CLLocationCoordinate2D(latitude: location!.latitude, longitude: location!.longitude) }
}

/// Build the stay/movement intervals rendered in the map sheet.
func buildTimelineActivities(_ logs: [LogEntry], analysis: TimelineAnalysis? = nil) -> [TimelineActivity] {
    let resolvedAnalysis = analysis ?? analyzeTimeline(logs)
    let stays = resolvedAnalysis.stayClusters
    let stayEntryIDs = Set(stays.flatMap { $0.entries.map { $0.entry.id } })
    let nodes = (stays.map { TimelineNode(stay: $0, location: nil) } + resolvedAnalysis.correctedLocations
        .filter { !stayEntryIDs.contains($0.entry.id) }
        .map { TimelineNode(stay: nil, location: $0) })
        .sorted { first, second in
            if first.startedAt != second.startedAt { return first.startedAt < second.startedAt }
            return first.stay != nil && second.stay == nil
        }

    var activities: [TimelineActivity] = []
    for (index, node) in nodes.enumerated() {
        if index > 0 {
            let previous = nodes[index - 1]
            let duration = node.startedAt.timeIntervalSince(previous.endedAt)
            if duration > 0 {
                let movement = TimelineActivity(
                    id: "movement:\(previous.endedAt.timeIntervalSince1970):\(node.startedAt.timeIntervalSince1970):\(index)",
                    kind: .movement,
                    startedAt: previous.endedAt,
                    endedAt: node.startedAt,
                    duration: duration,
                    photos: [],
                    coordinate: nil,
                    from: previous.coordinate,
                    to: node.coordinate,
                    path: [previous.coordinate, node.coordinate],
                    distance: distanceMeters(previous.coordinate, node.coordinate),
                    entries: [],
                    untracked: duration >= untrackedGap ? duration : 0,
                )
                if let previousMovement = activities.last, previousMovement.kind == .movement,
                   previousMovement.endedAt == movement.startedAt {
                    activities[activities.count - 1] = TimelineActivity(
                        id: previousMovement.id,
                        kind: .movement,
                        startedAt: previousMovement.startedAt,
                        endedAt: movement.endedAt,
                        duration: previousMovement.duration + movement.duration,
                        photos: [],
                        coordinate: nil,
                        from: previousMovement.from,
                        to: movement.to,
                        path: previousMovement.path + Array(movement.path.dropFirst()),
                        distance: (previousMovement.distance ?? 0) + (movement.distance ?? 0),
                        entries: [],
                        untracked: previousMovement.untracked + movement.untracked,
                    )
                } else {
                    activities.append(movement)
                }
            }
        }
        if let stay = node.stay {
            activities.append(TimelineActivity(
                id: stay.id,
                kind: .stay,
                startedAt: stay.startedAt,
                endedAt: stay.endedAt,
                duration: stay.duration,
                photos: [],
                coordinate: stay.coordinate,
                from: nil,
                to: nil,
                path: [stay.coordinate],
                distance: nil,
                entries: stay.entries,
                placeId: stay.placeId,
                corrected: stay.corrected,
            ))
        }
    }

    // Location samples inside a stay's time range but outside the stay start a
    // movement that overlaps it, so boundaries do not always meet exactly.
    // After ordering (stable, like the other platforms), movements that end up
    // next to each other are one.
    let ordered = mergeAdjacentMovements(activities.enumerated()
        .sorted { $0.element.startedAt != $1.element.startedAt ? $0.element.startedAt < $1.element.startedAt : $0.offset < $1.offset }
        .map(\.element))
    var photosByActivity: [String: [LogEntry]] = [:]
    for activity in ordered {
        photosByActivity[activity.id] = []
    }
    for photo in logs.filter({ $0.source == .photo }).sorted(by: { $0.startedAt < $1.startedAt }) {
        let stay = ordered.first { activity in
            activity.kind == .stay && photo.startedAt >= activity.startedAt && photo.startedAt <= activity.endedAt
        }
        let movement = stay == nil ? ordered.first { activity in
            activity.kind == .movement && photo.startedAt >= activity.startedAt && photo.startedAt <= activity.endedAt
        } : nil
        if let activity = stay ?? movement { photosByActivity[activity.id, default: []].append(photo) }
    }
    return ordered.map { activity in
        var assigned = activity
        assigned.photos = photosByActivity[activity.id] ?? []
        return assigned
    }
}

/// Joins movements that are adjacent in time order into one movement.
func mergeAdjacentMovements(_ activities: [TimelineActivity]) -> [TimelineActivity] {
    var result: [TimelineActivity] = []
    for activity in activities {
        if let previous = result.last, previous.kind == .movement, activity.kind == .movement {
            let endedAt = max(previous.endedAt, activity.endedAt)
            result[result.count - 1] = TimelineActivity(
                id: previous.id,
                kind: .movement,
                startedAt: previous.startedAt,
                endedAt: endedAt,
                duration: max(0, endedAt.timeIntervalSince(previous.startedAt)),
                photos: previous.photos + activity.photos,
                coordinate: nil,
                from: previous.from,
                to: activity.endedAt > previous.endedAt ? activity.to : previous.to,
                path: previous.path + Array(activity.path.dropFirst()),
                distance: (previous.distance ?? 0) + (activity.distance ?? 0),
                entries: [],
                untracked: previous.untracked + activity.untracked,
            )
        } else {
            result.append(activity)
        }
    }
    return result
}

func stayCircleRadiusMeters(_ duration: TimeInterval) -> CLLocationDistance {
    min(75, 20 + sqrt(max(0, duration) / 60) * 6)
}

func stayTimeRange(_ stay: StayCluster) -> String {
    "\(formatTime(stay.startedAt)) – \(formatTime(stay.endedAt)) · \(elapsedStayLabel(stay.duration))"
}

func elapsedStayLabel(_ duration: TimeInterval) -> String {
    let minutes = max(1, Int((duration / 60).rounded()))
    let hours = minutes / 60
    let remainder = minutes % 60
    return hours > 0 ? "\(hours)時間\(remainder > 0 ? "\(remainder)分" : "")" : "\(minutes)分"
}

func buildMovementSegments(_ logs: [LogEntry], analysis: TimelineAnalysis? = nil) -> [RouteSegment] {
    let resolvedAnalysis = analysis ?? analyzeTimeline(logs)
    return buildMovementSegments(resolvedAnalysis.correctedPositions, stays: resolvedAnalysis.stayClusters)
}

private func buildMovementSegments(_ locations: [CorrectedLocation], stays: [StayCluster]) -> [RouteSegment] {
    let stayEntryIDs = Set(stays.flatMap { $0.entries.map { $0.entry.id } })
    let stayEndEntryIDs = Set(stays.compactMap { $0.entries.last?.entry.id })
    // Stationary samples are represented by the stay circle. Keep one
    // processed endpoint per stay so the movement line remains continuous
    // when the samples inside that stay are omitted.
    let routeLocations = locations.filter { !stayEntryIDs.contains($0.entry.id) || stayEndEntryIDs.contains($0.entry.id) }
    let pairs = Array(zip(routeLocations, routeLocations.dropFirst()))
    let coordinate = { (location: CorrectedLocation) in CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude) }
    let lengths = pairs.map { distanceMeters(coordinate($0.0), coordinate($0.1)) }
    let total = lengths.reduce(0, +)
    var travelled = 0.0
    return pairs.enumerated().map { index, pair in
        let startOpacity = routeOpacity(travelled: travelled, total: total)
        travelled += lengths[index]
        return RouteSegment(
            id: "segment:\(index)",
            from: coordinate(pair.0),
            to: coordinate(pair.1),
            gap: max(0, pair.1.entry.startedAt.timeIntervalSince(pair.0.entry.startedAt)),
            opacity: routeOpacity(travelled: travelled, total: total),
            startOpacity: startOpacity,
            endedAt: pair.1.entry.startedAt,
        )
    }
}

func buildRouteSegments(_ logs: [LogEntry]) -> [RouteSegment] {
    buildMovementSegments(logs)
}
