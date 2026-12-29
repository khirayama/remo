import Foundation

/// The wording shared by the home pill and Settings. Keeping it in one place
/// makes it obvious that an offline device keeps recording from GNSS.
enum CaptureStatusText {
    static var recording: String { tr("移動中は10秒、静止時は5分ごとに記録") }
    static var offline: String { tr("GPSのみで記録中（場所名はオンライン復帰後に表示）") }
    static var stopped: String { tr("停止中") }

    static var recordingPill: String { tr("記録中") }
    static var offlinePill: String { tr("記録中（GPS）") }
    static var stoppedPill: String { tr("記録を停止中") }

    /// iOS cannot relaunch a terminated app from location events while the
    /// cellular radio is off, so say what the user has to do themselves.
    static var offlineFooter: String { tr("機内モード中もWi-Fiをオンにすると測位が速くなります。アプリを終了した場合は、開き直すまで再開されません") }

    static func settingsSubtitle(isCapturing: Bool, isOnline: Bool) -> String {
        guard isCapturing else { return stopped }
        return isOnline ? recording : offline
    }

    static func pill(isRecording: Bool, isOnline: Bool) -> String {
        guard isRecording else { return stoppedPill }
        return isOnline ? recordingPill : offlinePill
    }
}
