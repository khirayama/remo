import XCTest
@testable import Remo

final class SyncAndTimeZoneTests: XCTestCase {
    private func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private func date(_ zone: String, _ year: Int, _ month: Int, _ day: Int) -> Date {
        calendar(zone).date(from: DateComponents(year: year, month: month, day: day))!
    }

    func testSelectedDayStaysTheSameDayInAnotherZone() {
        let moved = sameCalendarDay(
            date("Asia/Tokyo", 2026, 9, 1),
            from: TimeZone(identifier: "Asia/Tokyo")!,
            calendar: calendar("Europe/London"),
            now: date("Europe/London", 2026, 9, 10),
        )
        XCTAssertEqual(moved, date("Europe/London", 2026, 9, 1))
    }

    func testSelectedDayNeverEndsUpAfterToday() {
        let moved = sameCalendarDay(
            date("Asia/Tokyo", 2026, 9, 10),
            from: TimeZone(identifier: "Asia/Tokyo")!,
            calendar: calendar("Pacific/Honolulu"),
            now: date("Pacific/Honolulu", 2026, 9, 9),
        )
        XCTAssertEqual(moved, date("Pacific/Honolulu", 2026, 9, 9))
    }

    func testFormattingFollowsTheSystemTimeZone() {
        XCTAssertEqual(RemoFormat.calendar.timeZone, TimeZone.autoupdatingCurrent)
        XCTAssertEqual(RemoFormat.time.timeZone, TimeZone.autoupdatingCurrent)
    }

    func testRefusedPlacesAndCorrectionsAreMatchedToWhatWasSent() {
        let body = Data("""
        {"data":{"accepted":1,"rejected":[
          {"kind":"place","index":0,"id":"p-1","message":"invalid name"},
          {"kind":"correction","index":2,"id":null,"message":"invalid"},
          {"kind":"correction","index":9,"id":null,"message":"invalid"}
        ]}}
        """.utf8)
        XCTAssertEqual(LifeEventSync.refusedIDs(body, sent: ["p-1", "p-2", "p-3"]), ["p-1", "p-3"])
    }

    func testAResponseWithoutRejectionsRefusesNothing() {
        XCTAssertTrue(LifeEventSync.refusedIDs(Data(#"{"data":{"accepted":2}}"#.utf8), sent: ["a", "b"]).isEmpty)
        XCTAssertTrue(LifeEventSync.refusedIDs(Data(), sent: ["a"]).isEmpty)
    }

    func testDigestListsAreBoundedAndForgetTheLeastRecentlyUsed() {
        var cache = RemoteDigestCache(limit: 2)
        cache.insert(["a"], for: "first")
        cache.insert(["b"], for: "second")
        XCTAssertEqual(cache.value(for: "first"), ["a"])
        cache.insert(["c"], for: "third")
        XCTAssertNil(cache.value(for: "second"))
        XCTAssertEqual(cache.value(for: "first"), ["a"])
        XCTAssertEqual(cache.value(for: "third"), ["c"])
        cache.removeAll()
        XCTAssertNil(cache.value(for: "first"))
    }

    func testAnEmptyDigestListIsAskedForAgain() {
        var cache = RemoteDigestCache(limit: 2)
        cache.insert([], for: "record")
        XCTAssertNil(cache.value(for: "record"))
    }

    func testLibraryIsReadAgainOnlyWhenAccessOrHistoryCanDiffer() {
        let denied = PhotoLibraryMarker(status: .denied, token: nil)
        XCTAssertFalse(denied.isOutdated(status: .denied) { _ in true })
        XCTAssertTrue(denied.isOutdated(status: .authorized) { _ in false })
        XCTAssertTrue(PhotoLibraryMarker(status: .limited, token: nil).isOutdated(status: .limited) { _ in false })
        XCTAssertTrue(PhotoLibraryMarker(status: .authorized, token: nil).isOutdated(status: .authorized) { _ in false })
    }
}
