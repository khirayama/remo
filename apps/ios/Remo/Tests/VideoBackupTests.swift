import AVFoundation
import XCTest
@testable import Remo

final class VideoBackupTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// At the screen's scale a detailed photo came out three times as large and
    /// never fit the size limit, so it was never backed up.
    @MainActor
    func testPhotoPreviewIsAtMost640PixelsAndFitsTheLimit() throws {
        let side = 1_024
        var seed: UInt32 = 1
        let noise = (0..<side * side * 4).map { _ -> UInt8 in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            // Softer than pure noise, which no real photo looks like.
            return 96 + UInt8(truncatingIfNeeded: seed >> 24) / 4
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(noise) as CFData))
        let image = try XCTUnwrap(CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent))
        let data = try XCTUnwrap(PhotoBackup.jpeg(UIImage(cgImage: image)))
        let preview = try XCTUnwrap(UIImage(data: data)?.cgImage)
        XCTAssertLessThanOrEqual(max(preview.width, preview.height), 640)
        XCTAssertLessThanOrEqual(data.count, 160_000)
    }

    func testFramePositionsMatchTheSharedFixture() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../shared/fixtures/video").standardized
        struct Case: Decodable { let durationMs: Int; let positionsMs: [Int] }
        let cases = try JSONDecoder().decode([Case].self, from: Data(contentsOf: root.appendingPathComponent("frame-positions.expected.json")))
        XCTAssertFalse(cases.isEmpty)
        for item in cases { XCTAssertEqual(videoFramePositions(item.durationMs), item.positionsMs, "\(item.durationMs)") }
    }

    func testClipSizeBoundsTheShortSideWithoutEnlarging() {
        for (width, height, expected) in [(1920, 1080, (852, 480)), (1080, 1920, (480, 852)), (3840, 2160, (852, 480)), (640, 360, (640, 360)), (481, 361, (480, 360)), (1080, 1080, (480, 480))] {
            let size = videoClipSize(width: width, height: height)
            XCTAssertEqual(size.width, expected.0, "\(width)x\(height)")
            XCTAssertEqual(size.height, expected.1, "\(width)x\(height)")
        }
    }

    func testParsesTheVideoList() throws {
        let body = #"{"data":[{"poster":"p1","frames":[{"positionMs":1000,"digest":"f1"}],"clip":{"digest":"c1","sizeBytes":10,"durationMs":2000}},{"poster":"p2","frames":[],"clip":null}]}"#
        let videos = try BackedUpVideo.list(from: Data(body.utf8))
        XCTAssertEqual(videos.map(\.poster), ["p1", "p2"])
        XCTAssertEqual(videos[0].frames, [.init(positionMs: 1000, digest: "f1")])
        XCTAssertEqual(videos[0].clip, .init(digest: "c1", sizeBytes: 10, durationMs: 2000))
        XCTAssertNil(videos[1].clip)
        XCTAssertThrowsError(try BackedUpVideo.list(from: Data("{}".utf8)))
    }

    func testRemoteSourcePrefersTheClipThenTheFrames() {
        let frame = BackedUpVideo.Frame(positionMs: 1, digest: "f")
        let clip = BackedUpVideo.Clip(digest: "c", sizeBytes: 1, durationMs: 1)
        if case .clip = remoteVideoSource(BackedUpVideo(poster: "p", frames: [frame], clip: clip)) {} else { XCTFail("clip") }
        if case .frames = remoteVideoSource(BackedUpVideo(poster: "p", frames: [frame], clip: nil)) {} else { XCTFail("frames") }
        if case .none = remoteVideoSource(BackedUpVideo(poster: "p", frames: [], clip: nil)) {} else { XCTFail("empty") }
        if case .none = remoteVideoSource(nil) {} else { XCTFail("missing") }
    }

    @MainActor
    func testResponsesAreClassifiedLikePreviewUploads() {
        for (status, expected) in [(204, PhotoBackup.Disposition.uploaded), (401, .unauthorized), (429, .stopPass), (503, .stopPass), (404, .skip), (409, .skip), (507, .skip)] {
            XCTAssertEqual(PhotoBackup.disposition(for: status), expected, "\(status)")
        }
        XCTAssertEqual(PhotoBackup.disposition(for: nil), .stopPass)
    }

    func testOnlyFailuresOfTheVideoItselfAreUnprocessable() {
        func error(_ code: AVError.Code) -> NSError { NSError(domain: AVFoundationErrorDomain, code: code.rawValue) }
        XCTAssertTrue(VideoMedia.isUnprocessable(VideoMedia.Unprocessable()))
        XCTAssertTrue(VideoMedia.isUnprocessable(error(.decodeFailed)))
        XCTAssertFalse(VideoMedia.isUnprocessable(error(.operationInterrupted)))
        XCTAssertFalse(VideoMedia.isUnprocessable(error(.diskFull)))
        XCTAssertFalse(VideoMedia.isUnprocessable(CancellationError()))
    }

    func testMarkersSurviveReopeningAndTheIndexMigration() throws {
        let url = directory.appendingPathComponent("index.sqlite")
        // An index from before videos were backed up.
        do {
            let connection = try SQLiteConnection(path: url.path)
            try connection.execute("CREATE TABLE uploads (marker TEXT PRIMARY KEY NOT NULL, digest TEXT); INSERT INTO uploads VALUES ('m', 'd');")
        }
        let index = PhotoIndexDatabase(path: url.path)
        XCTAssertEqual(index.uploadedMarkers(), ["m": "d"])
        XCTAssertTrue(index.finishedVideos(.frames).isEmpty)
        index.finishVideo("video", .frames, unprocessable: false)
        index.finishVideo("broken", .clip, unprocessable: true)

        let reopened = PhotoIndexDatabase(path: url.path)
        XCTAssertEqual(reopened.finishedVideos(.frames), ["video"])
        XCTAssertEqual(reopened.finishedVideos(.clip), ["broken"])
        reopened.clear()
        XCTAssertTrue(reopened.finishedVideos(.frames).isEmpty)
        XCTAssertTrue(reopened.finishedVideos(.clip).isEmpty)
    }

    func testTheSettingIsOffByDefaultAndPerAccount() {
        let name = "remo.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertFalse(VideoClipSettings.isEnabled(account: "a", defaults: defaults))
        VideoClipSettings.setEnabled(true, account: "a", defaults: defaults)
        XCTAssertTrue(VideoClipSettings.isEnabled(account: "a", defaults: defaults))
        XCTAssertFalse(VideoClipSettings.isEnabled(account: "b", defaults: defaults))
        XCTAssertFalse(VideoClipSettings.isEnabled(account: nil, defaults: defaults))
    }

    func testTheClipCacheDropsTheLeastRecentlyPlayed() throws {
        let cache = VideoClipCache(directory: directory.appendingPathComponent("clips"), limit: 25)
        let old = try XCTUnwrap(cache.insert(Data(count: 10), for: "old"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -100)], ofItemAtPath: old.path)
        _ = cache.insert(Data(count: 10), for: "newer")
        _ = cache.insert(Data(count: 10), for: "newest")
        XCTAssertNil(cache.file(for: "old"))
        XCTAssertNotNil(cache.file(for: "newer"))
        XCTAssertNotNil(cache.file(for: "newest"))
        cache.removeAll()
        XCTAssertNil(cache.file(for: "newest"))
    }

    // MARK: Conversion of generated videos

    func testConvertsARotatedVideoWithoutSoundToASmallUprightClip() async throws {
        let source = try await makeVideo(width: 1280, height: 720, seconds: 3, rotated: true, audio: false)
        let output = directory.appendingPathComponent("clip.mp4")
        let durationMs = try await VideoMedia.transcodeClip(of: AVURLAsset(url: source), to: output)
        XCTAssertEqual(Double(durationMs), 3000, accuracy: 100)

        let clip = AVURLAsset(url: output)
        let track = try await clip.loadTracks(withMediaType: .video)[0]
        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
        XCTAssertEqual(size, CGSize(width: 480, height: 852))
        XCTAssertEqual(transform, .identity)
        let audio = try await clip.loadTracks(withMediaType: .audio)
        XCTAssertTrue(audio.isEmpty)
        let data = try Data(contentsOf: output)
        XCTAssertLessThanOrEqual(data.count, VideoMedia.maximumClipBytes)
        let moov = try XCTUnwrap(data.range(of: Data("moov".utf8))?.lowerBound)
        let mdat = try XCTUnwrap(data.range(of: Data("mdat".utf8))?.lowerBound)
        XCTAssertLessThan(moov, mdat)
    }

    func testCutsALongVideoWithSoundAtSixtySeconds() async throws {
        let source = try await makeVideo(width: 320, height: 240, seconds: 65, rotated: false, audio: true)
        let output = directory.appendingPathComponent("long.mp4")
        let durationMs = try await VideoMedia.transcodeClip(of: AVURLAsset(url: source), to: output)
        XCTAssertEqual(Double(durationMs), 60_000, accuracy: 200)
        XCTAssertLessThanOrEqual(durationMs, 61_000)
        let clip = AVURLAsset(url: output)
        let video = try await clip.loadTracks(withMediaType: .video)[0]
        let size = try await video.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 320, height: 240))
        let audio = try await clip.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 1)
    }

    func testTakesUprightFramesWithinTheLimits() async throws {
        let source = try await makeVideo(width: 1280, height: 720, seconds: 8, rotated: true, audio: false)
        let frames = try await VideoMedia.frames(of: AVURLAsset(url: source), skipping: [3000])
        XCTAssertEqual(frames.map(\.positionMs), [1000, 5000, 7000])
        for frame in frames {
            XCTAssertLessThanOrEqual(frame.data.count, VideoMedia.maximumFrameBytes)
            let image = try XCTUnwrap(UIImage(data: frame.data)?.cgImage)
            XCTAssertEqual(image.width, 360)
            XCTAssertEqual(image.height, 640)
        }
    }

    /// A gray video, one frame a tenth of a second, with an optional tone.
    private func makeVideo(width: Int, height: Int, seconds: Int, rotated: Bool, audio: Bool) async throws -> URL {
        let url = directory.appendingPathComponent("\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
        if rotated { video.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(height), ty: 0) }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(video)
        var sound: AVAssetWriterInput?
        if audio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000])
            writer.add(input)
            sound = input
        }
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        let pixels = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels), 0x80, CVPixelBufferGetDataSize(pixels))
        CVPixelBufferUnlockBaseAddress(pixels, [])

        var frame = 0
        var second = 0
        while frame < seconds * 10 || (sound != nil && second < seconds) {
            var waiting = true
            if frame < seconds * 10, video.isReadyForMoreMediaData {
                XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10)))
                frame += 1
                if frame == seconds * 10 { video.markAsFinished() }
                waiting = false
            }
            if let sound, second < seconds, sound.isReadyForMoreMediaData {
                XCTAssertTrue(sound.append(try tone(startingAt: second)))
                second += 1
                if second == seconds { sound.markAsFinished() }
                waiting = false
            }
            if waiting { try await Task.sleep(for: .milliseconds(2)) }
        }
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(seconds), timescale: 1))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        return url
    }

    /// One second of a square wave as 16-bit mono PCM.
    private func tone(startingAt second: Int) throws -> CMSampleBuffer {
        let rate = 44_100
        var description = AudioStreamBasicDescription(mSampleRate: Float64(rate), mFormatID: kAudioFormatLinearPCM, mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked, mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        let samples = (0..<rate).map { Int16(($0 / 50) % 2 == 0 ? 4_000 : -4_000) }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: rate * 2, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: rate * 2, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        let data = try XCTUnwrap(block)
        _ = samples.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: data, offsetIntoDestination: 0, dataLength: rate * 2) }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: data, formatDescription: try XCTUnwrap(format), sampleCount: rate, presentationTimeStamp: CMTime(value: CMTimeValue(second * rate), timescale: CMTimeScale(rate)), packetDescriptions: nil, sampleBufferOut: &sample)
        return try XCTUnwrap(sample)
    }
}
