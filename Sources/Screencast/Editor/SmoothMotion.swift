import AVFoundation
import CoreMedia
import VideoToolbox

/// Fills in frames that apps skipped. Many apps redraw at 30 fps while scrolling or animating,
/// so a 60 fps recording shows each of those pictures twice (or the capture simply has a gap),
/// which reads as judder next to the smooth 60 fps cursor and camera. This writes a copy of
/// the recording on an exact 60 fps grid where each such repeat is replaced by a frame
/// synthesised with Apple's optical-flow interpolation (VideoToolbox frame-rate conversion)
/// between the pictures either side. Repeats are found by comparing pixels. Only short gaps
/// between changes are filled: a longer one means the screen was genuinely still, and
/// morphing across it would invent motion that never happened.
enum SmoothMotion {
    struct Stats { var frames = 0; var interpolated = 0 }

    static var isSupported: Bool { VTFrameRateConversionConfiguration.isSupported }

    /// Gaps up to this long between real frames get an in-between frame (covers 24–30 fps
    /// content; a 60 fps gap is filled by the nearest real frame).
    private static let maxGap = 0.05

    static func build(source: URL, to out: URL, hasAlpha: Bool,
                      progress: @escaping @Sendable (Double) -> Void) async throws -> Stats {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw Recorder.Failure(errorDescription: "The recording has no video.")
        }
        let duration = try await asset.load(.duration).seconds
        let size = try await track.load(.naturalSize)
        let w = Int(size.width), h = Int(size.height)

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        // Frames are held while looking ahead, so take our own copies.
        output.alwaysCopiesSampleData = true
        reader.add(output)

        let tmp = out.deletingLastPathComponent().appendingPathComponent(".smooth-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: tmp, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: Recorder.videoSettings(width: w, height: h, alpha: hasAlpha))
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ])
        writer.add(input)

        guard let config = VTFrameRateConversionConfiguration(frameWidth: w, frameHeight: h, usePrecomputedFlow: false,
                                                              qualityPrioritization: .normal, revision: .revision1)
        else { throw Recorder.Failure(errorDescription: "Frame interpolation isn’t available at \(w)×\(h).") }
        let processor = VTFrameProcessor()
        try processor.startSession(configuration: config)
        defer { processor.endSession() }
        let interp = try Interpolator(config: config, width: w, height: h)

        guard reader.startReading() else { throw reader.error ?? Recorder.Failure(errorDescription: "Couldn’t read the recording.") }
        guard writer.startWriting() else { throw writer.error ?? Recorder.Failure(errorDescription: "Couldn’t write.") }
        writer.startSession(atSourceTime: .zero)

        /// Decoded frames, each flagged when its picture differs from the frame before.
        typealias Frame = (t: Double, buffer: CVPixelBuffer, changed: Bool)
        var lastRead: CVPixelBuffer?
        func next() -> Frame? {
            while let sb = output.copyNextSampleBuffer() {
                guard let pb = sb.imageBuffer else { continue }
                let changed = lastRead.map { Self.differs(pb, $0) } ?? true
                lastRead = pb
                return (sb.presentationTimeStamp.seconds, pb, changed)
            }
            return nil
        }

        var stats = Stats()
        let total = max(1, Int((duration * 60).rounded(.down)))
        let half = 1.0 / 120
        // `shown`: the latest picture change at or before the current time. `ahead`: frames
        // read beyond it (enough to see the next change within `maxGap`).
        guard var shown = next() else { throw Recorder.Failure(errorDescription: "No frames to read.") }
        var ahead: [Frame] = []
        var exhausted = false
        func fill(until t: Double) {
            while !exhausted && (ahead.last?.t ?? -1) < t {
                if let f = next() { ahead.append(f) } else { exhausted = true }
            }
        }
        do {
            for k in 0..<total {
                try Task.checkCancellation()
                let t = Double(k) / 60
                fill(until: t + maxGap + half)
                // Move `shown` to the latest change at (or within half a frame after) t.
                while let f = ahead.first, f.t <= t + half {
                    ahead.removeFirst()
                    if f.changed { shown = f }
                }

                var frame = shown.buffer
                if t - shown.t > half, let next = ahead.first(where: { $0.changed }), next.t - shown.t <= maxGap {
                    let phase = Float((t - shown.t) / (next.t - shown.t))
                    if let made = try await interp.frame(processor: processor, (shown.t, shown.buffer), (next.t, next.buffer), phase: phase) {
                        frame = made
                        stats.interpolated += 1
                    }
                }
                while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
                guard adaptor.append(frame, withPresentationTime: CMTime(value: CMTimeValue(k), timescale: 60)) else {
                    throw writer.error ?? Recorder.Failure(errorDescription: "Writing failed.")
                }
                stats.frames += 1
                if k % 15 == 0 { progress(Double(k) / Double(total)) }
            }
            input.markAsFinished()
            writer.endSession(atSourceTime: CMTime(seconds: duration, preferredTimescale: 600))
            await writer.finishWriting()
            reader.cancelReading()
            if writer.status == .failed { throw writer.error ?? Recorder.Failure(errorDescription: "Writing failed.") }
            try? FileManager.default.removeItem(at: out)
            try FileManager.default.moveItem(at: tmp, to: out)
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        progress(1)
        return stats
    }

    /// Whether two BGRA frames show different pictures (beyond compression noise): any of a
    /// grid of sampled pixels changed noticeably.
    static func differs(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let pa = CVPixelBufferGetBaseAddress(a), let pb = CVPixelBufferGetBaseAddress(b) else { return true }
        let w = min(CVPixelBufferGetWidth(a), CVPixelBufferGetWidth(b))
        let h = min(CVPixelBufferGetHeight(a), CVPixelBufferGetHeight(b))
        let ra = CVPixelBufferGetBytesPerRow(a), rb = CVPixelBufferGetBytesPerRow(b)
        var changed = 0
        for y in stride(from: 0, to: h, by: 2) {
            let rowA = pa.advanced(by: y * ra).assumingMemoryBound(to: UInt8.self)
            let rowB = pb.advanced(by: y * rb).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: 0, to: w * 4, by: 12) where abs(Int(rowA[x]) - Int(rowB[x])) > 12 {
                changed += 1
                if changed > 6 { return true }
            }
        }
        return false
    }

    /// Converts frames to and from the processor's half-float RGBA and runs the interpolation.
    private final class Interpolator {
        private let toFloat: VTPixelTransferSession
        private let toBGRA: VTPixelTransferSession
        private let sourcePool: CVPixelBufferPool
        private let destPool: CVPixelBufferPool
        private let outPool: CVPixelBufferPool
        /// The last converted pair, reused when consecutive gaps share reference frames.
        private var cache: [Double: CVPixelBuffer] = [:]

        init(config: VTFrameRateConversionConfiguration, width: Int, height: Int) throws {
            var s1: VTPixelTransferSession?, s2: VTPixelTransferSession?
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &s1)
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &s2)
            guard let s1, let s2 else { throw Recorder.Failure(errorDescription: "Couldn’t set up frame conversion.") }
            toFloat = s1
            toBGRA = s2
            func pool(_ attrs: [String: Any]) throws -> CVPixelBufferPool {
                var p: CVPixelBufferPool?
                CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p)
                guard let p else { throw Recorder.Failure(errorDescription: "Couldn’t allocate frames.") }
                return p
            }
            sourcePool = try pool(config.sourcePixelBufferAttributes)
            destPool = try pool(config.destinationPixelBufferAttributes)
            outPool = try pool([
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ])
        }

        private func make(_ pool: CVPixelBufferPool) -> CVPixelBuffer? {
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            return pb
        }

        /// Keyed by timestamp (decoded buffers get recycled, so their identity isn't stable).
        private func float(_ src: CVPixelBuffer, at t: Double) -> CVPixelBuffer? {
            if let c = cache[t] { return c }
            guard let dst = make(sourcePool), VTPixelTransferSessionTransferImage(toFloat, from: src, to: dst) == noErr else { return nil }
            if cache.count > 4 { cache.removeAll() }
            cache[t] = dst
            return dst
        }

        func frame(processor: VTFrameProcessor, _ a: (t: Double, buffer: CVPixelBuffer),
                   _ b: (t: Double, buffer: CVPixelBuffer), phase: Float) async throws -> CVPixelBuffer? {
            guard let fa = float(a.buffer, at: a.t), let fb = float(b.buffer, at: b.t), let dst = make(destPool),
                  let src = VTFrameProcessorFrame(buffer: fa, presentationTimeStamp: CMTime(seconds: a.t, preferredTimescale: 6000)),
                  let next = VTFrameProcessorFrame(buffer: fb, presentationTimeStamp: CMTime(seconds: b.t, preferredTimescale: 6000)),
                  let out = VTFrameProcessorFrame(buffer: dst, presentationTimeStamp: CMTime(seconds: a.t + Double(phase) * (b.t - a.t), preferredTimescale: 6000)),
                  let params = VTFrameRateConversionParameters(sourceFrame: src, nextFrame: next, opticalFlow: nil,
                                                               interpolationPhase: [phase], submissionMode: .random,
                                                               destinationFrames: [out])
            else { return nil }
            try await processor.process(parameters: params)
            guard let bgra = make(outPool), VTPixelTransferSessionTransferImage(toBGRA, from: dst, to: bgra) == noErr else { return nil }
            return bgra
        }
    }
}
