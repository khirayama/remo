import Foundation

/// The wording shared by the home pill and Settings. Keeping it in one place
/// makes it obvious that an offline device keeps recording from GNSS.
enum CaptureStatusText {
    static let recording = "移動中は10秒、静止時は5分ごとに記録"
    static let offline = "GPSのみで記録中（場所名はオンライン復帰後に表示）"
    static let stopped = "停止中"

    static let recordingPill = "記録中"
    static let offlinePill = "記録中（GPS）"
    static let stoppedPill = "記録を停止中"

    /// iOS cannot relaunch a terminated app from location events while the
    /// cellular radio is off, so say what the user has to do themselves.
    static let offlineFooter = "機内モード中もWi-Fiをオンにすると測位が速くなります。アプリを終了した場合は、開き直すまで再開されません"

    static func settingsSubtitle(isCapturing: Bool, isOnline: Bool) -> String {
        guard isCapturing else { return stopped }
        return isOnline ? recording : offline
    }

    static func pill(isRecording: Bool, isOnline: Bool) -> String {
        guard isRecording else { return stoppedPill }
        return isOnline ? recordingPill : offlinePill
    }
}
