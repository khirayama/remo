import AVFoundation
import Photos
import UIKit

/// Reading library videos and making the frames and the clip from them.
/// Nothing here runs on the main actor.
enum VideoMedia {
    static let maximumFrameBytes = 160_000
    static let maximumClipBytes = 12_000_000

    /// The video cannot be turned into what was asked for until it changes.
    struct Unprocessable: Error {}

    /// Only failures of the video itself. Interruption (the app went to the
    /// background), a full disk and the like are tried again.
    static func isUnprocessable(_ error: Error) -> Bool {
        if error is Unprocessable { return true }
        let error = error as NSError
        guard error.domain == AVFoundationErrorDomain else { return false }
        let permanent: [AVError.Code] = [.decodeFailed, .fileFormatNotRecognized, .fileFailedToParse, .decoderNotFound, .invalidSourceMedia, .contentIsProtected]
        return permanent.contains { $0.rawValue == error.code }
    }

    /// The video as Photos shows it: an edited file, or a composition for slow
    /// motion. Nil when it cannot be had now.
    static func asset(for asset: PHAsset, allowNetwork: Bool) async -> AVAsset? {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = allowNetwork
        options.version = .current
        options.deliveryMode = .highQualityFormat
        let request = PendingRequest()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                request.start(continuation) {
                    PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { result, _, _ in request.finish(result) }
                }
            }
        } onCancel: {
            request.cancel()
        }
    }

    /// The JPEGs at the frame positions, except those already backed up.
    static func frames(of asset: AVAsset, skipping existing: Set<Int> = []) async throws -> [(positionMs: Int, data: Data)] {
        let seconds = try await asset.load(.duration).seconds
        let positions = videoFramePositions(seconds.isFinite ? Int(seconds * 1000) : 0)
        guard !positions.isEmpty, let track = try await asset.loadTracks(withMediaType: .video).first else { throw Unprocessable() }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 10)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
        // HDR is tone mapped to SDR; without this the frames look washed out.
        if try await track.load(.mediaCharacteristics).contains(.containsHDRVideo) {
            generator.videoComposition = try await sdrComposition(of: asset)
        }
        var result: [(positionMs: Int, data: Data)] = []
        for position in positions where !existing.contains(position) {
            try Task.checkCancellation()
            let image = try await generator.image(at: CMTime(value: CMTimeValue(position), timescale: 1000)).image
            guard let data = jpeg(image) else { throw Unprocessable() }
            result.append((position, data))
        }
        return result
    }

    private static func jpeg(_ frame: CGImage) -> Data? {
        for side in [640.0, 512.0, 384.0] {
            let scale = min(1, side / Double(max(frame.width, frame.height)))
            let size = CGSize(width: max(1, (Double(frame.width) * scale).rounded(.down)), height: max(1, (Double(frame.height) * scale).rounded(.down)))
            let format = UIGraphicsImageRendererFormat()
            // One point is one pixel, and the colors are sRGB.
            format.scale = 1
            format.opaque = true
            format.preferredRange = .standard
            let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                UIImage(cgImage: frame).draw(in: CGRect(origin: .zero, size: size))
            }
            for quality in [0.76, 0.62, 0.48] {
                if let data = image.jpegData(compressionQuality: quality), data.count <= maximumFrameBytes { return data }
            }
        }
        return nil
    }

    /// Applies the track's rotation and converts to Rec.709.
    private static func sdrComposition(of asset: AVAsset) async throws -> AVMutableVideoComposition {
        let composition = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        return composition
    }

    /// Writes the first 60 seconds as an H.264 and AAC MP4 and returns its
    /// length in milliseconds. A reader and writer, because the export presets
    /// do not bound the bitrate.
    static func transcodeClip(of asset: AVAsset, to output: URL) async throws -> Int {
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Unprocessable() }
        let length = try await asset.load(.duration)
        guard length.seconds.isFinite, length.seconds > 0 else { throw Unprocessable() }
        let range = CMTimeRange(start: .zero, duration: CMTimeMinimum(length, CMTime(value: 60, timescale: 1)))
        let composition = try await sdrComposition(of: asset)
        // Slow motion and 60 fps would spend the bitrate on frames.
        if try await video.load(.nominalFrameRate) > 30.5 {
            composition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
            composition.frameDuration = CMTime(value: 1, timescale: 30)
        }
        let size = videoClipSize(width: Int(composition.renderSize.width), height: Int(composition.renderSize.height))

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        // Puts the moov atom first so playback can start before the download ends.
        writer.shouldOptimizeForNetworkUse = true

        let videoOutput = AVAssetReaderVideoCompositionOutput(videoTracks: [video], videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        videoOutput.videoComposition = composition
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: size.width,
            AVVideoHeightKey: size.height,
            AVVideoScalingModeKey: AVVideoScalingModeResize,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 1_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
            ],
        ])
        var tracks: [(output: AVAssetReaderOutput, input: AVAssetWriterInput)] = [(videoOutput, videoInput)]

        // Only the first audio track: spatial audio adds a second one that
        // cannot be mixed.
        if let audio = try await asset.loadTracks(withMediaType: .audio).first {
            let formats = try await audio.load(.formatDescriptions)
            let sourceChannels = formats.first.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mChannelsPerFrame } ?? 1
            let channels = sourceChannels >= 2 ? 2 : 1
            let audioOutput = AVAssetReaderAudioMixOutput(audioTracks: [audio], audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: 96_000,
            ])
            tracks.append((audioOutput, audioInput))
        }
        for track in tracks {
            track.input.expectsMediaDataInRealTime = false
            guard reader.canAdd(track.output), writer.canAdd(track.input) else { throw Unprocessable() }
            reader.add(track.output)
            writer.add(track.input)
        }
        guard reader.startReading() else { throw reader.error ?? Unprocessable() }
        guard writer.startWriting() else { throw writer.error ?? Unprocessable() }
        writer.startSession(atSourceTime: .zero)

        do {
            // Polled rather than driven by callbacks, so cancelling stops it
            // and a failed writer cannot leave it waiting forever.
            var open = Array(tracks.indices)
            while !open.isEmpty {
                try Task.checkCancellation()
                guard writer.status == .writing else { throw writer.error ?? CancellationError() }
                for i in open {
                    let track = tracks[i]
                    while track.input.isReadyForMoreMediaData {
                        try Task.checkCancellation()
                        guard let sample = track.output.copyNextSampleBuffer() else {
                            track.input.markAsFinished()
                            open.removeAll { $0 == i }
                            break
                        }
                        guard track.input.append(sample) else { throw writer.error ?? CancellationError() }
                    }
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            if reader.status == .failed { throw reader.error ?? Unprocessable() }
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CancellationError() }
        let written = try await AVURLAsset(url: output).load(.duration).seconds
        let bytes = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard written > 0, bytes > 0, bytes <= maximumClipBytes else { throw Unprocessable() }
        return min(61_000, max(1, Int(written * 1000)))
    }
}

/// A PHImageManager request that resumes exactly once, also when cancelled
/// (the manager does not promise to call back then).
private final class PendingRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<AVAsset?, Never>?
    private var id: PHImageRequestID?
    private var cancelled = false

    func start(_ continuation: CheckedContinuation<AVAsset?, Never>, request: () -> PHImageRequestID) {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume(returning: nil)
            return
        }
        self.continuation = continuation
        lock.unlock()
        let id = request()
        lock.lock()
        self.id = id
        let cancelledMeanwhile = cancelled
        lock.unlock()
        if cancelledMeanwhile { PHImageManager.default().cancelImageRequest(id) }
    }

    func finish(_ asset: AVAsset?) {
        lock.lock()
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(returning: asset)
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let pending = id
        lock.unlock()
        if let pending { PHImageManager.default().cancelImageRequest(pending) }
        finish(nil)
    }
}
