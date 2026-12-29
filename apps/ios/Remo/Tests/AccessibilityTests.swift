import XCTest
@testable import Remo

final class AccessibilityTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        return calendar
    }

    private func date(_ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        RemoFormat.calendar.date(from: DateComponents(year: 2026, month: 9, day: day, hour: hour, minute: minute))!
    }

    func testSpokenLabelLeavesOutMissingParts() {
        XCTAssertEqual(spokenLabel(["滞在", nil, "", "30分"]), "滞在、30分")
    }

    func testSpokenTimeRange() {
        XCTAssertEqual(spokenTimeRange(date(1, 9), date(1, 10, 30)), "09:00から10:30まで")
        XCTAssertEqual(spokenTimeRange(date(1, 9), nil), "09:00")
    }

    func testSpokenDaySummary() {
        XCTAssertEqual(
            spokenDaySummary(date: date(1), distance: 1_500, stayCount: 2, mediaCount: 3, sleep: 3600),
            "9月1日（火）、1.5 km、滞在 2、写真と動画 3件、睡眠 1時間",
        )
        XCTAssertEqual(spokenDaySummary(date: date(1), distance: 0, stayCount: 0, mediaCount: 0, sleep: 0), "9月1日（火）、記録はありません")
    }

    func testSteppedDayStopsAtToday() {
        let calendar = calendar
        func day(_ day: Int) -> Date { calendar.date(from: DateComponents(year: 2026, month: 9, day: day))! }
        let now = day(10).addingTimeInterval(3600)
        XCTAssertEqual(steppedDay(from: day(5), by: -1, now: now, calendar: calendar), day(4))
        XCTAssertEqual(steppedDay(from: day(5), by: -7, now: now, calendar: calendar), calendar.date(from: DateComponents(year: 2026, month: 8, day: 29)))
        XCTAssertEqual(steppedDay(from: day(5), by: 7, now: now, calendar: calendar), day(10))
        XCTAssertNil(steppedDay(from: day(10), by: 1, now: now, calendar: calendar))
        XCTAssertNil(steppedDay(from: day(10), by: 7, now: now, calendar: calendar))
    }
}
