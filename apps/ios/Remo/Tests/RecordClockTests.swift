import XCTest
@testable import Remo

final class RecordClockTests: XCTestCase {
    /// 2025-09-01 09:00 JST.
    private let base: Int64 = 1_756_684_800_000
    private let hour: Int64 = 3_600_000
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private var tokyo: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        return calendar
    }

    private func defaults() -> UserDefaults {
        let name = "record-clock-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    private func database(_ url: URL? = nil) -> LogDatabase {
        let calendar = tokyo
        return LogDatabase(url: url, defaults: defaults(), calendar: { calendar })
    }

    private func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    private func sample(_ id: String, at ms: Int64) -> LogEntry {
        LogEntry(id: id, startedAt: date(ms), latitude: 35, longitude: 139, updatedAt: date(ms))
    }

    // MARK: Fixes

    func testKeepsAcceptingFixesAfterTheClockIsSetBack() {
        let last = CapturePolicy.FixTime(timestamp: 10_000, monoMs: 500_000)
        // Ten seconds later on the monotonic clock, with the device clock set back an hour.
        let next = CapturePolicy.FixTime(timestamp: 10_010 - 3_600, monoMs: 510_000)
        XCTAssertTrue(CapturePolicy.isFreshFix(next, now: next.timestamp + 1, last: last))
        XCTAssertFalse(CapturePolicy.isFreshFix(next, now: next.timestamp + 31, last: last))
        XCTAssertFalse(CapturePolicy.isFreshFix(next, now: next.timestamp - 1, last: last))
    }

    func testDropsAFixDeliveredAgainOrOutOfOrder() {
        let last = CapturePolicy.FixTime(timestamp: 10_000, monoMs: 500_000)
        let again = CapturePolicy.FixTime(timestamp: 10_000, monoMs: 500_003)
        XCTAssertTrue(CapturePolicy.isSameFix(again, last))
        XCTAssertFalse(CapturePolicy.isFreshFix(again, now: 10_001, last: last))
        XCTAssertFalse(CapturePolicy.isFreshFix(CapturePolicy.FixTime(timestamp: 9_999, monoMs: 499_000), now: 10_001, last: last))
        // The same reading of the device clock an hour later is another fix.
        XCTAssertFalse(CapturePolicy.isSameFix(CapturePolicy.FixTime(timestamp: 10_000, monoMs: 4_100_000), last))
    }

    // MARK: Clocks

    func testTheSystemNamesTheBootSession() throws {
        let boot = try XCTUnwrap(DeviceTime.bootSession)
        XCTAssertNotNil(UUID(uuidString: boot), boot)
        let first = DeviceTime.monotonicMs()
        XCTAssertGreaterThan(first, 0)
        XCTAssertGreaterThanOrEqual(DeviceTime.monotonicMs(), first)
    }

    private func response(_ headers: [String: String]) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    func testAnchorsAtTheMiddleOfTheRoundTrip() {
        let anchor = ServerClock.anchor(boot: "b", sentMonoMs: 1_000, receivedMonoMs: 1_400, response: response(["X-Remo-Server-Time": "1756684800123", "Date": "Mon, 01 Sep 2025 00:00:09 GMT"]))
        XCTAssertEqual(anchor, ClockAnchor(boot: "b", monoMs: 1_200, serverMs: 1_756_684_800_123))
    }

    func testFallsBackToTheDateHeader() {
        XCTAssertEqual(ServerClock.serverMs(response(["Date": "Mon, 01 Sep 2025 00:00:00 GMT"])), base + 500)
        XCTAssertNil(ServerClock.serverMs(response([:])))
    }

    func testIgnoresSlowAndCacheableResponses() {
        let headers = ["X-Remo-Server-Time": "1756684800000"]
        XCTAssertNotNil(ServerClock.anchor(boot: "b", sentMonoMs: 0, receivedMonoMs: 10_000, response: response(headers)))
        XCTAssertNil(ServerClock.anchor(boot: "b", sentMonoMs: 0, receivedMonoMs: 10_001, response: response(headers)))
        XCTAssertNil(ServerClock.serverMs(response(headers.merging(["Cache-Control": "private, max-age=86400"]) { first, _ in first })))
        XCTAssertNotNil(ServerClock.serverMs(response(headers.merging(["Cache-Control": "no-store"]) { first, _ in first })))
    }

    // MARK: Selection and rewrite

    private func record(_ id: String, device: Int64, mono: Int64, basis: ClockBasis? = nil, pending: Bool = true, boot: String? = "b") -> RecordClock.Record {
        var entry = sample(id, at: device)
        entry.clockBoot = boot
        entry.clockMonoMs = boot == nil ? nil : mono
        entry.clockBasis = basis
        return RecordClock.Record(entry: entry, pendingUpload: pending)
    }

    func testRewritesOnlyUnsettledPendingRecordsUsingEveryRecordAsEvidence() {
        // The backed-up records span the longest steady stretch; the clock was then set back an hour.
        let records = [
            record("sent-1", device: base, mono: 0, basis: .device, pending: false),
            record("sent-2", device: base + 600_000, mono: 600_000, pending: false),
            record("wrong", device: base + 610_000 - hour, mono: 610_000),
            record("wrong-inferred", device: base + 620_000 - hour, mono: 620_000, basis: .inferred),
            record("settled", device: base + 630_000 - hour, mono: 630_000, basis: .anchored),
            record("settled-device", device: base + 640_000 - hour, mono: 640_000, basis: .device),
            record("no-clock", device: base, mono: 0, boot: nil),
        ]
        let rewrites = RecordClock.rewrites(records, anchors: [])
        XCTAssertEqual(rewrites.map(\.after.id), ["wrong", "wrong-inferred"])
        XCTAssertEqual(rewrites.map(\.after.startedAt), [date(base + 610_000), date(base + 620_000)])
        XCTAssertEqual(rewrites.map(\.after.deviceStartedAt), [date(base + 610_000 - hour), date(base + 620_000 - hour)])
        XCTAssertEqual(rewrites.map(\.after.clockBasis), [.inferred, .inferred])
        XCTAssertEqual(RecordClock.summary(rewrites), "clock_corrected count=2 maxShiftMs=3600000 anchored=0 inferred=2 device=0")
    }

    func testReturnsAnInferredRecordToTheDeviceTimeWhenAnAnchorAgreesWithIt() {
        var entry = sample("a", at: base + hour)
        entry.deviceStartedAt = date(base)
        entry.clockBoot = "b"
        entry.clockMonoMs = 1_000
        entry.clockBasis = .inferred
        let rewrites = RecordClock.rewrites([RecordClock.Record(entry: entry, pendingUpload: true)], anchors: [ClockAnchor(boot: "b", monoMs: 1_000, serverMs: base + 200)])
        XCTAssertEqual(rewrites.first?.after.startedAt, date(base))
        XCTAssertNil(rewrites.first?.after.deviceStartedAt)
        XCTAssertEqual(rewrites.first?.after.clockBasis, .anchored)
    }

    func testABasisOnlyChangeIsNotReportedAsACorrection() {
        let rewrites = RecordClock.rewrites([record("a", device: base, mono: 0)], anchors: [])
        XCTAssertEqual(rewrites.map(\.after.clockBasis), [.device])
        XCTAssertNil(RecordClock.summary(rewrites))
    }

    // MARK: Storage

    func testStampsACapturedRecordWithTheNearestAnchorOfItsBoot() {
        let database = database()
        database.addClockAnchor(ClockAnchor(boot: "other", monoMs: 5_000, serverMs: base + 9 * hour))
        database.addCaptured(sample("before", at: base - hour), boot: "b", monoMs: 4_000)
        database.addClockAnchor(ClockAnchor(boot: "b", monoMs: 1_000, serverMs: base))
        database.addCaptured(sample("wrong", at: base - hour), boot: "b", monoMs: 11_000)
        database.addCaptured(sample("right", at: base + 20_300), boot: "b", monoMs: 21_000)
        database.addCaptured(sample("no-boot", at: base), boot: nil, monoMs: 31_000)

        XCTAssertNil(database.entry(id: "before")?.clockBasis)
        XCTAssertEqual(database.entry(id: "before")?.startedAt, date(base - hour))
        XCTAssertEqual(database.entry(id: "before")?.clockMonoMs, 4_000)
        let wrong = database.entry(id: "wrong")
        XCTAssertEqual(wrong?.startedAt, date(base + 10_000))
        XCTAssertEqual(wrong?.deviceStartedAt, date(base - hour))
        XCTAssertEqual(wrong?.clockBoot, "b")
        XCTAssertEqual(wrong?.clockBasis, .anchored)
        let right = database.entry(id: "right")
        XCTAssertEqual(right?.startedAt, date(base + 20_300))
        XCTAssertNil(right?.deviceStartedAt)
        XCTAssertEqual(right?.clockBasis, .anchored)
        XCTAssertNil(database.entry(id: "no-boot")?.clockBoot)
        XCTAssertNil(database.entry(id: "no-boot")?.clockMonoMs)
    }

    func testKeepsTheNewestAnchorsAndThoseOfBootsWithRecordsToUpload() {
        let database = database()
        database.addCaptured(sample("pending", at: base), boot: "waiting", monoMs: 0)
        database.addClockAnchor(ClockAnchor(boot: "waiting", monoMs: 1, serverMs: base))
        database.addClockAnchor(ClockAnchor(boot: "finished", monoMs: 1, serverMs: base))
        for index in 1...25 { database.addClockAnchor(ClockAnchor(boot: "now", monoMs: Int64(index), serverMs: base)) }

        XCTAssertEqual(database.clockAnchors(boot: "now").map(\.monoMs), Array(6...25))
        XCTAssertEqual(database.clockAnchors(boot: "waiting").count, 1)
        XCTAssertTrue(database.clockAnchors(boot: "finished").isEmpty)

        database.markSynced(database.dirtyEntries(limit: 10))
        database.addClockAnchor(ClockAnchor(boot: "now", monoMs: 26, serverMs: base))
        XCTAssertTrue(database.clockAnchors(boot: "waiting").isEmpty)
    }

    func testCorrectsPendingRecordsWithoutEditingThem() {
        let database = database()
        // Recorded just after midnight in Tokyo with the clock a day ahead.
        let day: Int64 = 24 * hour
        database.addCaptured(sample("pending", at: base + day), boot: "b", monoMs: 10_000)
        XCTAssertTrue(database.needsClockCorrection())
        database.clearDirtyDays(database.dirtyDays())
        database.addClockAnchor(ClockAnchor(boot: "b", monoMs: 20_000, serverMs: base + 10_000))
        database.flush()
        let changes = Counter()
        database.onChange = { changes.increment() }

        database.correctPendingClocks()

        let corrected = database.entry(id: "pending")
        XCTAssertEqual(changes.value, 1)
        XCTAssertEqual(corrected?.startedAt, date(base))
        XCTAssertEqual(corrected?.deviceStartedAt, date(base + day))
        XCTAssertEqual(corrected?.clockBasis, .anchored)
        XCTAssertEqual(corrected?.updatedAt, date(base + day))
        XCTAssertEqual(Set(database.dirtyDays().map(\.day)), ["2025-09-01", "2025-09-02"])
        XCTAssertEqual(database.dirtyEntries(limit: 10).map(\.id), ["pending"])
        XCTAssertFalse(database.needsClockCorrection())
    }

    func testInfersABootWithoutAnchorsFromBackedUpRecordsAndLeavesThemAlone() {
        let database = database()
        database.addCaptured(sample("sent-1", at: base), boot: "b", monoMs: 0)
        database.addCaptured(sample("sent-2", at: base + 600_000), boot: "b", monoMs: 600_000)
        database.markSynced(database.dirtyEntries(limit: 10))
        XCTAssertFalse(database.needsClockCorrection())
        database.addCaptured(sample("wrong", at: base + 610_000 - hour), boot: "b", monoMs: 610_000)

        database.correctPendingClocks()

        XCTAssertEqual(database.entry(id: "wrong")?.startedAt, date(base + 610_000))
        XCTAssertEqual(database.entry(id: "wrong")?.clockBasis, .inferred)
        XCTAssertNil(database.entry(id: "sent-1")?.clockBasis)
        XCTAssertEqual(database.dirtyEntries(limit: 10).map(\.id), ["wrong"])
        // An inferred time may still be solved again once an anchor shows up.
        XCTAssertTrue(database.needsClockCorrection())
    }

    func testUpgradesAVersion5Database() throws {
        let url = directory.appendingPathComponent("v5.sqlite")
        do {
            let database = database(url)
            database.upsert([sample("old", at: base)])
            database.flush()
        }
        do {
            let connection = try SQLiteConnection(path: url.path)
            try connection.execute("""
                DROP INDEX entries_clock_boot;
                DROP INDEX entries_clock_unsettled;
                ALTER TABLE entries DROP COLUMN device_started_at;
                ALTER TABLE entries DROP COLUMN clock_boot;
                ALTER TABLE entries DROP COLUMN clock_mono_ms;
                ALTER TABLE entries DROP COLUMN clock_basis;
                DROP TABLE clock_anchors;
                PRAGMA user_version = 5;
                """)
        }
        let upgraded = database(url)
        XCTAssertTrue(upgraded.isAvailable)
        XCTAssertEqual(upgraded.entry(id: "old"), sample("old", at: base))
        upgraded.addCaptured(sample("new", at: base), boot: "b", monoMs: 1)
        XCTAssertEqual(upgraded.entry(id: "new")?.clockBoot, "b")
    }

    // MARK: Backup and files

    private func correctedEntry() -> LogEntry {
        LogEntry(id: "c", startedAt: date(base), latitude: 35, longitude: 139, updatedAt: date(base), deviceStartedAt: date(base - hour), clockBoot: "b", clockMonoMs: 5, clockBasis: .anchored)
    }

    func testUploadsTheDeviceTimeOnlyWhenItDiffersAndNeverTheClockFields() {
        let body = LifeEventSync.eventPayload(correctedEntry())
        XCTAssertEqual(body["deviceStartedAt"] as? Int64, base - hour)
        XCTAssertNil(body["clockBoot"])
        XCTAssertNil(body["clockBasis"])
        XCTAssertNil(LifeEventSync.eventPayload(sample("a", at: base))["deviceStartedAt"])
        XCTAssertNil(LogEntry(startedAt: date(base), deviceStartedAt: date(base)).deviceStartedAt)
    }

    func testReadsTheDeviceTimeFromADownloadAndStoresIt() throws {
        let data = Data(#"{"data":[{"id":"d","startedAt":1756684800000,"deviceStartedAt":1756681200000,"photoCount":0,"source":"location","updatedAt":1756684800000}]}"#.utf8)
        let database = database()
        database.applyRemote(events: try LifeEventSync.decodeEvents(data), deletions: [])
        XCTAssertEqual(database.entry(id: "d")?.deviceStartedAt, date(base - hour))
        XCTAssertNil(database.entry(id: "d")?.clockBoot)
    }

    func testExportsAndImportsTheDeviceTime() throws {
        let database = database()
        database.upsert([correctedEntry()])
        let url = try TimelineExportWriter.write(database: database, from: date(base - 24 * hour), to: date(base + 24 * hour), calendar: tokyo)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let data = try Data(contentsOf: url)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.contains(#""deviceStartedAt":"2025-08-31T23:00:00.000Z""#), text)
        XCTAssertFalse(text.contains("clock"), text)
        let imported = try XCTUnwrap(TimelineImport.decode(data: data).first)
        XCTAssertEqual(imported.deviceStartedAt, date(base - hour))
        XCTAssertNil(imported.clockBoot)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
