import CoreLocation
import Foundation

/// The part of a stay the all-time views need; cached per day.
struct StaySummary: Codable, Identifiable, Equatable {
    let id: String
    let latitude: Double
    let longitude: Double
    let startedAt: Date
    let endedAt: Date
    let duration: TimeInterval

    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
}

extension StayCluster {
    var summary: StaySummary {
        StaySummary(id: id, latitude: coordinate.latitude, longitude: coordinate.longitude, startedAt: startedAt, endedAt: endedAt, duration: duration)
    }
}

// Bump whenever stay detection or the cache layout changes so every cached
// day is recomputed.
let stayIndexVersion = 5

/// Derived, device-local cache of each past day's stays. It is never synced or
/// exported and can be dropped at any time: the database records which days
/// had a record written or removed, and those days are detected again.
/// `complete` is false while the first pass over every recorded day is still
/// running.
struct StayIndexCache: Codable, Equatable {
    var version = stayIndexVersion
    var timeZone: String
    var complete = false
    var days: [String: [StaySummary]] = [:]
}

extension StayIndexCache? {
    /// A stored cache is only usable with the same algorithm and time zone (day boundaries).
    func usable(for timeZone: String) -> StayIndexCache {
        guard let cache = self, cache.version == stayIndexVersion, cache.timeZone == timeZone else { return StayIndexCache(timeZone: timeZone) }
        return cache
    }
}

/// `yyyy-MM-dd` in the calendar's time zone, matching the day timeline's grouping.
func stayDayKey(_ date: Date, calendar: Calendar = .current) -> String {
    let components = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
}

/// The start of the day a `stayDayKey` names.
func stayDay(_ key: String, calendar: Calendar = .current) -> Date? {
    let parts = key.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
}

/// The stays of one day's records with the corrections laid over them. Named
/// places are left out: the cache holds the stays as detected, and the views
/// match them to the places when they are shown, so naming a place never
/// invalidates the cache.
func detectDayStays(_ entries: [LogEntry], corrections: [TimelineCorrection] = []) -> [StaySummary] {
    analyzeTimeline(entries, adjustments: TimelineAdjustments(corrections: corrections)).stayClusters.map(\.summary)
}

/// Detects the stays of `days` again, reading each day's records through
/// `loadDay`. Days from `today` on are skipped: today is still being recorded
/// and is never cached. Past days are stored in `cache` as they finish and
/// `onDay` is told, so a cancelled update keeps its work. Returns whether the
/// cache changed.
@discardableResult
func refreshStayIndex(
    cache: inout StayIndexCache,
    days: [String],
    today: String,
    corrections: [TimelineCorrection] = [],
    loadDay: (String) -> [LogEntry],
    onDay: (String) -> Void = { _ in },
    onProgress: (Int, Int) -> Void = { _, _ in },
) throws -> Bool {
    var changed = false
    for day in cache.days.keys where day >= today {
        cache.days[day] = nil
        changed = true
    }
    let stale = Array(Set(days.filter { $0 < today })).sorted()
    for (index, day) in stale.enumerated() {
        try Task.checkCancellation()
        let stays = detectDayStays(loadDay(day), corrections: corrections)
        cache.days[day] = stays.isEmpty ? nil : stays
        changed = true
        onDay(day)
        if index % 10 == 9 { onProgress(index + 1, stale.count) }
    }
    return changed
}

/// Every cached stay followed by today's, oldest first.
func allStays(_ cache: StayIndexCache, open: [StaySummary]) -> [StaySummary] {
    (cache.days.values.flatMap { $0 } + open).sorted { $0.startedAt < $1.startedAt }
}

/// A place built from every stay within `stayPlaceRadiusMeters` across all
/// days, or every stay at one named place.
struct AllTimeStayPlace: Identifiable, Equatable {
    let id: String
    /// The named place, when the stays matched one.
    let placeId: String?
    let coordinate: CLLocationCoordinate2D
    /// Newest first.
    let visits: [StaySummary]
    let dayCount: Int
    let totalDuration: TimeInterval
    let lastVisitedAt: Date

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.placeId == rhs.placeId && lhs.visits == rhs.visits && lhs.coordinate.latitude == rhs.coordinate.latitude && lhs.coordinate.longitude == rhs.coordinate.longitude
    }
}

// Grid cells are much larger than the join radius, so a place's median can
// drift from the cell it was filed under and still be found from a neighbor.
private let placeGridDegrees = 0.01

private final class PlaceBuilder {
    let id: String
    let placeId: String?
    var coordinate: CLLocationCoordinate2D
    private var latitudes: [Double] = []
    private var longitudes: [Double] = []
    private(set) var visits: [StaySummary] = []

    init(id: String, placeId: String? = nil, coordinate: CLLocationCoordinate2D) {
        self.id = id
        self.placeId = placeId
        self.coordinate = coordinate
    }

    func add(_ stay: StaySummary) {
        visits.append(stay)
        insertSorted(&latitudes, stay.latitude)
        insertSorted(&longitudes, stay.longitude)
        coordinate = CLLocationCoordinate2D(latitude: latitudes[latitudes.count / 2], longitude: longitudes[longitudes.count / 2])
    }

    /// A named place sits at its own coordinate, however far apart its anchors are.
    func addNamed(_ stay: StaySummary) {
        visits.append(stay)
    }

    private func insertSorted(_ values: inout [Double], _ value: Double) {
        var low = 0, high = values.count
        while low < high {
            let middle = (low + high) / 2
            if values[middle] <= value { low = middle + 1 } else { high = middle }
        }
        values.insert(value, at: low)
    }
}

private struct GridCell: Hashable {
    let row: Int
    let column: Int
}

/// Group every stay into places the same way the day timeline groups one day
/// (`buildStayPlaces`): each stay joins the nearest place within
/// `stayPlaceRadiusMeters`, and a place sits at the median of its visits. A
/// stay that matches a named place is grouped under it, at its coordinate.
func buildAllTimeStayPlaces(_ stays: [StaySummary], namedPlaces: [NamedPlace] = [], calendar: Calendar = .current) -> [AllTimeStayPlace] {
    var places: [PlaceBuilder] = []
    var named: [String: PlaceBuilder] = [:]
    var grid: [GridCell: [PlaceBuilder]] = [:]
    for stay in stays.sorted(by: { $0.startedAt < $1.startedAt }) {
        if let match = matchPlace(namedPlaces, stay.coordinate) {
            if let place = named[match.place.id] {
                place.addNamed(stay)
            } else {
                let place = PlaceBuilder(id: "named:\(match.place.id)", placeId: match.place.id, coordinate: CLLocationCoordinate2D(latitude: match.place.latitude, longitude: match.place.longitude))
                place.addNamed(stay)
                named[match.place.id] = place
                places.append(place)
            }
            continue
        }
        let cell = GridCell(row: Int(floor(stay.latitude / placeGridDegrees)), column: Int(floor(stay.longitude / placeGridDegrees)))
        var nearest: PlaceBuilder?
        var nearestDistance = Double.greatestFiniteMagnitude
        for rowOffset in -1...1 {
            for columnOffset in -1...1 {
                for place in grid[GridCell(row: cell.row + rowOffset, column: cell.column + columnOffset)] ?? [] {
                    let distance = distanceMeters(place.coordinate, stay.coordinate)
                    if distance < nearestDistance {
                        nearest = place
                        nearestDistance = distance
                    }
                }
            }
        }
        if let nearest, nearestDistance <= stayPlaceRadiusMeters {
            nearest.add(stay)
        } else {
            let place = PlaceBuilder(id: "place:\(stay.id)", coordinate: stay.coordinate)
            place.add(stay)
            places.append(place)
            grid[cell, default: []].append(place)
        }
    }
    return places.map { place in
        AllTimeStayPlace(
            id: place.id,
            placeId: place.placeId,
            coordinate: place.coordinate,
            visits: place.visits.reversed(),
            dayCount: Set(place.visits.map { stayDayKey($0.startedAt, calendar: calendar) }).count,
            totalDuration: place.visits.reduce(0) { $0 + $1.duration },
            lastVisitedAt: place.visits.last?.startedAt ?? .distantPast,
        )
    }.sorted {
        if $0.visits.count != $1.visits.count { return $0.visits.count > $1.visits.count }
        if $0.totalDuration != $1.totalDuration { return $0.totalDuration > $1.totalDuration }
        return $0.lastVisitedAt > $1.lastVisitedAt
    }
}

/// The same result as `buildStayVisitHistory`, read from already detected stays.
func stayVisitHistory(from stays: [StaySummary], target: CLLocationCoordinate2D, places: [NamedPlace]? = nil, calendar: Calendar = .current) -> StayVisitHistory {
    let isVisit = visitFilter(target: target, places: places)
    return stayVisitHistory(visits: stays.filter { isVisit($0.latitude, $0.longitude) }.sorted { $0.startedAt > $1.startedAt }, calendar: calendar)
}

/// Summary counts for visits that are already newest first.
func stayVisitHistory(visits: [StaySummary], calendar: Calendar = .current) -> StayVisitHistory {
    StayVisitHistory(
        visits: visits,
        dayCount: Set(visits.map { calendar.startOfDay(for: $0.startedAt) }).count,
        totalDuration: visits.reduce(0) { $0 + $1.duration },
    )
}

enum PlacePeriod: String, CaseIterable, Identifiable {
    case all, year, month

    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: tr("全期間")
        case .year: tr("1年")
        case .month: tr("30日")
        }
    }

    func includes(_ stay: StaySummary, now: Date = Date()) -> Bool {
        switch self {
        case .all: true
        case .year: stay.startedAt >= now.addingTimeInterval(-365 * 86_400)
        case .month: stay.startedAt >= now.addingTimeInterval(-30 * 86_400)
        }
    }
}

// MARK: - Storage and state

/// The stay index as one JSON file in Application Support. Writes are atomic,
/// so a crash mid-write leaves the previous index; a missing or unreadable file
/// only means every past day is recomputed.
enum StayIndexStorage {
    private static var url: URL {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return directory.appendingPathComponent("remo-stay-index.json")
    }

    static func load(timeZone: String) -> StayIndexCache {
        let stored = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(StayIndexCache.self, from: $0) }
        return stored.usable(for: timeZone)
    }

    static func save(_ cache: StayIndexCache) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(cache).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func delete() {
        try? FileManager.default.removeItem(at: url)
    }
}

/// Serializes index updates: a superseded update stops before its next day,
/// and days it finished stay in the cache for the next one.
private actor StayIndexWorker {
    private var cache: StayIndexCache?

    func update(database: LogDatabase, onProgress: @escaping @Sendable (Int, Int) -> Void) throws -> [StaySummary] {
        let timeZone = TimeZone.current.identifier
        var working = cache?.timeZone == timeZone ? cache! : StayIndexStorage.load(timeZone: timeZone)
        var unsaved = false
        var finished: [DirtyDay] = []
        defer {
            cache = working
            // Keep the days that were finished, also when the update was
            // superseded. A day stays marked until its stays are on disk.
            if unsaved, StayIndexStorage.save(working) { database.clearDirtyDays(finished) }
        }
        let today = stayDayKey(Date())
        let dirty = database.dirtyDays()
        let tokens = Dictionary(dirty.map { ($0.day, $0) }, uniquingKeysWith: { first, _ in first })
        // Named places are matched when the stays are shown, never here.
        let corrections = database.corrections()
        // The first pass covers every recorded day; an interrupted pass
        // continues with the days it has not reached.
        let days = working.complete
            ? dirty.map(\.day)
            : database.recordedDays().map { stayDayKey($0) }.filter { working.days[$0] == nil } + dirty.map(\.day)
        let load: (String) -> [LogEntry] = { day in stayDay(day).map { database.entries(onDayOf: $0) } ?? [] }
        if try refreshStayIndex(cache: &working, days: days, today: today, corrections: corrections, loadDay: load, onDay: { day in
            if let token = tokens[day] { finished.append(token) }
            unsaved = true
        }, onProgress: onProgress) { unsaved = true }
        if !working.complete {
            working.complete = true
            unsaved = true
        }
        // Today (and any record dated later) is detected on every update.
        let openDays = Set([today] + dirty.map(\.day).filter { $0 > today })
        return allStays(working, open: openDays.flatMap { detectDayStays(load($0), corrections: corrections) })
    }

    /// Runs after an update in progress, which would otherwise save the removed stays again.
    func clear() {
        cache = nil
        StayIndexStorage.delete()
    }
}

/// Every stay across all days. Past days come from the device-local cache; the
/// database records which days had a record written or removed, and only those
/// are detected again. Today is always fresh.
@MainActor
final class StayIndexStore: ObservableObject {
    @Published private(set) var stays: [StaySummary]?
    @Published private(set) var progress: (done: Int, total: Int)?
    /// Bumped on every new result so views can key work on it.
    @Published private(set) var revision = 0
    private let worker = StayIndexWorker()
    private var task: Task<Void, Never>?
    private var lastUpdateAt: Date?

    /// Continuous capture changes today's records every few seconds; batch those updates.
    func schedule(database: LogDatabase = .shared) {
        task?.cancel()
        let debounce = stays != nil
        // A new sample rewrites today, and detecting the whole day again for
        // every sample is O(n²) over the day. Today is recomputed at most every
        // 30 seconds; changes to other days still take effect at once.
        let today = stayDayKey(Date())
        let onlyToday = database.dirtyDays().allSatisfy { $0.day == today }
        let throttle = Self.recomputeDelay(onlyToday: onlyToday, lastUpdateAt: lastUpdateAt, now: Date())
        task = Task { [weak self, worker] in
            let wait = max(debounce ? 1 : 0, throttle)
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard !Task.isCancelled else { return }
            let stays = try? await worker.update(database: database) { done, total in
                Task { @MainActor [weak self] in self?.progress = (done, total) }
            }
            guard let stays, !Task.isCancelled else { return }
            self?.stays = stays
            self?.progress = nil
            self?.revision += 1
            self?.lastUpdateAt = Date()
        }
    }

    /// How long to wait before recomputing, so today is only recomputed every
    /// `minimumGap` seconds. Days other than today have no delay.
    nonisolated static func recomputeDelay(onlyToday: Bool, lastUpdateAt: Date?, now: Date, minimumGap: TimeInterval = 30) -> TimeInterval {
        guard onlyToday, let lastUpdateAt else { return 0 }
        return max(0, minimumGap - now.timeIntervalSince(lastUpdateAt))
    }

    func clear() {
        task?.cancel()
        Task { await worker.clear() }
    }
}
