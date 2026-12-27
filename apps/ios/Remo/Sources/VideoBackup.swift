import CryptoKit
import Foundation
import Network
import Photos

// Video backup (docs/VIDEO-BACKUP.md): still frames of every video and, when
// the device setting is on, a low resolution clip. Both are addressed by the
// record and the "poster", the preview digest that was already uploaded.

/// Where the frames of a video of `durationMs` are taken. Integer arithmetic
/// only, so every platform gets the same positions.
func videoFramePositions(_ durationMs: Int) -> [Int] {
    guard durationMs > 0 else { return [] }
    let count = durationMs >= 60_000 ? 6 : min(4, max(1, durationMs / 2_000))
    return (0..<count).map { durationMs * (2 * $0 + 1) / (2 * count) }
}

/// The pixel size of a clip for a video shown at `width` x `height`: the short
/// side is at most 480, never enlarged, and both sides are even for H.264.
func videoClipSize(width: Int, height: Int) -> (width: Int, height: Int) {
    let scale = min(1, 480 / Double(max(1, min(width, height))))
    // The epsilon keeps 1080 * (480 / 1080) from rounding down to 479.
    func even(_ side: Int) -> Int { max(2, Int(Double(side) * scale + 1e-6) / 2 * 2) }
    return (even(width), even(height))
}

/// What the backup holds for one video, from `GET /photos/:eventId/videos`.
struct BackedUpVideo: Decodable, Equatable {
    struct Frame: Decodable, Equatable {
        let positionMs: Int
        let digest: String
    }

    struct Clip: Decodable, Equatable {
        let digest: String
        let sizeBytes: Int
        let durationMs: Int
    }

    let poster: String
    let frames: [Frame]
    let clip: Clip?

    static func list(from data: Data) throws -> [BackedUpVideo] {
        struct Response: Decodable { let data: [BackedUpVideo] }
        return try JSONDecoder().decode(Response.self, from: data).data
    }
}

/// The setting is kept per account on this device and is off until turned on.
enum VideoClipSettings {
    private static func key(_ account: String) -> String { "remo.video-clip.enabled.\(account)" }

    static func isEnabled(account: String? = AuthStore.storedUserID(), defaults: UserDefaults = .standard) -> Bool {
        account.map { defaults.bool(forKey: key($0)) } ?? false
    }

    static func setEnabled(_ enabled: Bool, account: String? = AuthStore.storedUserID(), defaults: UserDefaults = .standard) {
        guard let account else { return }
        defaults.set(enabled, forKey: key(account))
    }
}

/// The two things made per video, each with its own completion marker.
enum VideoBackupKind: String {
    case frames, clip
}

/// A video whose poster is in the backup, so frames and a clip can be added.
struct VideoCandidate {
    let asset: PHAsset
    let eventID: String
    let poster: String
    /// Account, asset, modification, record and poster: a change to any of
    /// them makes the video unfinished again.
    let key: String
}

enum VideoAPI {
    static func url(_ eventID: String, _ path: String...) -> URL {
        var result = AppConfig.apiBaseURL.appendingPathComponent("api/v1/photos").appendingPathComponent(eventID)
        for component in path { result.appendPathComponent(component) }
        return result
    }

    static func request(_ url: URL, token: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    enum Listing {
        case videos([BackedUpVideo])
        case failed(PhotoBackup.Disposition)
    }

    static func videos(eventID: String, token: String) async -> Listing {
        guard let (data, response) = try? await AppConfig.data(for: request(url(eventID, "videos"), token: token)),
              let status = (response as? HTTPURLResponse)?.statusCode else { return .failed(.stopPass) }
        let disposition = await PhotoBackup.disposition(for: status)
        guard disposition == .uploaded else { return .failed(disposition) }
        guard let videos = try? BackedUpVideo.list(from: data) else { return .failed(.stopPass) }
        return .videos(videos)
    }
}

/// Wi-Fi or another path that is neither metered nor in Low Data Mode.
func currentPathIsUnmetered() async -> Bool {
    let monitor = NWPathMonitor()
    let once = OnceCompletion()
    return await withCheckedContinuation { continuation in
        monitor.pathUpdateHandler = { path in
            once.run {
                continuation.resume(returning: path.status == .satisfied && !path.isExpensive && !path.isConstrained)
                monitor.cancel()
            }
        }
        monitor.start(queue: .global(qos: .utility))
    }
}

/// Uploads the frames of videos; runs as the second half of the preview pass.
@MainActor
enum VideoFrameBackup {
    /// Decoding video is slow; a pass that reaches this asks for another one.
    private static let videosPerPass = 10
    /// Refused by the server: not decoded again until the next launch.
    private static var refused: Set<String> = []
    /// Not readable now; they go last so they do not use up every pass before
    /// the others.
    private static var postponed: Set<String> = []

    /// The videos of `assets` whose poster is uploaded. A poster stored as ""
    /// (uploaded before digests were kept) waits until it is learnt.
    static func candidates(assets: [PHAsset], account: String, records: Set<String>) -> [VideoCandidate] {
        let markers = PhotoIndexDatabase.shared.uploadedMarkers()
        return assets.compactMap { asset in
            guard asset.mediaType == .video, let eventID = PhotoTimelineIndexer.eventID(for: asset), records.contains(eventID) else { return nil }
            let marker = PhotoBackup.uploadMarker(account: account, asset: asset, eventID: eventID)
            guard let poster = markers[marker], !poster.isEmpty else { return nil }
            return VideoCandidate(asset: asset, eventID: eventID, poster: poster, key: "\(marker).\(poster)")
        }
    }

    static func uploadPending(assets: [PHAsset], records: Set<String>, account: String, token: String) async throws -> (pending: Bool, more: Bool, storageFull: Bool) {
        let index = PhotoIndexDatabase.shared
        let finished = index.finishedVideos(.frames)
        var waiting = candidates(assets: assets, account: account, records: records).filter { !finished.contains($0.key) }
        var pending = waiting.contains { refused.contains($0.key) }
        waiting.removeAll { refused.contains($0.key) }
        guard !waiting.isEmpty else { return (pending, false, false) }
        waiting = waiting.filter { !postponed.contains($0.key) } + waiting.filter { postponed.contains($0.key) }
        var listings: [String: [BackedUpVideo]] = [:]
        var attempted = 0
        var completed = 0
        var storageFull = false
        for video in waiting {
            guard !Task.isCancelled, AuthStore.storedUserID() == account else { return (true, false, storageFull) }
            if attempted >= videosPerPass { return (true, completed > 0, storageFull) }
            // The server may already have them, for example after a reinstall.
            if listings[video.eventID] == nil {
                switch await VideoAPI.videos(eventID: video.eventID, token: token) {
                case let .videos(list): listings[video.eventID] = list
                case .failed(.unauthorized): throw SyncError.unauthorized
                case .failed(.skip):
                    pending = true
                    refused.insert(video.key)
                    continue
                case .failed: return (true, false, storageFull)
                }
            }
            let existing = Set(listings[video.eventID]?.first { $0.poster == video.poster }?.frames.map(\.positionMs) ?? [])
            // Compared by count without opening the video, which may have to
            // be downloaded. Slow motion plays longer than `duration` says.
            let expected = videoFramePositions(Int(video.asset.duration * 1000)).count
            if !video.asset.mediaSubtypes.contains(.videoHighFrameRate), expected > 0, existing.count >= expected {
                index.finishVideo(video.key, .frames, unprocessable: false)
                continue
            }
            attempted += 1
            // Originals that live only in iCloud are large: never fetched over
            // a metered network just to take a few frames.
            let unmetered = await currentPathIsUnmetered()
            let frames: [(positionMs: Int, data: Data)]
            do {
                guard let source = await VideoMedia.asset(for: video.asset, allowNetwork: unmetered) else {
                    pending = true
                    postponed.insert(video.key)
                    continue
                }
                frames = try await VideoMedia.frames(of: source, skipping: existing)
            } catch {
                if VideoMedia.isUnprocessable(error) {
                    index.finishVideo(video.key, .frames, unprocessable: true)
                } else {
                    pending = true
                    postponed.insert(video.key)
                }
                continue
            }
            var skipped = false
            for frame in frames {
                guard !Task.isCancelled, AuthStore.storedUserID() == account else { return (true, false, storageFull) }
                var upload = VideoAPI.request(VideoAPI.url(video.eventID, video.poster, "frames", String(frame.positionMs), VideoAPI.digest(frame.data)), token: token)
                upload.httpMethod = "PUT"
                upload.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
                upload.httpBody = frame.data
                guard let (body, response) = try? await AppConfig.data(for: upload), let http = response as? HTTPURLResponse else {
                    return (true, false, storageFull)
                }
                switch PhotoBackup.disposition(for: http.statusCode) {
                case .uploaded: continue
                case .unauthorized: throw SyncError.unauthorized
                case .stopPass: return (true, false, storageFull)
                case .skip:
                    skipped = true
                    if LifeEventSync.isStorageLimit(status: http.statusCode, data: body) { storageFull = true }
                }
                break
            }
            if skipped {
                pending = true
                refused.insert(video.key)
            } else {
                index.finishVideo(video.key, .frames, unprocessable: false)
                postponed.remove(video.key)
                completed += 1
            }
            await Task.yield()
        }
        return (pending, false, storageFull)
    }
}
