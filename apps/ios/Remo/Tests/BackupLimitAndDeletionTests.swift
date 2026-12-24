import XCTest
@testable import Remo

final class BackupLimitAndDeletionTests: XCTestCase {
    private let limitBody = Data(#"{"error":{"code":"storage_limit","message":"The limit has been reached"}}"#.utf8)
    private let morning = Date(timeIntervalSince1970: 1_756_684_800)

    private func defaults() -> UserDefaults {
        let name = "remo.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func response(_ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "http://localhost/api")!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    // MARK: Storage limit

    func testOnlyTheStorageLimitAnswerIsAFullBackup() {
        XCTAssertThrowsError(try LifeEventSync.validate(response(507), data: limitBody)) { error in
            guard case SyncError.storageLimit = error else { return XCTFail("\(error)") }
        }
        for (status, body) in [(507, Data()), (507, Data(#"{"error":{"code":"other"}}"#.utf8)), (500, limitBody)] {
            XCTAssertThrowsError(try LifeEventSync.validate(response(status), data: body)) { error in
                guard case SyncError.unavailable = error else { return XCTFail("\(error)") }
            }
        }
    }

    func testAFullKindDoesNotEndTheSyncButAnotherFailureDoes() async throws {
        let full = try await LifeEventSync.reachesStorageLimit { throw SyncError.storageLimit }
        XCTAssertTrue(full)
        let fine = try await LifeEventSync.reachesStorageLimit {}
        XCTAssertFalse(fine)
        do {
            _ = try await LifeEventSync.reachesStorageLimit { throw SyncError.unavailable }
            XCTFail("a server failure has to end the sync")
        } catch SyncError.unavailable {}
    }

    // MARK: Refused places and corrections

    private func place(_ id: String, updatedAt: TimeInterval = 100) -> NamedPlace {
        NamedPlace(id: id, name: id, latitude: 35.6813, longitude: 139.7591, updatedAt: Date(timeIntervalSince1970: updatedAt))
    }

    private func correction(_ id: String) -> TimelineCorrection {
        TimelineCorrection(id: id, kind: .joinStay, startedAt: morning, endedAt: morning.addingTimeInterval(600), createdAt: 1)
    }

    private func refuseBoth(_ database: LogDatabase) {
        database.putPlace(place("p"))
        database.putCorrection(correction("c"))
        database.flush()
        database.markPlacesSynced(database.dirtyPlaces(), refused: ["p"])
        database.markCorrectionsSynced(database.dirtyCorrections(limit: 10), refused: ["c"])
        database.flush()
    }

    func testARefusedVersionIsNotResentAndStaysCountedAfterReopening() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("refused-\(UUID().uuidString).sqlite")
        let defaults = defaults()
        let database = LogDatabase(url: url, defaults: defaults)
        refuseBoth(database)
        XCTAssertTrue(database.dirtyPlaces().isEmpty)
        XCTAssertTrue(database.dirtyCorrections(limit: 10).isEmpty)
        XCTAssertEqual(database.rejectedCount(), 2)
        XCTAssertEqual(LogDatabase(url: url, defaults: defaults).rejectedCount(), 2)
    }

    func testAChangeMakesARefusedItemUnsentAndAcceptingItEndsTheCount() {
        let database = LogDatabase(url: nil, defaults: defaults())
        refuseBoth(database)
        database.putPlace(place("p", updatedAt: 200))
        database.deleteCorrection(id: "c")
        database.flush()
        XCTAssertEqual(database.rejectedCount(), 0)
        database.markPlacesSynced(database.dirtyPlaces())
        database.markCorrectionsSynced(database.dirtyCorrections(limit: 10))
        database.flush()
        XCTAssertEqual(database.rejectedCount(), 0)
        XCTAssertFalse(database.hasPendingChanges())
    }

    func testAnAnswerForAnOlderVersionDoesNotRefuseTheEdit() {
        let database = LogDatabase(url: nil, defaults: defaults())
        database.putPlace(place("p"))
        database.flush()
        let sent = database.dirtyPlaces()
        database.putPlace(place("p", updatedAt: 200))
        database.markPlacesSynced(sent, refused: ["p"])
        database.flush()
        XCTAssertEqual(database.rejectedCount(), 0)
        XCTAssertEqual(database.dirtyPlaces().map(\.id), ["p"])
    }

    func testRemoteChangesAndAnotherAccountEndTheCount() {
        let database = LogDatabase(url: nil, defaults: defaults())
        database.claim("first")
        refuseBoth(database)
        database.applyRemotePlaces([place("p", updatedAt: 300)])
        var deleted = correction("c")
        deleted.deleted = true
        database.applyRemoteCorrections([deleted])
        database.flush()
        XCTAssertEqual(database.rejectedCount(), 0)

        database.putPlace(place("q"))
        database.flush()
        database.markPlacesSynced(database.dirtyPlaces(), refused: ["q"])
        database.claim("second")
        database.flush()
        // The new account has not been asked yet: it is waiting, not refused.
        XCTAssertEqual(database.rejectedCount(), 0)
        XCTAssertTrue(database.dirtyPlaces().map(\.id).contains("q"))
    }

    func testADatabaseOfThePreviousSchemaGainsTheRefusedMarker() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("migrate-\(UUID().uuidString).sqlite")
        let defaults = defaults()
        do {
            let database = LogDatabase(url: url, defaults: defaults)
            database.putPlace(place("p"))
            database.flush()
        }
        do {
            let connection = try SQLiteConnection(path: url.path)
            try connection.execute("ALTER TABLE places DROP COLUMN refused_epoch; ALTER TABLE corrections DROP COLUMN refused_epoch; PRAGMA user_version = 4;")
            // Nor did it have what later versions added.
            try connection.execute("""
                DROP INDEX entries_clock_boot;
                DROP INDEX entries_clock_unsettled;
                ALTER TABLE entries DROP COLUMN device_started_at;
                ALTER TABLE entries DROP COLUMN clock_boot;
                ALTER TABLE entries DROP COLUMN clock_mono_ms;
                ALTER TABLE entries DROP COLUMN clock_basis;
                DROP TABLE clock_anchors;
                """)
        }
        let database = LogDatabase(url: url, defaults: defaults)
        XCTAssertTrue(database.isAvailable)
        database.markPlacesSynced(database.dirtyPlaces(), refused: ["p"])
        database.flush()
        XCTAssertEqual(database.rejectedCount(), 1)
    }

    // MARK: Delete everything

    func testABackupWaitsForARemovalInProgress() async throws {
        let coordinator = BackupCoordinator()
        let steps = Steps()
        let started = expectation(description: "removal started")
        let removal = Task {
            try await coordinator.whileStopped {
                started.fulfill()
                try await Task.sleep(for: .milliseconds(100))
                await steps.add("removed")
            }
        }
        await fulfillment(of: [started], timeout: 5)
        // Signed out in tests, so the backup itself ends at once.
        _ = try await coordinator.synchronize(pull: true, database: LogDatabase(url: nil, defaults: UserDefaults(suiteName: UUID().uuidString)!))
        await steps.add("backup")
        try await removal.value
        let order = await steps.all
        XCTAssertEqual(order, ["removed", "backup"])
    }

    @MainActor
    func testPhotosTakenByTheDeletionAreNotImportedAgain() {
        let defaults = defaults()
        XCTAssertNil(PhotoTimelineIndexer.photoCutoff(defaults: defaults))
        XCTAssertTrue(isImportablePhoto(takenAt: morning, cutoff: nil))

        PhotoTimelineIndexer.excludePhotos(takenUpTo: morning, defaults: defaults)
        let cutoff = PhotoTimelineIndexer.photoCutoff(defaults: defaults)
        XCTAssertEqual(cutoff, morning)
        XCTAssertFalse(isImportablePhoto(takenAt: morning.addingTimeInterval(-1), cutoff: cutoff))
        XCTAssertFalse(isImportablePhoto(takenAt: morning, cutoff: cutoff))
        XCTAssertTrue(isImportablePhoto(takenAt: morning.addingTimeInterval(1), cutoff: cutoff))

        // A later deletion moves it.
        PhotoTimelineIndexer.excludePhotos(takenUpTo: morning.addingTimeInterval(60), defaults: defaults)
        XCTAssertEqual(PhotoTimelineIndexer.photoCutoff(defaults: defaults), morning.addingTimeInterval(60))
    }

    // MARK: Estimated photo location

    func testOnlyPositionsFromTheLocationLogCountAsEstimated() throws {
        let location = LogEntry(id: "l", startedAt: morning, latitude: 35.6813, longitude: 139.7591, accuracyMeters: 10, source: .location)
        let bare = LogEntry(id: "bare", startedAt: morning.addingTimeInterval(60), photoCount: 1, source: .photo)
        let exif = LogEntry(id: "exif", startedAt: morning.addingTimeInterval(7_200), latitude: 35, longitude: 139, locationSource: .exif, photoCount: 1, source: .photo)
        let shown = Dictionary(uniqueKeysWithValues: displayPhotoLogs([location, bare, exif]).map { ($0.id, $0) })

        XCTAssertTrue(isEstimatedPhotoLocation(try XCTUnwrap(shown["bare"])))
        XCTAssertFalse(isEstimatedPhotoLocation(try XCTUnwrap(shown["exif"])))
        XCTAssertFalse(isEstimatedPhotoLocation(bare))
        var applied = exif
        applied.locationSource = .inferred
        XCTAssertTrue(isEstimatedPhotoLocation(applied))
        applied.locationSource = .manual
        XCTAssertFalse(isEstimatedPhotoLocation(applied))

        // The mark belongs to the screen, not to the record.
        let encoded = try JSONEncoder().encode(try XCTUnwrap(shown["bare"]))
        XCTAssertFalse(try JSONDecoder().decode(LogEntry.self, from: encoded).isAutoPlaced)
    }
}

private actor Steps {
    private(set) var all: [String] = []
    func add(_ step: String) { all.append(step) }
}
