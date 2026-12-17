import AVFoundation
import ScreenCaptureKit
import VideoToolbox

/// Captures a display or a single window at 60 fps with the system cursor hidden,
/// writing HEVC (with alpha for windows). Video only.
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Options {
        var filter: SCContentFilter
        var pixelSize: CGSize
        var hasAlpha: Bool
        var outputURL: URL
        /// Display filters showing only some windows (window recordings with popups): leave
        /// the rest of the display transparent, and the windows without their shadows.
        var transparentBackground = false
    }

    struct Failure: LocalizedError { let errorDescription: String? }

    var onStreamError: ((Error) -> Void)?

    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private let queue = DispatchQueue(label: "screencast.capture", qos: .userInteractive)
    private(set) var firstFrameTime: CMTime?
    private var lastFrameTime = CMTime.invalid

    static func videoSettings(width: Int, height: Int, alpha: Bool) -> [String: Any] {
        let bitrate = Double(width * height) * 60 * 0.1
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: 60,
            AVVideoMaxKeyFrameIntervalKey: 120,
        ]
        if alpha { compression[kVTCompressionPropertyKey_TargetQualityForAlpha as String] = 0.9 }
        return [
            AVVideoCodecKey: alpha ? AVVideoCodecType.hevcWithAlpha : AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
        ]
    }

    func start(_ o: Options) async throws {
        let w = Int(o.pixelSize.width), h = Int(o.pixelSize.height)

        let config = SCStreamConfiguration()
        config.width = w
        config.height = h
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = false
        config.queueDepth = 8
        config.ignoreShadowsSingleWindow = true
        config.shouldBeOpaque = !o.hasAlpha
        config.capturesAudio = false
        if o.transparentBackground {
            config.backgroundColor = CGColor.clear
            config.ignoreShadowsDisplay = true
        }

        let writer = try AVAssetWriter(outputURL: o.outputURL, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: Self.videoSettings(width: w, height: h, alpha: o.hasAlpha))
        video.expectsMediaDataInRealTime = true
        guard writer.canAdd(video) else { throw Failure(errorDescription: "Can’t write video at \(w)×\(h).") }
        writer.add(video)
        guard writer.startWriting() else {
            throw writer.error ?? Failure(errorDescription: "Couldn’t start writing the recording.")
        }
        self.writer = writer
        self.videoInput = video

        let stream = SCStream(filter: o.filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        self.stream = stream
        try await stream.startCapture()
    }

    /// Changes what's captured mid-recording (same size and settings).
    func update(filter: SCContentFilter) async throws {
        try await stream?.updateContentFilter(filter)
    }

    /// Stops capture and finalises the file. Returns the host time of the first frame
    /// (= time zero of the movie) and the movie duration.
    func stop() async throws -> (start: CMTime, duration: Double) {
        if let stream { try? await stream.stopCapture() }
        stream = nil
        let end = CMClockGetTime(CMClockGetHostTimeClock())
        let first: CMTime? = queue.sync { firstFrameTime }
        guard let writer, let first else {
            writer?.cancelWriting()
            throw Failure(errorDescription: "No frames were captured.")
        }
        queue.sync {
            writer.endSession(atSourceTime: end)
            videoInput?.markAsFinished()
        }
        await writer.finishWriting()
        if writer.status == .failed { throw writer.error ?? Failure(errorDescription: "Writing failed.") }
        return (first, (end - first).seconds)
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sb.isValid, let writer, writer.status == .writing else { return }
        switch type {
        case .screen:
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = attachments.first?[.status] as? Int,
                  SCFrameStatus(rawValue: raw) == .complete,
                  let video = videoInput else { return }
            let pts = sb.presentationTimeStamp
            if firstFrameTime == nil {
                writer.startSession(atSourceTime: pts)
                firstFrameTime = pts
            }
            if video.isReadyForMoreMediaData, pts > lastFrameTime || !lastFrameTime.isValid {
                video.append(sb)
                lastFrameTime = pts
            }
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.onStreamError?(error) }
    }
}
