import XCTest
@testable import Remo

final class OfflineCaptureTests: XCTestCase {
    func testCaptureStatusTextSeparatesOfflineFromStopped() {
        XCTAssertEqual(CaptureStatusText.settingsSubtitle(isCapturing: true, isOnline: true), "移動中は10秒、静止時は5分ごとに記録")
        XCTAssertEqual(CaptureStatusText.settingsSubtitle(isCapturing: true, isOnline: false), "GPSのみで記録中（場所名はオンライン復帰後に表示）")
        XCTAssertEqual(CaptureStatusText.settingsSubtitle(isCapturing: false, isOnline: true), "停止中")
        XCTAssertEqual(CaptureStatusText.settingsSubtitle(isCapturing: false, isOnline: false), "停止中")

        XCTAssertEqual(CaptureStatusText.pill(isRecording: true, isOnline: true), "記録中")
        XCTAssertEqual(CaptureStatusText.pill(isRecording: true, isOnline: false), "記録中（GPS）")
        XCTAssertEqual(CaptureStatusText.pill(isRecording: false, isOnline: true), "記録を停止中")
    }

    func testFailureGateRetriesAfterIntervalAndAfterReset() {
        var gate = GeocodeFailureGate(retryInterval: 60)
        let start = Date(timeIntervalSince1970: 1_000)

        XCTAssertTrue(gate.shouldAttempt("35.6812,139.7671", now: start))
        gate.recordFailure("35.6812,139.7671", now: start)
        XCTAssertFalse(gate.shouldAttempt("35.6812,139.7671", now: start.addingTimeInterval(59)))
        XCTAssertTrue(gate.shouldAttempt("35.6812,139.7671", now: start.addingTimeInterval(60)))
        XCTAssertTrue(gate.shouldAttempt("35.6900,139.7800", now: start), "another place is unaffected")

        gate.recordFailure("35.6812,139.7671", now: start)
        gate.reset()
        XCTAssertTrue(gate.shouldAttempt("35.6812,139.7671", now: start))
    }

    func testFailureGateForgetsAPlaceAfterASuccess() {
        var gate = GeocodeFailureGate(retryInterval: 60)
        let start = Date(timeIntervalSince1970: 1_000)

        gate.recordFailure("a", now: start)
        XCTAssertFalse(gate.shouldAttempt("a", now: start.addingTimeInterval(1)))
        gate.recordSuccess("a")
        XCTAssertTrue(gate.shouldAttempt("a", now: start.addingTimeInterval(1)))
    }
}
