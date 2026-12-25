import CoreLocation
import XCTest
@testable import Remo

final class CorrectionsStorageTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "remo.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        return calendar
    }

    /// 2025-09-01 09:00 JST.
    private let morning = Date(timeIntervalSince1970: 1_756_684_800)

    private func database() -> LogDatabase {
        LogDatabase(url: nil, defaults: defaults(), calendar: { self.calendar })
    }

    private func correction(_ id: String, kind: TimelineCorrectionKind = .joinStay, from start: Date, to end: Date, deleted: Bool = false) -> TimelineCorrection {
        TimelineCorrection(id: id, kind: kind, startedAt: start, endedAt: end, createdAt: 1, source: .app, deleted: deleted)
    }

    func testSavesCorrectionsAndMarksTheDaysTheirRangeCovers() {
        let database = database()
        let start = calendar.date(bySettingHour: 23, minute: 30, second: 0, of: morning)!
        let end = start.addingTimeInterval(3_600)
        database.putCorrection(correction("c1", from: start, to: end))
        database.flush()

        XCTAssertEqual(database.corrections().map(\.id), ["c1"])
        XCTAssertEqual(Set(database.dirtyDays().map(\.day)), ["2025-09-01", "2025-09-02"])
        XCTAssertEqual(database.dirtyCorrections(limit: 10).map(\.id), ["c1"])
        XCTAssertTrue(database.hasPendingChanges())

        let sent = database.dirtyCorrections(limit: 10)
        database.markCorrectionsSynced(sent)
        database.flush()
        XCTAssertTrue(database.dirtyCorrections(limit: 10).isEmpty)

        // Undoing it keeps the row so the deletion can be sent, and detects the days again.
        database.clearDirtyDays(database.dirtyDays())
        database.deleteCorrection(id: "c1")
        database.flush()
        XCTAssertEqual(database.corrections().map(\.deleted), [true])
        XCTAssertEqual(database.dirtyCorrections(limit: 10).map(\.id), ["c1"])
        XCTAssertEqual(Set(database.dirtyDays().map(\.day)), ["2025-09-01", "2025-09-02"])
    }

    func testAppliesReceivedCorrectionsWithoutSendingThemBack() {
        let database = database()
        let start = calendar.startOfDay(for: morning)
        database.applyRemoteCorrections([correction("server", kind: .notStay, from: start, to: start.addingTimeInterval(600))])
        database.flush()

        XCTAssertEqual(database.corrections().map(\.id), ["server"])
        XCTAssertTrue(database.dirtyCorrections(limit: 10).isEmpty)
        XCTAssertEqual(database.dirtyDays().map(\.day), ["2025-09-01"])

        // A deletion from another device applies; an edit it cannot make does not.
        database.applyRemoteCorrections([correction("server", kind: .notStay, from: start, to: start.addingTimeInterval(600), deleted: true)])
        database.flush()
        XCTAssertEqual(database.corrections().map(\.deleted), [true])
        XCTAssertTrue(database.dirtyCorrections(limit: 10).isEmpty)

        // A correction created here is not replaced by one that came from the backup.
        database.putCorrection(correction("local", kind: .exclude, from: start, to: start.addingTimeInterval(600)))
        database.flush()
        database.applyRemoteCorrections([correction("local", kind: .joinStay, from: start, to: start.addingTimeInterval(600))])
        database.flush()
        XCTAssertEqual(database.correction(id: "local")?.kind, .exclude)
    }

    func testImportsOnlyMissingCorrectionsAndNewerPlaces() {
        let database = database()
        let start = calendar.startOfDay(for: morning)
        let place = NamedPlace(
            id: "home",
            name: "Home",
            latitude: 35.6813,
            longitude: 139.7591,
            radiusMeters: 200,
            anchors: [PlaceAnchor(latitude: 35.6913, longitude: 139.7691, radiusMeters: 60)],
            updatedAt: Date(timeIntervalSince1970: 100),
        )
        database.importPlaces([place])
        database.importCorrections([correction("imported", from: start, to: start.addingTimeInterval(600))])
        database.flush()

        XCTAssertEqual(database.places(), [place])
        XCTAssertEqual(database.corrections().map(\.id), ["imported"])
        XCTAssertEqual(database.dirtyPlaces().map(\.id), ["home"])
        XCTAssertEqual(database.dirtyCorrections(limit: 10).map(\.id), ["imported"])

        // A place that is already newer stays, and an existing correction is not replaced.
        database.putPlace(NamedPlace(id: "home", name: "Current", latitude: 35.6813, longitude: 139.7591, updatedAt: Date(timeIntervalSince1970: 200)))
        database.flush()
        database.importPlaces([NamedPlace(id: "home", name: "Older", latitude: 35.6813, longitude: 139.7591, updatedAt: Date(timeIntervalSince1970: 50))])
        database.importCorrections([correction("imported", kind: .exclude, from: start, to: start.addingTimeInterval(600))])
        database.flush()
        XCTAssertEqual(database.places().map(\.name), ["Current"])
        XCTAssertEqual(database.correction(id: "imported")?.kind, .joinStay)
    }

    func testDeletingEverythingRemovesCorrections() {
        let database = database()
        let start = calendar.startOfDay(for: morning)
        database.putCorrection(correction("c1", from: start, to: start.addingTimeInterval(600)))
        database.flush()
        database.clear()
        database.flush()
        XCTAssertTrue(database.corrections().isEmpty)
        XCTAssertFalse(database.hasPendingChanges())
    }

    func testPlacesRoundTripWithTheirAnchorsAndMergeTarget() {
        let database = database()
        let place = NamedPlace(
            id: "work",
            name: "Work",
            latitude: 35.6913,
            longitude: 139.7791,
            radiusMeters: 60,
            anchors: [PlaceAnchor(latitude: 35.7013, longitude: 139.7891, radiusMeters: 25)],
            mergedInto: "home",
            updatedAt: Date(timeIntervalSince1970: 1_756_684_800.125),
            deleted: true,
        )
        database.putPlace(place)
        database.flush()
        XCTAssertEqual(database.places(), [place])
    }

    func testCorrectionsComeBackFromTheApiPage() throws {
        let json = """
        {"data":{"corrections":[
          {"id":"c1","kind":"join_stay","startedAt":1000,"endedAt":2000,"createdAt":5,"source":"mcp","deleted":false},
          {"id":"c2","kind":"exclude","startedAt":3000,"endedAt":4000,"createdAt":6}
        ],"cursor":42,"hasMore":true}}
        """
        let page = try LifeEventSync.decodeCorrectionsPage(Data(json.utf8))
        XCTAssertEqual(page.cursor, 42)
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.corrections.map(\.id), ["c1", "c2"])

        let first = page.corrections[0].correction
        XCTAssertEqual(first.kind, .joinStay)
        XCTAssertEqual(first.startedAt, Date(timeIntervalSince1970: 1))
        XCTAssertEqual(first.endedAt, Date(timeIntervalSince1970: 2))
        XCTAssertEqual(first.createdAt, 5)
        XCTAssertEqual(first.source, .mcp)
        XCTAssertFalse(first.deleted)
        XCTAssertEqual(page.corrections[1].correction.source, .app)
    }

    func testMatchesTheNearestAnchorWithinItsRadiusAndIgnoresDeletedPlaces() {
        let home = NamedPlace(
            id: "home",
            name: "Home",
            latitude: 35.6821,
            longitude: 139.7672,
            radiusMeters: 100,
            anchors: [PlaceAnchor(latitude: 35.6847, longitude: 139.7690, radiusMeters: 60)],
        )
        let gone = NamedPlace(id: "gone", name: "Gone", latitude: 35.6813, longitude: 139.7671, deleted: true)
        let places = [home, gone]

        XCTAssertEqual(matchPlace(places, CLLocationCoordinate2D(latitude: 35.6821, longitude: 139.7672))?.place.id, "home")
        XCTAssertEqual(matchPlace(places, CLLocationCoordinate2D(latitude: 35.6847, longitude: 139.7690))?.anchor.radiusMeters, 60)
        // Within the anchor's radius but closer to it than to the first point.
        XCTAssertEqual(matchPlace(places, CLLocationCoordinate2D(latitude: 35.6848, longitude: 139.7690))?.place.id, "home")
        XCTAssertNil(matchPlace(places, CLLocationCoordinate2D(latitude: 35.7013, longitude: 139.7791)))
        // Deleted places never match, even where they would be nearest.
        XCTAssertNil(matchPlace([gone], CLLocationCoordinate2D(latitude: 35.6813, longitude: 139.7671)))
    }

    func testMatchesStaysAtAnyAnchorWhenTheTargetIsANamedPlace() {
        let home = NamedPlace(
            id: "home",
            name: "Home",
            latitude: 35.6821,
            longitude: 139.7672,
            radiusMeters: 100,
            anchors: [PlaceAnchor(latitude: 35.6847, longitude: 139.7690, radiusMeters: 60)],
        )
        let isVisit = visitFilter(target: CLLocationCoordinate2D(latitude: 35.6821, longitude: 139.7672), places: [home])
        XCTAssertTrue(isVisit(35.6847, 139.7690))
        XCTAssertFalse(isVisit(35.6843, 139.7651))

        // Without a named place, only stays within 100m that match no place count.
        let isNear = visitFilter(target: CLLocationCoordinate2D(latitude: 35.6813, longitude: 139.7591), places: nil)
        XCTAssertTrue(isNear(35.6818, 139.7596))
        XCTAssertFalse(isNear(35.6847, 139.7690))
    }

    func testMergingKeepsTheAnchorLimitAndCountsWhatDidNotFit() {
        let anchor = PlaceAnchor(latitude: 35, longitude: 139, radiusMeters: 100)
        let fits = mergedAnchors(Array(repeating: anchor, count: maxPlaceAnchors - 1), adding: [anchor])
        XCTAssertEqual(fits.anchors.count, maxPlaceAnchors)
        XCTAssertEqual(fits.dropped, 0)
        let full = mergedAnchors(fits.anchors, adding: [anchor, anchor])
        XCTAssertEqual(full.anchors.count, maxPlaceAnchors)
        XCTAssertEqual(full.dropped, 2)
    }
}
