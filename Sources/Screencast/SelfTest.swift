import AVFoundation
import CoreImage
import AppKit

/// `Screencast --selftest <dir>`: synthesises a window recording (HEVC with alpha, sparse
/// frame timing like ScreenCaptureKit), runs it through the editor pipeline and exports an MP4.
enum SelfTest {
    /// `--analyze <recording folder> <out dir>`: measures camera/cursor smoothness on a real
    /// recording (auto-zoom on) and exports a preview MP4 without touching the recording.
    static func analyze(recording: URL, outputDir: URL) async throws {
        let folder = RecordingFolder(url: recording)
        guard let meta = folder.loadMeta() else { throw Recorder.Failure(errorDescription: "no meta.json") }
        let log = folder.loadInput()
        var settings = folder.loadSettings() ?? EditSettings()
        settings.autoZoom = true
        let tl = CursorTimeline(log: log, duration: meta.duration + 1,
                                options: EditorModel.timelineOptions(meta, settings, popups: folder.loadPopups() ?? []))
        let size = Layout.outputSize(meta: meta, settings: settings)
        var maxDZ = 0.0, maxDF = 0.0, maxAF = 0.0, maxDC = 0.0
        var prevF: CGPoint?, prevV = CGVector.zero, prevZ: Double?, prevC: CGPoint?
        let fps = 60.0
        for i in 0..<Int(meta.duration * fps) {
            let t = Double(i) / fps
            let z = tl.zoom(at: t), f = tl.focus(at: t), c = tl.cursor(at: t)
            if let pz = prevZ { maxDZ = max(maxDZ, abs(z - pz)) }
            if let pf = prevF {
                let v = CGVector(dx: (f.x - pf.x) * size.width * z, dy: (f.y - pf.y) * size.height * z)
                maxDF = max(maxDF, hypot(v.dx, v.dy))
                maxAF = max(maxAF, hypot(v.dx - prevV.dx, v.dy - prevV.dy))
                prevV = v
            }
            if let pc = prevC { maxDC = max(maxDC, hypot((c.x - pc.x) * size.width, (c.y - pc.y) * size.height)) }
            prevZ = z; prevF = f; prevC = c
            if i % 15 == 0 {
                print(String(format: "t=%5.2f zoom=%.3f focus=(%.3f, %.3f) cursor=(%.3f, %.3f)", t, z, f.x, f.y, c.x, c.y))
            }
        }
        print(String(format: "max per-frame: zoom Δ %.4f · pan %.1f px · pan accel %.2f px · cursor %.1f px", maxDZ, maxDF, maxAF, maxDC))

        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        var bg: CIImage?
        if settings.backgroundKind == .image, let path = settings.imagePath { bg = CIImage(contentsOf: URL(fileURLWithPath: path)) }
        let renderer = FrameRenderer(meta: meta, log: log, timeline: tl, settings: settings, outputSize: size,
                                     cursorsDir: folder.cursorsDir, backgroundImage: bg)
        // Camera path during zooms: the visible view's centre (canvas px) for the old clamp vs the new blend.
        // A smooth single move shows steadily changing velocity; the old clamp holds still, then starts sliding.
        print("   t   zoom | old centre y  vel | new centre y  vel")
        var po: CGFloat?, pn: CGFloat?
        for i in 0..<Int(meta.duration * 20) {
            let t = Double(i) / 20
            let z = CGFloat(tl.zoom(at: t))
            guard z > 1.0005 else { po = nil; pn = nil; continue }
            let f = renderer.canvasPoint(tl.focus(at: t))
            let o = FrameRenderer.clampedCenter(focus: f, zoom: z, canvas: size)
            let n = FrameRenderer.cameraCenter(focus: f, zoom: z, level: CGFloat(settings.zoomLevel), canvas: size)
            print(String(format: "%5.2f %5.3f | %8.1f %6.1f | %8.1f %6.1f", t, z, o.y, po.map { o.y - $0 } ?? 0, n.y, pn.map { n.y - $0 } ?? 0))
            po = o.y; pn = n.y
        }

        // 3D motion: how far the window's corners move per frame (and how that changes), with 3D on.
        var s3 = settings
        s3.threeD = true
        if let m = ProcessInfo.processInfo.environment["MOTION"].flatMap(Double.init) { s3.threeDMotion = m }
        let r3 = FrameRenderer(meta: meta, log: log, timeline: tl, settings: s3, outputSize: size,
                               cursorsDir: folder.cursorsDir, backgroundImage: nil)
        var jerkT = 0.0
        var maxMove = 0.0, maxJerk = 0.0, prevMove: [CGVector]? = nil, prevPts: [CGPoint]? = nil
        for i in 0..<Int(meta.duration * fps) {
            let t = Double(i) / fps
            guard let pose = r3.pose(at: t, zoom: CGFloat(tl.zoom(at: t))) else { break }
            let pts = Tilt.corners(r3.contentRect).map { pose.project($0) }
            if let pp = prevPts {
                let mv = zip(pts, pp).map { CGVector(dx: $0.x - $1.x, dy: $0.y - $1.y) }
                maxMove = max(maxMove, mv.map { Double(hypot($0.dx, $0.dy)) }.max()!)
                if let pm = prevMove {
                    let j = zip(mv, pm).map { Double(hypot($0.dx - $1.dx, $0.dy - $1.dy)) }.max()!
                    if j > maxJerk { maxJerk = j; jerkT = t }
                }
                prevMove = mv
            }
            prevPts = pts
        }
        print(String(format: "3D corners per frame: max move %.2f px · max change in move %.3f px (at %.2fs)", maxMove, maxJerk, jerkT))

        let out = outputDir.appendingPathComponent("analyze.mp4")
        let timed = try await CompositionBuilder.retimed(AVURLAsset(url: folder.video))
        try await CompositionBuilder.export(asset: timed, renderer: renderer, settings: settings,
                                            duration: meta.duration, to: out) { _ in }
        print("wrote \(out.path)")
    }

    /// `--frame <recording folder> <seconds> <out.png> [key=value …]`: renders one edited frame
    /// with the recording's saved settings, optionally overridden (e.g. `threeD=true turn=-20`).
    static func frame(recording: URL, at t: Double, to out: URL, overrides: [String]) async throws {
        let folder = RecordingFolder(url: recording)
        guard let meta = folder.loadMeta() else { throw Recorder.Failure(errorDescription: "no meta.json") }
        var settings = try applying(overrides, to: folder.loadSettings() ?? EditSettings.defaults(for: meta))
        if meta.isStill { settings = settings.forStill }
        let log = folder.loadInput()
        let tl = CursorTimeline(log: log, duration: meta.duration + 1,
                                options: EditorModel.timelineOptions(meta, settings, popups: folder.loadPopups() ?? []))
        var bg: CIImage?
        if settings.backgroundKind == .image, let path = settings.imagePath { bg = CIImage(contentsOf: URL(fileURLWithPath: path)) }
        let renderer = FrameRenderer(meta: meta, log: log, timeline: tl, settings: settings,
                                     outputSize: Layout.outputSize(meta: meta, settings: settings),
                                     cursorsDir: folder.cursorsDir, backgroundImage: bg)
        let source: CIImage
        if meta.isStill {
            guard let still = CIImage(contentsOf: folder.image) else { throw Recorder.Failure(errorDescription: "no capture.png") }
            source = still
        } else {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: folder.video))
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            source = CIImage(cgImage: try await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image)
        }
        let image = renderer.render(source: source, at: t)
        guard let result = FrameRenderer.context.createCGImage(image, from: image.extent) else {
            throw Recorder.Failure(errorDescription: "render failed")
        }
        try NSBitmapImageRep(cgImage: result).representation(using: .png, properties: [:])!.write(to: out)
        print("wrote \(out.path)")
    }

    /// `--export <recording folder> <preset> <out file> [key=value …]`: exports like the editor.
    static func export(recording: URL, preset name: String, to out: URL, overrides: [String]) async throws {
        let folder = RecordingFolder(url: recording)
        guard let meta = folder.loadMeta() else { throw Recorder.Failure(errorDescription: "no meta.json") }
        guard let preset = ExportPreset(rawValue: name) else {
            throw Recorder.Failure(errorDescription: "presets: \(ExportPreset.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        let settings = preset.apply(to: try applying(overrides, to: folder.loadSettings() ?? EditSettings.defaults(for: meta)))
        let log = folder.loadInput()
        let tl = CursorTimeline(log: log, duration: meta.duration + 1,
                                options: EditorModel.timelineOptions(meta, settings, popups: folder.loadPopups() ?? []))
        var bg: CIImage?
        if settings.backgroundKind == .image, let path = settings.imagePath { bg = CIImage(contentsOf: URL(fileURLWithPath: path)) }
        let renderer = FrameRenderer(meta: meta, log: log, timeline: tl, settings: settings,
                                     outputSize: Layout.outputSize(meta: meta, settings: settings),
                                     cursorsDir: folder.cursorsDir, backgroundImage: bg)
        let source = settings.smoothMotion && folder.hasSmoothVideo ? folder.smoothVideo : folder.video
        let asset = try await CompositionBuilder.retimed(AVURLAsset(url: source))
        let t0 = Date()
        try await CompositionBuilder.export(asset: asset, renderer: renderer, settings: settings, preset: preset,
                                            audio: EditorModel.exportAudio(settings), audioOffset: meta.audioOffset ?? 0,
                                            duration: meta.duration, to: out) { _ in }
        print(String(format: "wrote %@ (%.1fs)", out.path, Date().timeIntervalSince(t0)))
    }

    /// `--smooth <recording folder>`: builds smooth.mov (frame interpolation) and reports.
    static func smooth(recording: URL) async throws {
        let folder = RecordingFolder(url: recording)
        guard let meta = folder.loadMeta() else { throw Recorder.Failure(errorDescription: "no meta.json") }
        let t0 = Date()
        let stats = try await SmoothMotion.build(source: folder.video, to: folder.smoothVideo, hasAlpha: meta.hasAlpha) { _ in }
        print(String(format: "smooth: %d frames, %d interpolated (%.1fs)", stats.frames, stats.interpolated, Date().timeIntervalSince(t0)))
    }

    /// `--bench <recording folder> [key=value …]`: renders every frame at preview size (long
    /// side 1440) from one still source image and reports per-frame GPU render times, which
    /// is what decides whether live preview keeps up at 60 fps.
    static func bench(recording: URL, overrides: [String]) async throws {
        let folder = RecordingFolder(url: recording)
        guard let meta = folder.loadMeta() else { throw Recorder.Failure(errorDescription: "no meta.json") }
        let settings = try applying(overrides, to: folder.loadSettings() ?? EditSettings.defaults(for: meta))
        let log = folder.loadInput()
        let tl = CursorTimeline(log: log, duration: meta.duration + 1,
                                options: EditorModel.timelineOptions(meta, settings, popups: folder.loadPopups() ?? []))
        let full = Layout.outputSize(meta: meta, settings: settings)
        let k = min(1, 1440 / max(full.width, full.height))
        let size = CGSize(width: Layout.even(full.width * k), height: Layout.even(full.height * k))
        let renderer = FrameRenderer(meta: meta, log: log, timeline: tl, settings: settings, outputSize: size,
                                     cursorsDir: folder.cursorsDir, backgroundImage: nil)
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: folder.video))
        // Pixel-buffer backed, like the frames AVFoundation hands the renderer.
        let still = CIImage(cgImage: try await gen.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image)
        var spb: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(still.extent.width), Int(still.extent.height), kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &spb)
        guard let spb else { throw Recorder.Failure(errorDescription: "no pixel buffer") }
        FrameRenderer.context.render(still, to: spb)
        let source = CIImage(cvPixelBuffer: spb)
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        guard let pb else { throw Recorder.Failure(errorDescription: "no pixel buffer") }
        var times: [(Double, Double)] = []
        for i in 0..<Int(meta.duration * 60) {
            let t = Double(i) / 60
            let start = CFAbsoluteTimeGetCurrent()
            FrameRenderer.context.render(renderer.render(source: source, at: t), to: pb)
            times.append((t, (CFAbsoluteTimeGetCurrent() - start) * 1000))
        }
        let ms = times.map(\.1).sorted()
        let slow = times.filter { $0.1 > 16.7 }
        print(String(format: "%dx%d: mean %.1f ms · p95 %.1f · max %.1f · %d of %d frames over 16.7 ms",
                     Int(size.width), Int(size.height), ms.reduce(0, +) / Double(ms.count),
                     ms[Int(Double(ms.count) * 0.95)], ms.last ?? 0, slow.count, ms.count))
        if !slow.isEmpty {
            print("slow at: " + slow.prefix(12).map { String(format: "%.2fs (%.0f ms)", $0.0, $0.1) }.joined(separator: ", "))
        }
    }

    /// Settings with `key=value` overrides (values parsed as JSON, else taken as strings).
    static func applying(_ overrides: [String], to base: EditSettings) throws -> EditSettings {
        guard !overrides.isEmpty else { return base }
        var dict = try JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as! [String: Any]
        for o in overrides {
            let kv = o.split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { continue }
            dict[kv[0]] = (try? JSONSerialization.jsonObject(with: Data(kv[1].utf8), options: .fragmentsAllowed)) ?? kv[1]
        }
        return try JSONDecoder().decode(EditSettings.self, from: JSONSerialization.data(withJSONObject: dict))
    }

    static func run(outputDir: URL) async throws {
        let fm = FileManager.default
        try? fm.removeItem(at: outputDir)
        let folder = RecordingFolder(url: outputDir.appendingPathComponent("rec"))
        try fm.createDirectory(at: folder.cursorsDir, withIntermediateDirectories: true)

        let w = 1600, h = 1000, duration = 4.0
        try await writeSyntheticVideo(to: folder.video, width: w, height: h, duration: duration)

        // Cursor sweeps across with a jittery path; two clicks.
        var log = InputLog()
        var t = 0.0
        while t <= duration {
            let x = 0.15 + 0.7 * (t / duration) + Double.random(in: -0.004...0.004)
            let y = 0.5 + 0.25 * sin(t * 2) + Double.random(in: -0.004...0.004)
            log.samples.append(CursorSample(t: t, x: x, y: y, c: -1))
            t += 1 / 120
        }
        log.clicks = [ClickEvent(t: 1.2, x: 0.36, y: 0.66, button: 0, upT: 1.3),
                      ClickEvent(t: 2.6, x: 0.61, y: 0.28, button: 0, upT: 2.7)]
        let meta = RecordingMeta(createdAt: Date(), sourceKind: .window, sourceName: "Self test", pixelWidth: w,
                                 pixelHeight: h, scale: 2, duration: duration, hasAlpha: true)
        try JSONIO.write(meta, to: folder.metaURL)
        try JSONIO.write(log, to: folder.inputURL)

        var settings = EditSettings()
        settings.autoZoom = true
        settings.gradientIndex = 1
        let timeline = CursorTimeline(log: log, duration: duration + 1,
                                      options: EditorModel.timelineOptions(meta, settings))
        let size = Layout.outputSize(meta: meta, settings: settings)
        let renderer = FrameRenderer(meta: meta, log: log, timeline: timeline, settings: settings, outputSize: size,
                                     cursorsDir: folder.cursorsDir, backgroundImage: nil)

        let asset = AVURLAsset(url: folder.video)
        let out = outputDir.appendingPathComponent("export.mp4")
        let start = Date()
        try await CompositionBuilder.export(asset: asset, renderer: renderer, settings: settings,
                                            duration: duration, to: out) { _ in }
        print(String(format: "export took %.2fs", Date().timeIntervalSince(start)))

        let result = AVURLAsset(url: out)
        guard let track = try await result.loadTracks(withMediaType: .video).first else {
            throw Recorder.Failure(errorDescription: "no video track in export")
        }
        let (fps, natural, minDur) = try await track.load(.nominalFrameRate, .naturalSize, .minFrameDuration)
        let dur = try await result.load(.duration).seconds
        print("exported \(Int(natural.width))x\(Int(natural.height)) nominal \(fps) fps, minFrameDuration \(minDur.seconds), duration \(dur)")

        let gen = AVAssetImageGenerator(asset: result)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        for sec in [0.5, 1.25, 2.65] {
            let (cg, _) = try await gen.image(at: CMTime(seconds: sec, preferredTimescale: 600))
            let rep = NSBitmapImageRep(cgImage: cg)
            try rep.representation(using: .png, properties: [:])!
                .write(to: outputDir.appendingPathComponent(String(format: "frame-%.2f.png", sec)))
        }
        guard abs(fps - 60) < 1 else { throw Recorder.Failure(errorDescription: "expected 60 fps, got \(fps)") }

        // Contact sheet: every cursor style × click effect, rendered by the real renderer
        // 0.15 s after the click at (0.36, 0.66).
        let source = CIImage(cgImage: try await AVAssetImageGenerator(asset: asset).image(at: CMTime(seconds: 1.2, preferredTimescale: 600)).image)
        let cell = CGSize(width: 220, height: 160)
        let effects = ClickEffect.allCases
        var sheet = CIImage(color: CIColor(red: 0.1, green: 0.1, blue: 0.11)).cropped(to: CGRect(x: 0, y: 0, width: cell.width * CGFloat(effects.count), height: cell.height * 2))
        for (row, styles) in [CursorStyle.allCases].enumerated() {
            for col in effects.indices {
                let style = styles[col % styles.count]
                for (r2, age) in [0.15, 0.3].enumerated() {
                    var s2 = settings
                    s2.autoZoom = false
                    s2.cursorStyle = style
                    s2.clickEffect = effects[col]
                    let tl2 = CursorTimeline(log: log, duration: duration + 1, options: EditorModel.timelineOptions(meta, s2))
                    let rr = FrameRenderer(meta: meta, log: log, timeline: tl2, settings: s2, outputSize: size,
                                           cursorsDir: folder.cursorsDir, backgroundImage: nil)
                    let frame = rr.render(source: source, at: 1.2 + age)
                    let center = rr.canvasPoint(CGPoint(x: 0.36, y: 0.66))
                    let crop = CGRect(x: center.x - cell.width / 2, y: center.y - cell.height / 2, width: cell.width, height: cell.height)
                    let placed = frame.cropped(to: crop).transformed(by: CGAffineTransform(
                        translationX: CGFloat(col) * cell.width - crop.minX,
                        y: CGFloat(1 - r2 - row) * cell.height - crop.minY))
                    sheet = placed.composited(over: sheet)
                }
            }
        }
        if let cg = FrameRenderer.context.createCGImage(sheet, from: sheet.extent) {
            try NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])!
                .write(to: outputDir.appendingPathComponent("styles.png"))
        }
        print("SELFTEST OK → \(outputDir.path)")
    }

    /// Writes frames at irregular times (as ScreenCaptureKit does when content is idle), with transparent rounded corners.
    private static func writeSyntheticVideo(to url: URL, width: Int, height: Int, duration: Double) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video,
                                       outputSettings: Recorder.videoSettings(width: width, height: height, alpha: true))
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        var times: [Double] = []
        var t = 0.0
        while t < duration {
            times.append(t)
            t += (t > 1.5 && t < 2.2) ? 0.25 : 1.0 / 30   // idle gap mid-way
        }
        for (i, time) in times.enumerated() {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            guard let pool = adaptor.pixelBufferPool else { throw Recorder.Failure(errorDescription: "no pool") }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let pb else { throw Recorder.Failure(errorDescription: "no pixel buffer") }
            draw(into: pb, frame: i, width: width, height: height)
            adaptor.append(pb, withPresentationTime: CMTime(seconds: time, preferredTimescale: 6000))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: duration, preferredTimescale: 6000))
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? Recorder.Failure(errorDescription: "synthetic write failed") }
    }

    private static func draw(into pb: CVPixelBuffer, frame: Int, width: Int, height: Int) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        let window = CGPath(roundedRect: CGRect(x: 0, y: 0, width: width, height: height), cornerWidth: 40, cornerHeight: 40, transform: nil)
        ctx.addPath(window)
        ctx.setFillColor(CGColor(gray: 0.97, alpha: 1))
        ctx.fillPath()
        // Title bar + sidebar + rows
        ctx.setFillColor(CGColor(gray: 0.88, alpha: 1))
        ctx.fill(CGRect(x: 0, y: height - 90, width: width, height: 90))
        ctx.setFillColor(CGColor(red: 0.92, green: 0.93, blue: 0.96, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 360, height: height - 90))
        for r in 0..<12 {
            ctx.setFillColor(CGColor(gray: r % 2 == 0 ? 0.80 : 0.86, alpha: 1))
            ctx.fill(CGRect(x: 420, y: height - 160 - r * 64, width: 1100, height: 34))
        }
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 420 + (frame * 9) % 1000, y: 120, width: 80, height: 80))
    }
}
