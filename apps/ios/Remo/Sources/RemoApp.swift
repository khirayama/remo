import BackgroundTasks
import Photos
import SwiftUI
import UIKit

@MainActor
final class RemoAppDelegate: NSObject, UIApplicationDelegate {
    private static let refreshIdentifier = "com.remo.timeline.backup-refresh"

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // After the system relaunches the app for a location event (the app was
        // terminated, or the phone restarted), no view is created: recording
        // has to start from here.
        AutomaticCaptureService.shared.resumeInBackground()
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshIdentifier, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                await Self.runBackup(refreshTask)
            }
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: VideoClipBackup.taskIdentifier, using: nil) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                await Self.runVideoBackup(processingTask)
            }
        }
        VideoClipBackup.removeTemporaryFiles()
        Self.scheduleBackup()
        // A SwiftUI app lives in scenes, and then `applicationDidEnterBackground`
        // is never called on the delegate; the notification still arrives.
        NotificationCenter.default.addObserver(self, selector: #selector(didEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        return true
    }

    @objc private func didEnterBackground() {
        // Capture writes are queued; let the last fix reach SQLite before the
        // process can be suspended.
        LogDatabase.shared.flush()
        VideoClipBackup.shared.cancelForeground()
        Self.scheduleBackup()
    }

    private static func scheduleBackup() {
        // Without an account there is nothing to back up, so do not wake the
        // app (and spend battery) just to read the Keychain.
        guard KeychainToken.load() != nil else { return }
        let request = BGAppRefreshTaskRequest(identifier: refreshIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
        VideoClipBackup.schedule()
    }

    private static func runVideoBackup(_ task: BGProcessingTask) async {
        let completion = OnceCompletion()
        task.expirationHandler = {
            Task { @MainActor in VideoClipBackup.shared.cancel() }
            completion.run { task.setTaskCompleted(success: false) }
        }
        await VideoClipBackup.shared.start(processingTask: true)?.value
        // Asked for again: what is left, or videos taken later.
        VideoClipBackup.schedule()
        completion.run { task.setTaskCompleted(success: true) }
    }

    private static func runBackup(_ task: BGAppRefreshTask) async {
        // The system may expire the task while the sync is still running, so
        // completion is guarded: `BGTaskScheduler` expects exactly one call.
        let completion = OnceCompletion()
        let work = Task { try await backUp() }
        task.expirationHandler = {
            // Stop the network work the task no longer has time for.
            Task { await BackupCoordinator.shared.cancel() }
            work.cancel()
            completion.run { task.setTaskCompleted(success: false) }
        }
        defer { scheduleBackup() }
        guard KeychainToken.load() != nil else {
            completion.run { task.setTaskCompleted(success: true) }
            return
        }
        do {
            // The same coordinator as the foreground sync: the two never run at
            // once, and what the download returns is applied record by record,
            // so a sample captured meanwhile is never dropped.
            try await work.value
            completion.run { task.setTaskCompleted(success: true) }
        } catch {
            completion.run { task.setTaskCompleted(success: false) }
        }
    }

    private static func backUp() async throws {
        let outcome = try await BackupCoordinator.shared.synchronize(pull: true)
        try Task.checkCancellation()
        // Previews follow the records, as in the foreground. Without access
        // to the library there is nothing to read them from. No scan runs
        // here: only photos the last scan assigned to a record are sent.
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard case .synced = outcome, access == .authorized || access == .limited else { return }
        _ = try await PhotoBackup.uploadPending(assets: PhotoLibraryStore.fetchAssets(), database: .shared)
        try Task.checkCancellation()
    }
}

/// Runs an action at most once, from any thread. A background task can expire
/// while its sync returns at the same moment; only the first finish counts.
final class OnceCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false

    func run(_ action: () -> Void) {
        lock.lock()
        let shouldRun = !completed
        if shouldRun { completed = true }
        lock.unlock()
        if shouldRun { action() }
    }
}

@main
struct RemoApp: App {
    @UIApplicationDelegateAdaptor(RemoAppDelegate.self) private var appDelegate
    @StateObject private var auth = AuthStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(auth)
        }
        .commands { RemoCommands() }
    }
}
