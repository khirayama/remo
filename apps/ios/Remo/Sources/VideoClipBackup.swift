import BackgroundTasks
import Photos
import UIKit

/// Makes and uploads the low resolution clips, one video at a time, apart from
/// the sync so that converting never delays the records or location capture.
@MainActor
final class VideoClipBackup {
    static let shared = VideoClipBackup()
    static let taskIdentifier = "com.remo.timeline.video-backup"

    private var job: Task<Void, Never>?
    private var generation = 0
    private var runningForProcessingTask = false
    /// Refused by the server or unavailable: not converted again until the
    /// next launch, which would cost battery for the same answer.
    private var refused: Set<String> = []

    /// Runs while the app is on screen, or inside the processing task. Location
    /// capture keeps the app running in the background, where conversion must
    /// not start by itself.
    @discardableResult
    func start(processingTask: Bool = false) -> Task<Void, Never>? {
        guard VideoClipSettings.isEnabled(), processingTask || UIApplication.shared.applicationState != .background else { return nil }
        if processingTask { runningForProcessingTask = true }
        if let job, !job.isCancelled { return job }
        let previous = job
        generation += 1
        let current = generation
        let next = Task(priority: .utility) {
            // A cancelled run still has its temporary file to delete.
            await previous?.value
            await run()
            if current == generation {
                job = nil
                runningForProcessingTask = false
            }
        }
        job = next
        return next
    }

    /// Turning the setting off, signing out or another account.
    func cancel() {
        job?.cancel()
        runningForProcessingTask = false
    }

    func cancelForeground() {
        if !runningForProcessingTask { job?.cancel() }
    }

    /// Asks for a processing task while the setting is on.
    static func schedule() {
        guard KeychainToken.load() != nil, VideoClipSettings.isEnabled() else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
            return
        }
        let request = BGProcessingTaskRequest(identifier: taskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = true
        try? BGTaskScheduler.shared.submit(request)
    }

    private static var temporaryDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("remo-video-transcode", isDirectory: true)
    }

    /// A clip left behind by a crash holds someone's video and audio.
    static func removeTemporaryFiles() {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    /// Read off the main actor; newest first.
    private nonisolated static func libraryVideos() async -> [PHAsset] {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let result = PHAsset.fetchAssets(with: .video, options: options)
        return (0..<result.count).map { result.object(at: $0) }
    }

    private func allowed(account: String, token: String) -> Bool {
        !Task.isCancelled && AuthStore.storedUserID() == account && KeychainToken.load() == token && VideoClipSettings.isEnabled(account: account)
    }

    private func isActive(_ eventID: String) -> Bool {
        LogDatabase.shared.entry(id: eventID) != nil && !LogDatabase.shared.rejectedEntryIDs().contains(eventID)
    }

    private func run() async {
        Self.removeTemporaryFiles()
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard access == .authorized || access == .limited,
              let token = KeychainToken.load(), let account = AuthStore.storedUserID(),
              allowed(account: account, token: token), await currentPathIsUnmetered() else { return }
        let index = PhotoIndexDatabase.shared
        let records = Set(LogDatabase.shared.photoEntries().map(\.id)).subtracting(LogDatabase.shared.rejectedEntryIDs())
        let finished = index.finishedVideos(.clip)
        let waiting = VideoFrameBackup.candidates(assets: await Self.libraryVideos(), account: account, records: records)
            .filter { !finished.contains($0.key) && !refused.contains($0.key) }
        var listings: [String: [BackedUpVideo]] = [:]
        for video in waiting {
            guard allowed(account: account, token: token), await currentPathIsUnmetered() else { return }
            if listings[video.eventID] == nil {
                switch await VideoAPI.videos(eventID: video.eventID, token: token) {
                case let .videos(list): listings[video.eventID] = list
                case .failed(.skip):
                    refused.insert(video.key)
                    continue
                // The next sync reports an ended session.
                case .failed: return
                }
            }
            if listings[video.eventID]?.first(where: { $0.poster == video.poster })?.clip != nil {
                index.finishVideo(video.key, .clip, unprocessable: false)
                continue
            }
            if await upload(video, account: account, token: token) == .stopPass { return }
        }
    }

    /// Converts and uploads one video; `.stopPass` ends the run.
    private func upload(_ video: VideoCandidate, account: String, token: String) async -> PhotoBackup.Disposition {
        let index = PhotoIndexDatabase.shared
        let directory = Self.temporaryDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        let durationMs: Int
        let digest: String
        do {
            guard let source = await VideoMedia.asset(for: video.asset, allowNetwork: true) else {
                if !Task.isCancelled { refused.insert(video.key) }
                return .skip
            }
            durationMs = try await VideoMedia.transcodeClip(of: source, to: file)
            digest = VideoAPI.digest(try Data(contentsOf: file, options: .mappedIfSafe))
        } catch {
            if VideoMedia.isUnprocessable(error) {
                index.finishVideo(video.key, .clip, unprocessable: true)
            } else if !Task.isCancelled {
                refused.insert(video.key)
            }
            return .skip
        }
        // Converting takes a while: what allowed it may no longer hold.
        guard allowed(account: account, token: token) else { return .stopPass }
        guard isActive(video.eventID) else { return .skip }
        var url = URLComponents(url: VideoAPI.url(video.eventID, video.poster, "clip", digest), resolvingAgainstBaseURL: false)!
        url.queryItems = [URLQueryItem(name: "durationMs", value: String(durationMs))]
        var request = VideoAPI.request(url.url!, token: token)
        request.httpMethod = "PUT"
        request.setValue("video/mp4", forHTTPHeaderField: "Content-Type")
        request.allowsExpensiveNetworkAccess = false
        request.allowsConstrainedNetworkAccess = false
        // Streamed from the file; URLSession sets Content-Length from its size.
        guard let (body, response) = try? await AppConfig.session.upload(for: request, fromFile: file),
              let status = (response as? HTTPURLResponse)?.statusCode else { return .stopPass }
        switch PhotoBackup.disposition(for: status) {
        case .uploaded:
            index.finishVideo(video.key, .clip, unprocessable: false)
            return .uploaded
        case .skip:
            refused.insert(video.key)
            if LifeEventSync.isStorageLimit(status: status, data: body) { NSLog("[remo] video backup is full") }
            return .skip
        case .unauthorized, .stopPass:
            return .stopPass
        }
    }
}
