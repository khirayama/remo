import AVKit
import Photos
import SwiftUI

/// Downloaded clips, kept so replaying does not download again. Bounded, and
/// emptied with the other remote previews.
struct VideoClipCache {
    static let shared = VideoClipCache(directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("remo-video-clips", isDirectory: true), limit: 100_000_000)

    let directory: URL
    let limit: Int

    private func url(_ key: String) -> URL {
        directory.appendingPathComponent(VideoAPI.digest(Data(key.utf8))).appendingPathExtension("mp4")
    }

    func file(for key: String) -> URL? {
        let file = url(key)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return file
    }

    /// Stores the clip and drops the least recently played ones over the limit.
    func insert(_ data: Data, for key: String) -> URL? {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = url(key)
        guard (try? data.write(to: file, options: .atomic)) != nil else { return nil }
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        var total = 0
        let newestFirst = files.compactMap { item -> (URL, Int, Date)? in
            guard let values = try? item.resourceValues(forKeys: keys) else { return nil }
            return (item, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }.sorted { $0.2 > $1.2 }
        for (item, size, _) in newestFirst {
            total += size
            if total > limit, item.lastPathComponent != file.lastPathComponent { try? FileManager.default.removeItem(at: item) }
        }
        return file
    }

    func removeAll() { try? FileManager.default.removeItem(at: directory) }
}

/// What a video can be played from, best first.
enum VideoSource {
    case local(PHAsset?)
    case clip(BackedUpVideo.Clip)
    case frames([BackedUpVideo.Frame])
    case none
}

/// The backed up clip, else the frames, else only the poster.
func remoteVideoSource(_ video: BackedUpVideo?) -> VideoSource {
    if let clip = video?.clip { return .clip(clip) }
    if let frames = video?.frames, !frames.isEmpty { return .frames(frames) }
    return .none
}

/// Playback of one video in the viewer. Nothing plays until play is tapped.
@MainActor
final class VideoPlayback: ObservableObject {
    @Published private(set) var player: AVPlayer?
    /// The poster followed by the backed up frames, when stepping through them.
    @Published private(set) var frames: [UIImage] = []
    @Published private(set) var frameIndex = 0
    @Published private(set) var stepping = false
    @Published private(set) var preparing = false
    /// False once there is nothing to play, leaving the poster.
    @Published private(set) var playable = false

    private var eventID = ""
    private var poster: String?
    private var local: PHAsset?
    private var remote: BackedUpVideo?
    private var stepper: Task<Void, Never>?
    private var preparation: Task<Void, Never>?

    /// `digest` is the tapped item's poster: a record can hold several videos.
    func load(entry: LogEntry, asset: PHAsset?, digest: String?) async {
        eventID = entry.id
        poster = digest
        local = asset
        if let digest, local == nil {
            // The tapped preview may belong to a video still on this device.
            if let id = PhotoIndexDatabase.shared.assetDigests().first(where: { $0.value == digest })?.key {
                local = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
            }
        }
        if local?.mediaType != .video { local = nil }
        if local != nil {
            playable = true
            return
        }
        await loadRemote()
        if case .none = remoteVideoSource(remote) { playable = false } else { playable = true }
    }

    private func loadRemote() async {
        if poster == nil, let local { poster = PhotoIndexDatabase.shared.assetDigests()[local.localIdentifier] }
        if poster == nil { poster = await PhotoBackup.remoteIDs(eventID: eventID).first }
        guard let token = KeychainToken.load(), case let .videos(videos) = await VideoAPI.videos(eventID: eventID, token: token) else { return }
        remote = videos.first { $0.poster == poster }
    }

    /// `autoStep` turns backed up frames over by themselves.
    func play(posterImage: UIImage?, autoStep: Bool = true) {
        if let player { player.play(); return }
        if !frames.isEmpty { step(); return }
        guard preparation == nil else { return }
        preparing = true
        preparation = Task {
            await prepare(posterImage: posterImage, autoStep: autoStep)
            preparing = false
            preparation = nil
        }
    }

    private func prepare(posterImage: UIImage?, autoStep: Bool) async {
        if let local {
            if let item = await Self.playerItem(local) {
                start(AVPlayer(playerItem: item))
                return
            }
            // The original cannot be read now (iCloud while offline).
            await loadRemote()
        }
        if case let .clip(clip) = remoteVideoSource(remote), let file = await clipFile(clip) {
            start(AVPlayer(url: file))
            return
        }
        var images: [UIImage] = posterImage.map { [$0] } ?? []
        for frame in remote?.frames ?? [] {
            if let image = await frameImage(frame) { images.append(image) }
        }
        guard !Task.isCancelled else { return }
        // The poster alone is nothing to play; try again on the next tap.
        guard images.count > (posterImage == nil ? 0 : 1) else { return }
        frames = images
        if autoStep { step() }
    }

    private func start(_ player: AVPlayer) {
        guard !Task.isCancelled else { return }
        self.player = player
        player.play()
    }

    private static func playerItem(_ asset: PHAsset) async -> AVPlayerItem? {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, _ in continuation.resume(returning: item) }
        }
    }

    private func clipFile(_ clip: BackedUpVideo.Clip) async -> URL? {
        guard let account = AuthStore.storedUserID(), let poster, let token = KeychainToken.load() else { return nil }
        let key = "\(account):\(eventID):\(clip.digest)"
        if let file = VideoClipCache.shared.file(for: key) { return file }
        let request = VideoAPI.request(VideoAPI.url(eventID, poster, "clip", clip.digest), token: token)
        guard let (data, response) = try? await AppConfig.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              // Signing out while downloading empties the cache for a reason.
              AuthStore.storedUserID() == account else { return nil }
        return VideoClipCache.shared.insert(data, for: key)
    }

    private func frameImage(_ frame: BackedUpVideo.Frame) async -> UIImage? {
        guard let poster, let token = KeychainToken.load() else { return nil }
        let request = VideoAPI.request(VideoAPI.url(eventID, poster, "frames", String(frame.positionMs), frame.digest), token: token)
        guard let (data, response) = try? await AppConfig.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return UIImage(data: data)
    }

    private func step() {
        stepper?.cancel()
        stepping = true
        stepper = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1200))
                guard !Task.isCancelled, !frames.isEmpty else { return }
                frameIndex = (frameIndex + 1) % frames.count
            }
        }
    }

    func nextFrame() {
        pauseFrames()
        if !frames.isEmpty { frameIndex = (frameIndex + 1) % frames.count }
    }

    func pauseFrames() {
        stepper?.cancel()
        stepping = false
    }

    func release() {
        preparation?.cancel()
        pauseFrames()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
}
