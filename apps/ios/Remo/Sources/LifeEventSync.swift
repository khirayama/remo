import Foundation

enum SyncError: Error {
    /// The stored session is no longer accepted: the user has to sign in again.
    case unauthorized
    /// The backup cannot hold more of what this request sent (507 `storage_limit`).
    case storageLimit
    case unavailable
}

enum SyncOutcome: Equatable {
    /// Nobody is signed in: the records stay on this device.
    case local
    /// The records on this device are backed up to another account than the
    /// signed-in one; nothing is uploaded until the user decides.
    case otherAccount
    /// `storageFull`: something stays unsent because the backup reached a limit.
    case synced(storageFull: Bool)
}

/// Runs one backup at a time. The foreground refresh and the background task
/// share it, so two syncs never interleave their reads and writes.
actor BackupCoordinator {
    static let shared = BackupCoordinator()
    private var inFlight: Task<SyncOutcome, Error>?
    private var removal: Task<Void, Error>?

    func synchronize(pull: Bool, database: LogDatabase = .shared) async throws -> SyncOutcome {
        if let removal { _ = await removal.result }
        if let inFlight { return try await inFlight.value }
        let task = Task { try await LifeEventSync.synchronize(database: database, pull: pull) }
        inFlight = task
        defer { inFlight = nil }
        return try await task.value
    }

    /// Stops the running backup, for a background task that is about to expire.
    func cancel() { inFlight?.cancel() }

    /// Runs [work], which removes the records, with no backup going on. A page
    /// still being applied, or an upload the server handles after the backup was
    /// emptied, would otherwise bring removed records back.
    func whileStopped(_ work: @escaping @Sendable () async throws -> Void) async throws {
        let running = inFlight
        running?.cancel()
        let task = Task {
            _ = await running?.result
            try await work()
        }
        removal = task
        defer { removal = nil }
        try await task.value
    }
}

enum LifeEventSync {
    /// The server takes up to 500 records per request.
    private static let batchSize = 400
    /// Server times are milliseconds. Clamp them to 1900-2100: a malformed or
    /// hostile value could otherwise trap when exported back to milliseconds.
    private static func date(fromMilliseconds value: Double) -> Date {
        let seconds = value / 1000
        return Date(timeIntervalSince1970: min(max(seconds.isFinite ? seconds : 0, -2_208_988_800), 4_102_444_800))
    }

    private static func safeInt64(_ value: Double) -> Int64? {
        guard value.isFinite, value >= Double(Int64.min), value <= Double(Int64.max) else { return nil }
        return Int64(value.rounded())
    }

    struct SyncCursor: Equatable {
        let updatedAt: Int64
        let id: String

        var token: String { "\(updatedAt)|\(id)" }

        static func parse(_ value: String?) -> SyncCursor? {
            guard let value, let separator = value.firstIndex(of: "|") else { return nil }
            let updatedAt = Int64(value[..<separator])
            let idStart = value.index(after: separator)
            guard let updatedAt, updatedAt >= 0, idStart < value.endIndex else { return nil }
            return SyncCursor(updatedAt: updatedAt, id: String(value[idStart...]))
        }
    }

    static func compareCursors(_ first: SyncCursor, _ second: SyncCursor) -> Int {
        if first.updatedAt != second.updatedAt { return first.updatedAt > second.updatedAt ? 1 : -1 }
        if first.id == second.id { return 0 }
        return first.id > second.id ? 1 : -1
    }

    private struct RemoteEvent: Decodable {
        let id: String
        let startedAt: Double
        let latitude: Double?
        let longitude: Double?
        let originalLatitude: Double?
        let originalLongitude: Double?
        let locationSource: PhotoLocationSource?
        let photoLocationAutoPlacementDisabled: Bool?
        let accuracyMeters: Double?
        let mediaType: MediaType?
        let photoCount: Int
        let source: EventSource
        let updatedAt: Double
        let deviceStartedAt: Double?

        var entry: LogEntry {
            LogEntry(
                id: id,
                startedAt: LifeEventSync.date(fromMilliseconds: startedAt),
                latitude: latitude,
                longitude: longitude,
                originalLatitude: originalLatitude,
                originalLongitude: originalLongitude,
                locationSource: locationSource,
                photoLocationAutoPlacementDisabled: photoLocationAutoPlacementDisabled ?? false,
                accuracyMeters: accuracyMeters,
                mediaType: mediaType,
                photoCount: photoCount,
                source: source,
                updatedAt: LifeEventSync.date(fromMilliseconds: updatedAt),
                deviceStartedAt: deviceStartedAt.map(LifeEventSync.date(fromMilliseconds:)),
            )
        }
    }

    /// Reads one page of `/api/v1/events`; exposed for the sync tests.
    static func decodeEvents(_ data: Foundation.Data) throws -> [LogEntry] {
        try JSONDecoder().decode(EventsResponse.self, from: data).data.compactMap(\.value).map(\.entry)
    }

    /// Decodes one element and yields nil when it does not fit, so one record
    /// the client cannot read never stops the whole page (and its cursor).
    private struct FailableDecodable<Wrapped: Decodable>: Decodable {
        let value: Wrapped?
        init(from decoder: Decoder) throws { value = try? Wrapped(from: decoder) }
    }

    private struct EventsResponse: Decodable {
        let data: [FailableDecodable<RemoteEvent>]
        let meta: Metadata?

        struct Metadata: Decodable {
            /// Records deleted one by one on another device. "Delete everything"
            /// on another device never removes this device's records.
            let deletions: [FailableDecodable<Deletion>]?
            let cursor: String?
            let nextPage: String?
            let nextCursorToken: String?
        }

        struct Deletion: Decodable {
            let id: String
            let deletedAt: Double
        }
    }

    private struct PlacesResponse: Decodable {
        let data: [FailableDecodable<RemotePlace>]

        struct RemotePlace: Decodable {
            let id: String
            let name: String
            let latitude: Double
            let longitude: Double
            let updatedAt: Double
            let deleted: Bool
            let radiusMeters: Double?
            let anchors: [PlaceAnchor]?
            let mergedInto: String?

            var place: NamedPlace {
                NamedPlace(
                    id: id,
                    name: name,
                    latitude: latitude,
                    longitude: longitude,
                    radiusMeters: radiusMeters,
                    anchors: anchors,
                    mergedInto: mergedInto,
                    // The server keeps whole milliseconds; so does the local copy, or it would never compare equal.
                    updatedAt: LifeEventSync.date(fromMilliseconds: updatedAt),
                    deleted: deleted,
                )
            }
        }
    }

    /// One correction as the API sends it. Times are milliseconds.
    struct RemoteCorrection: Decodable {
        let id: String
        let kind: TimelineCorrectionKind
        let startedAt: Double
        let endedAt: Double
        let createdAt: Double
        let source: TimelineCorrectionSource?
        let deleted: Bool?

        var correction: TimelineCorrection {
            TimelineCorrection(
                id: id,
                kind: kind,
                startedAt: LifeEventSync.date(fromMilliseconds: startedAt),
                endedAt: LifeEventSync.date(fromMilliseconds: endedAt),
                createdAt: LifeEventSync.safeInt64(createdAt) ?? TimelineCorrection.now,
                source: source ?? .app,
                deleted: deleted ?? false,
            )
        }
    }

    struct CorrectionsPage: Decodable {
        let data: Page

        struct Page: Decodable {
            let corrections: [RemoteCorrection]
            let cursor: Double
            let hasMore: Bool

            private enum CodingKeys: String, CodingKey { case corrections, cursor, hasMore }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                // Drop a correction the client cannot read instead of failing
                // the page and stalling the cursor.
                corrections = try container.decode([FailableDecodable<RemoteCorrection>].self, forKey: .corrections).compactMap(\.value)
                cursor = try container.decode(Double.self, forKey: .cursor)
                hasMore = try container.decode(Bool.self, forKey: .hasMore)
            }
        }
    }

    /// Reads one page of `/api/v1/corrections`; exposed for the sync tests.
    static func decodeCorrectionsPage(_ data: Data) throws -> CorrectionsPage.Page {
        try JSONDecoder().decode(CorrectionsPage.self, from: data).data
    }

    /// Backs this device's changes up and, when [pull] is set, brings in what
    /// other devices changed. Only records that are not in the backup yet are
    /// uploaded: a record another device deleted from the backup is not sent
    /// back by a device that still has its own copy.
    static func synchronize(database: LogDatabase, pull: Bool) async throws -> SyncOutcome {
        guard let token = KeychainToken.load(), let account = AuthStore.storedUserID() else { return .local }
        let owner = database.owner()
        if let owner, owner != account, database.count() > 0 { return .otherAccount }
        if owner != account { database.claim(account) }

        // Each kind has its own limit in the backup: one that is full keeps its
        // unsent items for the next sync and the others go on.
        var storageFull = try await reachesStorageLimit { try await uploadEvents(database: database, token: token) }
        // Sleep is read from HealthKit, so a failure there never blocks the rest of the backup.
        do { try await SleepBackup.synchronize(token: token, account: account) }
        catch SyncError.unauthorized { throw SyncError.unauthorized }
        catch {}
        guard pull else { return .synced(storageFull: storageFull) }
        // The head cursor advances on every synced write (records, deletions,
        // corrections, places, sleep). When it did not move, nothing else can
        // have changed for this account, so the places and corrections reads
        // are skipped as well; locally dirty ones are still uploaded.
        let keepPosition = try await download(database: database, token: token, account: account)
        if try await reachesStorageLimit({ try await uploadPlaces(database: database, token: token) }) { storageFull = true }
        if keepPosition != nil { try await downloadPlaces(database: database, token: token) }
        // Corrections come right after the places they name.
        if try await reachesStorageLimit({ try await uploadCorrections(database: database, token: token) }) { storageFull = true }
        if keepPosition != nil { try await downloadCorrections(database: database, token: token, account: account) }
        // The head only says that something moved, not what: keeping the position
        // before the places and corrections were read would skip them until
        // another device writes again.
        keepPosition?()
        return .synced(storageFull: storageFull)
    }

    /// Runs one kind's uploads; true when the backup refused them as full. Every
    /// other failure ends the sync.
    static func reachesStorageLimit(_ upload: () async throws -> Void) async throws -> Bool {
        do {
            try await upload()
            return false
        } catch SyncError.storageLimit {
            return true
        }
    }

    private static func uploadEvents(database: LogDatabase, token: String) async throws {
        while true {
            let deletions = database.pendingDeletions(limit: batchSize)
            if deletions.isEmpty { break }
            // `deletedAt` is this device's clock, the same clock as `updatedAt`,
            // so the server resolves a deletion against edits from other devices.
            try await send("api/v1/events/batch", method: "POST", token: token, body: ["deletions": deletions.map { deletion -> [String: Any] in
                [
                    "id": deletion.id,
                    "deletedAt": (deletion.deletedAt.timeIntervalSince1970 * 1000).rounded(),
                    "startedAt": deletion.startedAt.map { $0.timeIntervalSince1970 * 1000 as Any } ?? NSNull(),
                    "source": deletion.source.map { $0.rawValue as Any } ?? NSNull(),
                ]
            }], database: database)
            database.markDeletionsSynced(deletions)
        }
        // A time the server holds is not changed any more, so unsettled ones are
        // solved before the upload. The request is only there for its answer,
        // which anchors this boot to the server's clock.
        if database.needsClockCorrection() {
            _ = try await request(AppConfig.apiBaseURL.appendingPathComponent("api/v1/events/head"), token: token, database: database)
            database.correctPendingClocks()
        }
        // Each batch is marked as it is acknowledged, so an interrupted first
        // backup continues instead of starting over. A 2xx can still refuse
        // items; those are remembered and not sent again unless edited.
        while true {
            let batch = database.dirtyEntries(limit: batchSize)
            if batch.isEmpty { break }
            let data = try await send("api/v1/events/batch", method: "POST", token: token, body: ["events": batch.map(eventPayload)], database: database)
            let rejected = Self.rejectedEvents(data)
            let rejectedByID = Dictionary(rejected.map { ($0.id, $0.message) }, uniquingKeysWith: { first, _ in first })
            database.markUploadRejected(batch.compactMap { entry in
                rejectedByID[entry.id].map { (entry, $0) }
            })
            database.markSynced(batch.filter { rejectedByID[$0.id] == nil })
        }
    }

    /// A record the server refused with the reason it gave. An item without an
    /// id cannot be matched to a stored record and is ignored.
    struct RejectedUpload: Equatable {
        let id: String
        let message: String
    }

    private struct BatchResponse: Decodable {
        let data: Payload?

        struct Payload: Decodable {
            let rejected: [Rejection]?
        }

        struct Rejection: Decodable {
            let kind: String
            let index: Int?
            let id: String?
            let message: String?
        }
    }

    /// The events of a batch response the server refused. Rejected deletions
    /// are dropped with the rest of the deletion queue: they can never succeed.
    static func rejectedEvents(_ data: Foundation.Data) -> [RejectedUpload] {
        guard let response = try? JSONDecoder().decode(BatchResponse.self, from: data) else { return [] }
        return (response.data?.rejected ?? []).compactMap { rejection in
            guard rejection.kind == "event", let id = rejection.id else { return nil }
            return RejectedUpload(id: id, message: rejection.message ?? "invalid")
        }
    }

    /// The ids of the sent places or corrections a 2xx response refused. An
    /// item whose id the server could not read is found by its position. A
    /// server that refuses none omits the list.
    static func refusedIDs(_ data: Foundation.Data, sent: [String]) -> Set<String> {
        guard let response = try? JSONDecoder().decode(BatchResponse.self, from: data) else { return [] }
        return Set((response.data?.rejected ?? []).compactMap { rejection -> String? in
            guard rejection.kind == "place" || rejection.kind == "correction" else { return nil }
            if let id = rejection.id, sent.contains(id) { return id }
            return rejection.index.flatMap { sent.indices.contains($0) ? sent[$0] : nil }
        })
    }

    /// Downloads page by page and applies each page, so a restore is never held
    /// in memory. Nil when the head showed nothing changed since the stored
    /// cursor; the caller then skips the other reads. Otherwise returns how to
    /// keep the position that was reached.
    private static func download(database: LogDatabase, token: String, account: String) async throws -> (() -> Void)? {
        let stored = loadCursor(account: account, token: token)
        if let stored {
            guard let head = try await fetchHead(token: token, database: database), compareCursors(head, stored) > 0 else { return nil }
        }
        var page = stored == nil ? UserDefaults.standard.string(forKey: fullPageKey(account)) : nil
        var cursor = stored
        var reached: SyncCursor?
        // A server that repeats a page would otherwise loop forever. A long
        // restore needs ~1,700 pages; this only stops one that never advances.
        var previousToken: String?
        var pages = 0
        while true {
            pages += 1
            if pages > 10_000 { throw SyncError.unavailable }
            var components = URLComponents(url: AppConfig.apiBaseURL.appendingPathComponent("api/v1/events"), resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "v", value: "2")]
            if let page { components.queryItems?.append(URLQueryItem(name: "page", value: page)) }
            else if let cursor { components.queryItems?.append(URLQueryItem(name: "cursor", value: cursor.token)) }
            let data = try await request(components.url!, token: token, database: database)
            let decoded = try JSONDecoder().decode(EventsResponse.self, from: data)
            // Never apply an old account's response after sign-out or an account change.
            guard KeychainToken.load() == token else { throw SyncError.unavailable }
            database.applyRemote(
                events: decoded.data.compactMap(\.value).map(\.entry),
                deletions: (decoded.meta?.deletions ?? []).compactMap(\.value).map { RemoteDeletion(id: $0.id, deletedAt: Date(timeIntervalSince1970: $0.deletedAt / 1000)) },
            )
            reached = SyncCursor.parse(decoded.meta?.cursor) ?? reached
            if let nextPage = decoded.meta?.nextPage {
                if nextPage == previousToken { throw SyncError.unavailable }
                previousToken = nextPage
                page = nextPage
                UserDefaults.standard.set(nextPage, forKey: fullPageKey(account))
            } else if let next = SyncCursor.parse(decoded.meta?.nextCursorToken) {
                if next.token == previousToken { throw SyncError.unavailable }
                previousToken = next.token
                page = nil
                cursor = next
            } else {
                break
            }
        }
        // Only a cursor returned by a read is safe to keep: a write response
        // says nothing about what other devices committed in between.
        return { [reached] in
            if let reached { UserDefaults.standard.set(reached.token, forKey: cursorKey(account)) }
            UserDefaults.standard.removeObject(forKey: fullPageKey(account))
        }
    }

    private static func uploadPlaces(database: LogDatabase, token: String) async throws {
        let dirty = database.dirtyPlaces()
        for start in stride(from: 0, to: dirty.count, by: 200) {
            let batch = Array(dirty[start..<Swift.min(start + 200, dirty.count)])
            let data = try await send("api/v1/places", method: "PUT", token: token, body: ["places": batch.map(placePayload)], database: database)
            database.markPlacesSynced(batch, refused: refusedIDs(data, sent: batch.map(\.id)))
        }
    }

    private static func downloadPlaces(database: LogDatabase, token: String) async throws {
        let data = try await request(AppConfig.apiBaseURL.appendingPathComponent("api/v1/places"), token: token, database: database)
        let places = try JSONDecoder().decode(PlacesResponse.self, from: data).data
        database.applyRemotePlaces(places.compactMap(\.value).map(\.place))
    }

    /// Every field of an edited place: an item left out keeps the server's
    /// value, so an empty anchor list is sent to remove the last anchor.
    private static func placePayload(_ place: NamedPlace) -> [String: Any] {
        var body: [String: Any] = [
            "id": place.id,
            "name": place.name,
            "latitude": place.latitude,
            "longitude": place.longitude,
            "updatedAt": (place.updatedAt.timeIntervalSince1970 * 1000).rounded(),
            "deleted": place.deleted,
        ]
        if let radiusMeters = place.radiusMeters { body["radiusMeters"] = radiusMeters }
        if let anchors = place.anchors {
            body["anchors"] = anchors.map { ["latitude": $0.latitude, "longitude": $0.longitude, "radiusMeters": $0.radiusMeters] }
        }
        if let mergedInto = place.mergedInto { body["mergedInto"] = mergedInto }
        return body
    }

    /// Sends the corrections that were not uploaded in this epoch.
    private static func uploadCorrections(database: LogDatabase, token: String) async throws {
        while true {
            let batch = database.dirtyCorrections(limit: 200)
            if batch.isEmpty { break }
            let data = try await send("api/v1/corrections", method: "PUT", token: token, body: ["corrections": batch.map(correctionPayload)], database: database)
            database.markCorrectionsSynced(batch, refused: refusedIDs(data, sent: batch.map(\.id)))
        }
    }

    /// Reads every page after this account's cursor. A received correction is
    /// added when it is missing here, and a deletion is applied; nothing else changes.
    private static func downloadCorrections(database: LogDatabase, token: String, account: String) async throws {
        var cursor = correctionCursor(account: account)
        var pages = 0
        while true {
            pages += 1
            if pages > 100 { throw SyncError.unavailable }
            var components = URLComponents(url: AppConfig.apiBaseURL.appendingPathComponent("api/v1/corrections"), resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "after", value: String(cursor))]
            let data = try await request(components.url!, token: token, database: database)
            // Never apply an old account's response after sign-out or an account change.
            guard KeychainToken.load() == token else { throw SyncError.unavailable }
            let page = try decodeCorrectionsPage(data)
            database.applyRemoteCorrections(page.corrections.map(\.correction))
            // A malformed cursor must not trap the conversion.
            guard let next = LifeEventSync.safeInt64(page.cursor) else { throw SyncError.unavailable }
            // hasMore with a cursor that did not move would loop forever.
            if page.hasMore && next == cursor { throw SyncError.unavailable }
            cursor = next
            UserDefaults.standard.set(String(cursor), forKey: correctionCursorKey(account))
            if !page.hasMore { break }
        }
    }

    private static func correctionPayload(_ correction: TimelineCorrection) -> [String: Any] {
        [
            "id": correction.id,
            "kind": correction.kind.rawValue,
            "startedAt": (correction.startedAt.timeIntervalSince1970 * 1000).rounded(),
            "endedAt": (correction.endedAt.timeIntervalSince1970 * 1000).rounded(),
            "createdAt": correction.createdAt,
            "source": correction.source.rawValue,
            "deleted": correction.deleted,
        ]
    }

    static func deleteAll() async throws {
        guard let token = KeychainToken.load() else { return }
        var request = URLRequest(url: AppConfig.apiBaseURL.appendingPathComponent("api/v1/data"))
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (_, response) = try await AppConfig.data(for: request)
        try validate(response)
        if let account = AuthStore.storedUserID() { forgetDownloadPosition(account: account) }
    }

    private static func fetchHead(token: String, database: LogDatabase) async throws -> SyncCursor? {
        let data = try await request(AppConfig.apiBaseURL.appendingPathComponent("api/v1/events/head"), token: token, database: database)
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObject = payload["data"] as? [String: Any] else { throw SyncError.unavailable }
        guard let rawCursor = dataObject["cursor"] as? String else { return nil }
        guard let cursor = SyncCursor.parse(rawCursor) else { throw SyncError.unavailable }
        return cursor
    }

    static func eventPayload(_ entry: LogEntry) -> [String: Any] {
        var body: [String: Any] = [
            "id": entry.id,
            "startedAt": entry.startedAt.timeIntervalSince1970 * 1000,
            "latitude": entry.latitude.map { $0 as Any } ?? NSNull(),
            "longitude": entry.longitude.map { $0 as Any } ?? NSNull(),
            "originalLatitude": entry.originalLatitude.map { $0 as Any } ?? NSNull(),
            "originalLongitude": entry.originalLongitude.map { $0 as Any } ?? NSNull(),
            "locationSource": entry.locationSource.map { $0.rawValue as Any } ?? NSNull(),
            "photoLocationAutoPlacementDisabled": entry.photoLocationAutoPlacementDisabled ?? false,
            "accuracyMeters": entry.accuracyMeters.map { $0 as Any } ?? NSNull(),
            "mediaType": entry.mediaType.map { $0.rawValue as Any } ?? NSNull(),
            "photoCount": entry.photoCount,
            "source": entry.source.rawValue,
            "updatedAt": entry.updatedAt.timeIntervalSince1970 * 1000,
        ]
        if let deviceStartedAt = entry.deviceStartedAt { body["deviceStartedAt"] = deviceStartedAt.millisecondsSince1970 }
        return body
    }

    // A 2xx response means every item was handled: applied, or rejected by the
    // server as invalid (reported in the body). Either way it is done, so one
    // malformed record cannot block the rest of the queue forever.
    //
    // An upload that was started is waited for even when the backup is
    // cancelled: the server may already have taken it.
    @discardableResult
    static func send(_ path: String, method: String, token: String, body: [String: Any], database: LogDatabase = .shared) async throws -> Data {
        var request = URLRequest(url: AppConfig.apiBaseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        try Task.checkCancellation()
        let upload = request
        let (data, response) = try await Task { try await AppConfig.data(for: upload, database: database) }.value
        try validate(response, data: data)
        return data
    }

    private static func request(_ url: URL, token: String, database: LogDatabase) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await AppConfig.data(for: request, database: database)
        try validate(response)
        return data
    }

    static func validate(_ response: URLResponse, data: Foundation.Data? = nil) throws {
        guard let http = response as? HTTPURLResponse else { throw SyncError.unavailable }
        if http.statusCode == 401 { throw SyncError.unauthorized }
        if isStorageLimit(status: http.statusCode, data: data) { throw SyncError.storageLimit }
        guard (200..<300).contains(http.statusCode) else { throw SyncError.unavailable }
    }

    /// Only the API's own `storage_limit` counts: another 507 is a server failure.
    static func isStorageLimit(status: Int, data: Foundation.Data?) -> Bool {
        struct Failure: Decodable {
            let error: Detail
            struct Detail: Decodable { let code: String }
        }
        guard status == 507, let data else { return false }
        return (try? JSONDecoder().decode(Failure.self, from: data))?.error.code == "storage_limit"
    }

    // MARK: Download position

    private static func cursorKey(_ account: String) -> String { "remo.sync.cursor.account.\(account)" }
    /// Where an interrupted full download continues.
    private static func fullPageKey(_ account: String) -> String { "remo.sync.full-page.account.\(account)" }
    /// The last correction this account received, independent of the records' cursor.
    private static func correctionCursorKey(_ account: String) -> String { "remo.corrections.cursor.account.\(account)" }

    private static func correctionCursor(account: String) -> Int64 {
        Int64(UserDefaults.standard.string(forKey: correctionCursorKey(account)) ?? "") ?? 0
    }

    private static func loadCursor(account: String, token: String) -> SyncCursor? {
        if let cursor = SyncCursor.parse(UserDefaults.standard.string(forKey: cursorKey(account))) { return cursor }
        // Earlier versions keyed the cursor by the session token.
        let legacyKey = "remo.sync.cursor.\(token.prefix(16))"
        if let cursor = SyncCursor.parse(UserDefaults.standard.string(forKey: legacyKey)) {
            UserDefaults.standard.set(cursor.token, forKey: cursorKey(account))
            UserDefaults.standard.removeObject(forKey: legacyKey)
            return cursor
        }
        UserDefaults.standard.removeObject(forKey: cursorKey(account))
        return nil
    }

    /// The next sync downloads everything again.
    static func forgetDownloadPosition(account: String) {
        UserDefaults.standard.removeObject(forKey: cursorKey(account))
        UserDefaults.standard.removeObject(forKey: fullPageKey(account))
        // "Delete everything" also deletes the corrections, so their cursor starts again too.
        UserDefaults.standard.removeObject(forKey: correctionCursorKey(account))
    }

    /// Forgets the sync state of the signed-in account after that account has
    /// been deleted. The records stay and count as not backed up, so a later
    /// account receives all of them. Call it while the account id is still stored.
    static func forgetAccount(database: LogDatabase = .shared) {
        if let token = KeychainToken.load() {
            UserDefaults.standard.removeObject(forKey: "remo.sync.cursor.\(token.prefix(16))")
        }
        guard let account = AuthStore.storedUserID() else { return }
        forgetDownloadPosition(account: account)
        SleepBackup.forgetCursor(account: account)
        database.releaseOwner(account)
        // The partial download file of earlier versions is no longer used.
        try? FileManager.default.removeItem(at: FileManager.default.remoSupportDirectory().appendingPathComponent("remo-full-sync-staging.json"))
    }
}
