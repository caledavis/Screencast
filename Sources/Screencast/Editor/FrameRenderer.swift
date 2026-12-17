import AppKit
import AVFoundation
import VideoToolbox
import ImageIO
import CoreImage
import CoreImage.CIFilterBuiltins

struct CursorSprite {
    let image: CIImage
    /// Hotspot in image pixels, from the top-left.
    let hotspot: CGPoint
    /// Cursor height in points.
    let pointHeight: CGFloat
}

/// The recorded system cursors (I-beams, hands…), redrawn crisp. macOS only stores cursors as
/// small 2× bitmaps, which turn soft when the cursor is enlarged or zoomed. Each shape is
/// upscaled smoothly and its edges re-sharpened (a steep contrast curve on opacity and colour),
/// which turns these flat, outlined shapes into clean, vector-like art at 8 px per point, with
/// a fresh soft shadow in place of the bitmap's. Done once per shape and cached.
enum CrispCursor {
    static let pixelsPerPoint: CGFloat = 8
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [URL: CursorSprite] = [:]

    static func sprite(for shape: CursorShape, in dir: URL) -> CursorSprite? {
        let url = dir.appendingPathComponent(shape.file)
        lock.lock(); defer { lock.unlock() }
        if let s = cache[url] { return s }
        guard shape.height > 0, let src = CIImage(contentsOf: url) else { return nil }
        let srcPerPt = src.extent.height / shape.height
        let k = pixelsPerPoint / srcPerPt
        let full = CGRect(x: 0, y: 0, width: (src.extent.width * k).rounded(), height: (src.extent.height * k).rounded())
        let up = src.clampedToExtent()
            .applyingFilter("CIBicubicScaleTransform", parameters: [kCIInputScaleKey: k, "inputB": 1.0, "inputC": 0.0])
            .applyingGaussianBlur(sigma: 0.35 * k)
            .cropped(to: full)
        let ka: CGFloat = 3, kc: CGFloat = 3
        let crisp = up.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: kc, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: kc, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: kc, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: ka),
            "inputBiasVector": CIVector(x: 0.5 - kc / 2, y: 0.5 - kc / 2, z: 0.5 - kc / 2, w: 0.5 - ka / 2),
        ]).applyingFilter("CIColorClamp").cropped(to: full)
        let shadow = crisp.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.4),
        ]).applyingGaussianBlur(sigma: 1.2 * pixelsPerPoint)
            .transformed(by: CGAffineTransform(translationX: 0, y: -0.8 * pixelsPerPoint))
        let pad = (4 * pixelsPerPoint).rounded()
        let rect = full.insetBy(dx: -pad, dy: -pad)
        guard let cg = FrameRenderer.context.createCGImage(crisp.composited(over: shadow), from: rect,
                                                           format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        else { return nil }
        let sprite = CursorSprite(image: FrameRenderer.resident(CIImage(cgImage: cg)),
                                  hotspot: CGPoint(x: shape.hotX * pixelsPerPoint + pad, y: shape.hotY * pixelsPerPoint + pad),
                                  pointHeight: rect.height / pixelsPerPoint)
        cache[url] = sprite
        return sprite
    }
}

/// Composites one output frame: background → shadowed rounded recording → click ripples → cursor,
/// all under an optional zoom transform. Immutable, so safe to call from AVFoundation's render threads.
final class FrameRenderer: @unchecked Sendable {
    static let context = CIContext(options: [.cacheIntermediates: false])

    let outputSize: CGSize
    private let canvas: CGRect
    private(set) var contentRect: CGRect
    private let sourceSize: CGSize
    private let radius: CGFloat
    private let unit: CGFloat
    private let background: CIImage
    private let timeline: CursorTimeline
    private let settings: EditSettings
    private let pointScale: CGFloat
    private let sprites: [Int: CursorSprite]
    private let styleSprite: CursorSprite
    private let effectImage: CIImage
    private let motion: [(turn: Double, tilt: Double)]
    /// One scale for every 3D pose in the recording (see `Tilt.init`).
    private let tiltFit: CGFloat
    private let isWindow: Bool
    /// When the recording "gets going" (first click or real cursor movement after the In
    /// point). With Start straight-on, 3D eases in from here.
    private let activityStart: Double
    private let keyOverlay: KeyOverlay?
    /// Window recordings with popups (see `RecordingMeta.window`): the capture is the window's
    /// whole display. The window is laid out in `contentRect` and the popups spill out of it.
    private let overflow: Bool
    private let windowStart: NormRect?
    private let windowTrack: InputLog
    /// The app's windows that opened in front of the recorded one (normalised to it).
    private let popups: [Popup]
    /// Zooming out to show popups that open outside the frame (60 Hz; empty if none do).
    private let pulls: [Pull]
    /// The background beyond the canvas, at reduced resolution, for when the camera has
    /// pulled back.
    private let wideBackground: CIImage?

    init(meta: RecordingMeta, log: InputLog, timeline: CursorTimeline, settings: EditSettings,
         outputSize: CGSize, cursorsDir: URL, backgroundImage: CIImage?) {
        self.outputSize = outputSize
        self.timeline = timeline
        self.settings = settings
        self.pointScale = CGFloat(meta.scale)
        canvas = CGRect(origin: .zero, size: outputSize)
        sourceSize = meta.contentPixelSize
        overflow = meta.window != nil
        windowStart = meta.window
        var track = InputLog()
        track.window = log.window
        windowTrack = track
        popups = overflow ? (log.popups ?? []) : []

        let short = min(outputSize.width, outputSize.height)
        unit = short / 1080
        contentRect = Self.contentRect(output: outputSize, source: sourceSize, padding: settings.padding)
        radius = min(CGFloat(settings.cornerRadius) * unit, min(contentRect.width, contentRect.height) / 2)

        isWindow = meta.sourceKind == .window && meta.hasAlpha
        activityStart = Self.activityStart(timeline: timeline, from: settings.trimStart, duration: meta.duration)
        let motion = settings.threeD ? Self.simulateMotion(timeline: timeline, duration: meta.duration, amount: settings.threeDMotion) : []
        self.motion = motion
        // The tightest fit over every pose the motion reaches (zooming and No-3D regions only
        // flatten, so they never need less room than this).
        var fit = settings.threeD ? Tilt(rect: contentRect, turn: settings.turn, tilt: settings.tilt).naturalFit : 1
        for i in stride(from: 0, to: motion.count, by: 4) {
            fit = min(fit, Tilt(rect: contentRect, turn: settings.turn + motion[i].turn,
                                tilt: settings.tilt + motion[i].tilt).naturalFit)
        }
        tiltFit = fit

        // In 3D the background lies on the same plane as the window, so tilting it brings
        // areas beyond the canvas into view. Cover every point any pose can show.
        var area = canvas
        if settings.threeD {
            let cap = canvas.insetBy(dx: -canvas.width, dy: -canvas.height)
            var poses = [(settings.turn, settings.tilt)]
            for i in stride(from: 0, to: motion.count, by: 15) {
                poses.append((settings.turn + motion[i].turn, settings.tilt + motion[i].tilt))
            }
            outer: for (turn, tilt) in poses {
                for k in [1.0, 0.3, 0.0] {
                    let pose = Tilt(rect: contentRect, turn: turn * k, tilt: tilt * k, fit: fit)
                    for c in Tilt.corners(canvas) {
                        guard let p = pose.unproject(c) else { area = cap; break outer }
                        area = area.union(CGRect(origin: p, size: .zero))
                    }
                }
            }
            area = area.insetBy(dx: -0.02 * canvas.width, dy: -0.02 * canvas.height).intersection(cap).integral
        }
        background = Self.makeBackground(settings: settings, canvas: canvas, area: area, contentRect: contentRect,
                                         radius: radius, unit: unit, image: backgroundImage)

        // Popups opening outside the frame: the camera pulls back to show them. The background
        // then shows beyond the canvas, so a wider (lower resolution) copy covers every view.
        let pulls = Self.pullTrack(popups: popups, duration: meta.duration + 1, canvas: canvas,
                                   content: contentRect, unit: unit)
        self.pulls = pulls
        if pulls.isEmpty {
            wideBackground = nil
        } else {
            var wide = area
            for p in pulls where p.a > 0.001 {
                let w = canvas.width / p.z, h = canvas.height / p.z
                wide = wide.union(CGRect(x: p.c.x - w / 2, y: p.c.y - h / 2, width: w, height: h))
            }
            // Room for 3D poses to tilt the wider plane into view.
            if settings.threeD { wide = wide.insetBy(dx: -0.25 * wide.width, dy: -0.25 * wide.height) }
            wide = wide.integral
            let k = min(1, 1.5 * canvas.width / wide.width, 1.5 * canvas.height / wide.height)
            wideBackground = Self.makeBackground(settings: settings, canvas: canvas, area: wide, contentRect: contentRect,
                                                 radius: radius, unit: unit, image: backgroundImage, rasterScale: k)
        }

        var sprites: [Int: CursorSprite] = [:]
        for shape in log.shapes {
            if let sprite = CrispCursor.sprite(for: shape, in: cursorsDir) { sprites[shape.id] = sprite }
        }
        self.sprites = sprites
        let art = Art.cursor(settings.cursorStyle)
        styleSprite = CursorSprite(image: Self.resident(CIImage(cgImage: art.image)), hotspot: art.hotspot, pointHeight: art.pointHeight)
        effectImage = Self.resident(CIImage(cgImage: Art.effect(settings.clickEffect)))
        let overlay = KeyOverlay(keys: log.keys)
        keyOverlay = settings.showKeys && !overlay.items.isEmpty ? overlay : nil
    }

    // MARK: - Per frame

    /// ScreenCaptureKit sometimes re-fits a window inside the capture buffer partway through a
    /// recording: for a few frames the window is drawn slightly smaller with a transparent
    /// margin, then full size again. Placed as-is, that reads as the whole picture jumping.
    /// This finds the window's real edges in each frame (from its alpha along the middle row
    /// and column, to sub-pixel precision) and scales it back to fill the frame, so the window
    /// stays put whatever the capture did.
    static func normalizeWindow(_ source: CIImage) -> CIImage {
        let ext = source.extent.integral
        let w = Int(ext.width), h = Int(ext.height)
        guard w > 8, h > 8 else { return source }
        guard let (row, col) = alphaLines(source, ext: ext) else { return source }

        /// Sub-pixel positions where alpha crosses 50% coming in from each end.
        func edges(_ a: [UInt8], _ n: Int) -> (CGFloat, CGFloat)? {
            guard let first = a.firstIndex(where: { $0 >= 128 }), let last = a.lastIndex(where: { $0 >= 128 }) else { return nil }
            func v(_ i: Int) -> CGFloat { CGFloat(a[i]) }
            var lo = CGFloat(first), hi = CGFloat(last + 1)
            if first > 0 { lo -= (v(first) - 128) / max(1, v(first) - v(first - 1)) }
            if last < n - 1 { hi += (v(last) - 128) / max(1, v(last) - v(last + 1)) }
            return (lo, hi)
        }
        guard let (left, right) = edges(row, w), let (top, bottom) = edges(col, h) else { return source }
        // Already filling the frame (the normal case): leave untouched.
        if left < 1 && top < 1 && right > CGFloat(w) - 1 && bottom > CGFloat(h) - 1 { return source }
        let bw = right - left, bh = bottom - top
        guard bw > CGFloat(w) * 0.5, bh > CGFloat(h) * 0.5 else { return source }

        // Window rect in Core Image space (the column bitmap runs top to bottom).
        let rect = CGRect(x: ext.minX + left, y: ext.maxY - bottom, width: bw, height: bh)
        let k = min(ext.width / bw, ext.height / bh)
        let out = CGSize(width: bw * k, height: bh * k)
        return source.cropped(to: rect).transformed(by:
            CGAffineTransform(translationX: ext.minX + (ext.width - out.width) / 2, y: ext.minY + (ext.height - out.height) / 2)
                .scaledBy(x: k, y: k)
                .translatedBy(x: -rect.minX, y: -rect.minY))
    }

    /// Alpha along the middle row (left to right) and middle column (top to bottom). Frames
    /// from playback and export arrive as BGRA pixel buffers, which are read directly on the
    /// CPU; anything else falls back to a single GPU read-back.
    private static func alphaLines(_ source: CIImage, ext: CGRect) -> ([UInt8], [UInt8])? {
        let w = Int(ext.width), h = Int(ext.height)
        if let pb = source.pixelBuffer, CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA,
           CVPixelBufferGetWidth(pb) == w, CVPixelBufferGetHeight(pb) == h {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let stride = CVPixelBufferGetBytesPerRow(pb)
            let mid = base + (h / 2) * stride
            let row = (0..<w).map { mid[$0 * 4 + 3] }
            let col = (0..<h).map { base[$0 * stride + (w / 2) * 4 + 3] }
            return (row, col)
        }
        // GPU fallback: the middle row on line 1 and the middle column, turned on its side, on
        // line 0 (one read-back, since each one stalls on the GPU).
        let n = max(w, h)
        let rowStrip = source.cropped(to: CGRect(x: ext.minX, y: ext.minY + CGFloat(h / 2), width: ext.width, height: 1))
            .transformed(by: CGAffineTransform(translationX: -ext.minX, y: -(ext.minY + CGFloat(h / 2))))
        let cx = ext.minX + CGFloat(w / 2)
        let colStrip = source.cropped(to: CGRect(x: cx, y: ext.minY, width: 1, height: ext.height))
            .transformed(by: CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: -ext.minY, ty: 1 - cx))
        var both = [UInt8](repeating: 0, count: n * 2 * 4)
        context.render(colStrip.composited(over: rowStrip), toBitmap: &both, rowBytes: n * 4,
                       bounds: CGRect(x: 0, y: 0, width: n, height: 2), format: .RGBA8, colorSpace: nil)
        let col = (0..<h).map { both[(h - 1 - $0) * 4 + 3] }        // stored bottom to top
        let row = (0..<w).map { both[(n + $0) * 4 + 3] }
        return (row, col)
    }

    /// Camera state for one instant: zoom amount, zoom transform and 3D pose.
    private struct Camera {
        var z: CGFloat
        var Z: CGAffineTransform
        var tilt: Tilt?
        /// Pulled back to show popups outside the frame.
        var pulled = false
    }

    /// The camera pulled back (zoom `z` < 1, centred on canvas point `c`) to show popups that
    /// open outside the frame. `a` is how far auto-zoom and Focus are set aside meanwhile.
    struct Pull {
        var z: CGFloat
        var c: CGPoint
        var a: CGFloat
    }

    /// The furthest the camera pulls back; popups further out than this are cut off.
    static let minPull: CGFloat = 0.4

    /// The pull-back over time (60 Hz): while a popup reaching outside the window is open and
    /// wouldn't fit in the frame, the camera eases back until the window and the popup are
    /// both in view, keeping as close to the usual framing as it can, then eases in again once
    /// it closes. Empty when no popup needs it.
    static func pullTrack(popups: [Popup], duration: Double, canvas: CGRect, content: CGRect, unit: CGFloat) -> [Pull] {
        let outside = popups.filter { !$0.isInsideWindow }
        guard !outside.isEmpty, duration > 0 else { return [] }
        let n = Int(duration * motionHz) + 2
        let center = CGPoint(x: canvas.midX, y: canvas.midY)
        func canvasRect(_ r: NormRect) -> CGRect {
            CGRect(x: content.minX + r.x * content.width, y: content.maxY - (r.y + r.h) * content.height,
                   width: r.w * content.width, height: r.h * content.height)
        }
        /// The view's centre along one axis: as near the usual one as keeps lo...hi in view.
        func axis(_ lo: CGFloat, _ hi: CGFloat, _ mid: CGFloat, _ view: CGFloat) -> CGFloat {
            hi - lo <= view ? min(max(mid, hi - view / 2), lo + view / 2) : (lo + hi) / 2
        }
        // Targets: (view size 1/z, centre, set-aside). Sizes move evenly in 1/z.
        var targets = [(CGFloat, CGFloat, CGFloat, CGFloat)](repeating: (1, center.x, center.y, 0), count: n)
        var any = false
        for i in 0..<n {
            // Set off a moment before the popup appears (and before it goes).
            let t = Double(i) / motionHz + 0.1
            let active = outside.filter { t >= $0.start && t < $0.end }
            guard !active.isEmpty else { continue }
            var u = content
            for p in active { u = u.union(canvasRect(p.rect)) }
            u = u.insetBy(dx: -24 * unit, dy: -24 * unit)
            if canvas.contains(u) { continue }   // it shows in the padding as it is
            let z = max(minPull, min(1, canvas.width / u.width, canvas.height / u.height))
            let c = CGPoint(x: axis(u.minX, u.maxX, canvas.midX, canvas.width / z),
                            y: axis(u.minY, u.maxY, canvas.midY, canvas.height / z))
            targets[i] = (1 / z, c.x, c.y, 1)
            any = true
        }
        guard any else { return [] }
        // Critically damped springs, so the camera glides out and back in without a jolt.
        let omega = 9.0, steps = 4, h = 1 / (motionHz * Double(steps))
        var x = [Double](repeating: 0, count: 4), v = [Double](repeating: 0, count: 4)
        // Starts where the first frame wants to be (a popup open from the start is already shown).
        (x[0], x[1], x[2], x[3]) = (Double(targets[0].0), Double(targets[0].1), Double(targets[0].2), Double(targets[0].3))
        var out: [Pull] = []
        out.reserveCapacity(n)
        for target in targets {
            let goal = [Double(target.0), Double(target.1), Double(target.2), Double(target.3)]
            for _ in 0..<steps {
                for k in 0..<4 {
                    v[k] += (omega * omega * (goal[k] - x[k]) - 2 * omega * v[k]) * h
                    x[k] += v[k] * h
                }
            }
            out.append(Pull(z: CGFloat(1 / max(1, x[0])), c: CGPoint(x: x[1], y: x[2]), a: CGFloat(min(1, max(0, x[3])))))
        }
        return out
    }

    private func pull(at t: Double) -> Pull? {
        guard !pulls.isEmpty else { return nil }
        let f = max(0, t * Self.motionHz)
        let k = min(Int(f), pulls.count - 1), k1 = min(k + 1, pulls.count - 1)
        let u = CGFloat(f - Double(k))
        let a = pulls[k], b = pulls[k1]
        return Pull(z: a.z + (b.z - a.z) * u,
                    c: CGPoint(x: a.c.x + (b.c.x - a.c.x) * u, y: a.c.y + (b.c.y - a.c.y) * u),
                    a: a.a + (b.a - a.a) * u)
    }

    private func camera(at t: Double) -> Camera {
        // Zoom transform around the (smoothed) focus point, clamped to stay inside the canvas.
        // (The timeline only zooms for auto-zoom when it's on; Focus regions zoom either way.)
        var z = CGFloat(timeline.zoom(at: t))
        // A zoom already under way when a No-zoom region starts eases back out (Focus regions,
        // being explicit, win over No-zoom).
        let noZoom = settings.autoZoom ? Self.regionWeight(settings.noZoomRegions, at: t) * (1 - timeline.manual(at: t)) : 0
        let pulled = pull(at: t)
        z = 1 + (z - 1) * CGFloat(1 - max(noZoom, Double(pulled?.a ?? 0)))
        let tilt = pose(at: t, zoom: z)
        var Z = CGAffineTransform.identity
        if z > 1.0005 {
            var focus = canvasPoint(timeline.focus(at: t))
            if let tilt { focus = tilt.project(focus) }
            let c = Self.zoomCenter(focus: focus, zoom: z,
                                    level: CGFloat(timeline.level(at: t)), canvas: canvas.size,
                                    content: contentRect.size)
            Z = CGAffineTransform(translationX: canvas.width / 2, y: canvas.height / 2)
                .scaledBy(x: z, y: z)
                .translatedBy(x: -c.x, y: -c.y)
        }
        if let p = pulled, p.z < 0.9995 || hypot(p.c.x - canvas.midX, p.c.y - canvas.midY) > 0.25 {
            let P = CGAffineTransform(translationX: canvas.midX, y: canvas.midY)
                .scaledBy(x: p.z, y: p.z)
                .translatedBy(x: -p.c.x, y: -p.c.y)
            return Camera(z: z * p.z, Z: Z.concatenating(P), tilt: tilt, pulled: true)
        }
        return Camera(z: z, Z: Z, tilt: tilt)
    }

    /// Where a flat canvas point lands on screen under `cam`.
    private func screen(_ p: CGPoint, _ cam: Camera) -> CGPoint {
        (cam.tilt?.project(p) ?? p).applying(cam.Z)
    }

    /// The virtual shutter: how long each frame "exposes", in seconds. Procedural rather than
    /// physical: the smear follows the camera's and cursor's own motion, and the shutter may stay
    /// open for up to two frames so fast moves read clearly (Amount 0.5 = one frame).
    private var shutter: Double { settings.motionBlur * 2 / 60 }

    func render(source raw: CIImage, at t: Double) -> CIImage {
        let frame = renderScene(source: raw, at: t)
        guard let keyOverlay, let k = keyOverlay.state(at: t),
              let pill = KeyOverlay.image(label: k.item.label, count: k.item.count,
                                          height: 84 * unit * CGFloat(settings.keySize)) else { return frame }
        // Bottom centre, in screen space (unaffected by zoom, 3D and motion blur).
        let img = CIImage(cgImage: pill)
        let sc = CGFloat(k.scale)
        let w = img.extent.width * sc, h = img.extent.height * sc
        let x = ((canvas.width - w) / 2).rounded(), y = (canvas.height * 0.06 - h * 0.15).rounded()
        var placed = img.transformed(by: CGAffineTransform(scaleX: sc, y: sc).concatenating(CGAffineTransform(translationX: x, y: y)))
        if k.alpha < 0.999 { placed = Self.scale(placed, CGFloat(k.alpha)) }
        return placed.composited(over: frame).cropped(to: canvas)
    }

    /// Brush loops active at `t`, painted on the recording itself (in source pixels, so they
    /// stick to the content through zoom and 3D).
    private func paintHighlights(_ src: CIImage, frame: CGRect, at t: Double) -> CIImage {
        let active = settings.highlights.filter { t >= $0.start && t < $0.end }
        guard !active.isEmpty else { return src }
        var out = src
        for h in active {
            guard let paint = BrushLoop.image(h, at: t, in: frame, color: settings.highlightColor, size: settings.highlightSize)
            else { continue }
            out = paint.composited(over: out)
        }
        return out.cropped(to: src.extent)
    }

    /// Privacy blur: the boxes of every blur region active at `t`, blurred beyond reading
    /// (in source pixels, so they stick to the content through zoom and 3D).
    private func privacyBlur(_ src: CIImage, frame ext: CGRect, at t: Double) -> CIImage {
        let rects = settings.blurRegions.filter { t >= $0.start && t < $0.end }.flatMap(\.rects)
        guard !rects.isEmpty else { return src }
        let sigma = max(6, 0.012 * max(ext.width, ext.height))
        let clamped = src.clampedToExtent()
        var out = src
        for r in rects {
            let rect = CGRect(x: ext.minX + r.x * ext.width, y: ext.minY + (1 - r.y - r.h) * ext.height,
                              width: r.w * ext.width, height: r.h * ext.height).integral.intersection(ext)
            guard !rect.isEmpty else { continue }
            // Blurred at quarter resolution: the same look for a fraction of the cost.
            let q: CGFloat = 0.25
            let blurred = clamped.cropped(to: rect.insetBy(dx: -3 * sigma, dy: -3 * sigma))
                .transformed(by: CGAffineTransform(scaleX: q, y: q))
                .applyingGaussianBlur(sigma: sigma * q)
                .transformed(by: CGAffineTransform(scaleX: 1 / q, y: 1 / q))
                .cropped(to: rect)
            out = blurred.composited(over: out)
        }
        return out
    }

    private func renderScene(source raw: CIImage, at t: Double) -> CIImage {
        let (prepared, window) = prepare(raw, at: t)
        let source = paintHighlights(privacyBlur(prepared, frame: window, at: t), frame: window, at: t)
        let cam = camera(at: t)
        let frame = compose(source: source, window: window, at: t, camera: cam)
        // Camera motion blur: when the camera (pan, zoom or 3D pose) moves during the shutter,
        // average copies of the frame as the camera saw it across the shutter. Everything lies
        // on one plane, so each copy is the rendered frame re-projected exactly (one cheap
        // resample of a cached image, not a re-render of the scene).
        guard settings.blurCamera && shutter > 0.0005 else { return frame }
        let a = camera(at: t - shutter / 2), b = camera(at: t + shutter / 2)
        let probes = Tilt.corners(contentRect) + [CGPoint(x: contentRect.midX, y: contentRect.midY)]
        let shift = probes.map { p -> CGFloat in
            let pa = screen(p, a), pb = screen(p, b)
            return hypot(pa.x - pb.x, pa.y - pb.y)
        }.max() ?? 0
        guard shift > 1.5 else { return frame }
        // Copies near the canvas edge pull in from just outside it; extend the edge pixels.
        let margin = min(canvas.width, canvas.height) * 0.15
        let src = canvas.insetBy(dx: -margin, dy: -margin)
        let cached = frame.insertingIntermediate(cache: true).clampedToExtent().cropped(to: src)
        // Copies at most ~1.5 px apart so long smears stay smooth instead of showing steps.
        let n = min(40, max(2, Int((shift / 1.5).rounded(.up))))
        let copies = (0..<n).compactMap { i -> CIImage? in
            let ti = t - shutter / 2 + shutter * (Double(i) + 0.5) / Double(n)
            return reproject(cached, rect: src, from: cam, to: camera(at: ti))
        }
        return copies.isEmpty ? frame : Self.average(copies).cropped(to: canvas)
    }

    /// macOS-style drop shadows under the popups open at `t` (the capture leaves out the real
    /// ones, as the window's own would double up with the Frame shadow). Cast from each popup's
    /// own outline on the placed recording (flat, so they go through zoom and 3D with it), and
    /// falling on the window where a popup overlaps it: a soft, lowered ambient shadow plus a
    /// faint tight one that defines the edge.
    private func popupShadows(_ src: CIImage, Z: CGAffineTransform, z: CGFloat, at t: Double) -> CIImage {
        let strength = CGFloat(settings.popupShadow)
        guard overflow, strength > 0.01 else { return src }
        let active = popups.filter { t >= $0.start && t < $0.end }
        guard !active.isEmpty else { return src }
        let pt = pointScale * contentRect.width / sourceSize.width * z   // canvas px per point
        var out = src
        for p in active {
            let r = p.frame(at: t)
            let rect = CGRect(x: contentRect.minX + r.x * contentRect.width, y: contentRect.maxY - (r.y + r.h) * contentRect.height,
                              width: r.w * contentRect.width, height: r.h * contentRect.height).applying(Z)
            guard rect.width > 2, rect.height > 2 else { continue }
            // Where a popup covers the window, the capture can't tell the window's pixels in the
            // popup's rounded corners from the popup's own. Rounding its outline (at a radius
            // between a menu's and a dialog's; ones over the background are rounded by their
            // own transparency already) keeps those corners from casting a square shadow.
            let roundMask = Self.roundedRect(rect, radius: min(12 * pt, rect.width / 2, rect.height / 2), color: .white)
            let popup = src.cropped(to: rect).applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: CIImage.empty(),
                kCIInputMaskImageKey: roundMask,
            ])
            func shade(_ opacity: CGFloat) -> CIImage {
                popup.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: opacity),
                ])
            }
            // Ambient: blurred at quarter resolution (the same look for a fraction of the cost).
            let sigma = 13 * pt, q: CGFloat = 0.25
            let ambient = shade(0.5 * strength)
                .transformed(by: CGAffineTransform(scaleX: q, y: q))
                .clampedToExtent().cropped(to: rect.applying(CGAffineTransform(scaleX: q, y: q)).insetBy(dx: -1, dy: -1))
                .applyingGaussianBlur(sigma: sigma * q)
                .transformed(by: CGAffineTransform(scaleX: 1 / q, y: 1 / q))
                .transformed(by: CGAffineTransform(translationX: 0, y: -9 * pt))
            let edge = shade(0.25 * strength).applyingGaussianBlur(sigma: 0.8 * pt)
            out = popup.composited(over: edge.composited(over: ambient.composited(over: out)))
        }
        return out
    }

    /// The recording ready to lay out, and the part of it that goes in `contentRect` (the
    /// window). With popups, the capture is moved and scaled so the window, wherever it was
    /// on its display at `t`, lands on (0, 0, window size); the popups lie around it.
    private func prepare(_ raw: CIImage, at t: Double) -> (CIImage, CGRect) {
        guard overflow, let w = windowTrack.windowRect(at: t) ?? windowStart, w.w > 0, w.h > 0 else {
            let img = isWindow ? Self.normalizeWindow(raw) : raw
            return (img, img.extent)
        }
        let ext = raw.extent
        let win = CGRect(x: ext.minX + w.x * ext.width, y: ext.maxY - (w.y + w.h) * ext.height,
                         width: w.w * ext.width, height: w.h * ext.height)
        let frame = CGRect(origin: .zero, size: sourceSize)
        let moved = raw.transformed(by: CGAffineTransform(scaleX: frame.width / win.width, y: frame.height / win.height)
            .translatedBy(x: -win.minX, y: -win.minY))
        return (moved, frame)
    }

    /// `image` (screen space under camera `from`, covering `rect`) as camera `to` would see it.
    private func reproject(_ image: CIImage, rect: CGRect, from: Camera, to: Camera) -> CIImage? {
        // Screen → flat plane under `from`, then plane → screen under `to`.
        func move(_ s: CGPoint) -> CGPoint? {
            var p = s.applying(from.Z.inverted())
            if let tilt = from.tilt {
                guard let q = tilt.unproject(p) else { return nil }
                p = q
            }
            return screen(p, to)
        }
        if from.tilt == nil && to.tilt == nil {
            return image.transformed(by: from.Z.inverted().concatenating(to.Z))
        }
        let q = Tilt.corners(rect).compactMap(move)
        guard q.count == 4 else { return nil }
        return image.applyingFilter("CIPerspectiveTransform", parameters: [
            "inputTopLeft": CIVector(cgPoint: q[0]),
            "inputTopRight": CIVector(cgPoint: q[1]),
            "inputBottomRight": CIVector(cgPoint: q[2]),
            "inputBottomLeft": CIVector(cgPoint: q[3]),
        ])
    }

    /// The mean of several images (premultiplied, so edges and transparency average correctly).
    static func average(_ images: [CIImage]) -> CIImage {
        let k = 1 / CGFloat(images.count)
        return images.map { scale($0, k) }.reduce(CIImage.empty()) { sum, img in
            img.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: sum])
        }
    }

    /// Multiplies an image's opacity by `k`. (CIColorMatrix works on un-premultiplied colour,
    /// so scaling alpha alone scales the premultiplied result by exactly `k`.)
    private static func scale(_ img: CIImage, _ k: CGFloat) -> CIImage {
        img.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: k)])
    }

    /// One exposure: the frame at time `t` seen through `cam`.
    private func compose(source: CIImage, window: CGRect, at t: Double, camera cam: Camera) -> CIImage {
        let z = cam.z, Z = cam.Z
        let content = popupShadows(placeContent(source, frame: window, Z: Z, z: z), Z: Z, z: z, at: t)
        let rect = contentRect.applying(Z)
        var mask = Self.roundedRect(rect, radius: radius * z, color: .white)
        if overflow {
            // Round the window's corners, but leave popups reaching past its edges alone.
            let white = CIImage(color: .white)
            let big = rect.insetBy(dx: -rect.width * 6, dy: -rect.height * 6)
            // (Overlapping it by a pixel, so the two soft edges don't leave a faint seam.)
            let o: CGFloat = 1
            for strip in [CGRect(x: big.minX, y: big.minY, width: rect.minX - big.minX + o, height: big.height),
                          CGRect(x: rect.maxX - o, y: big.minY, width: big.maxX - rect.maxX + o, height: big.height),
                          CGRect(x: rect.minX, y: big.minY, width: rect.width, height: rect.minY - big.minY + o),
                          CGRect(x: rect.minX, y: rect.maxY - o, width: rect.width, height: big.maxY - rect.maxY + o)] {
                mask = white.cropped(to: strip).composited(over: mask)
            }
        }
        let masked = content.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: mask,
        ])
        // The window layer (content, clicks, cursor) is built flat and composited over the
        // background at the end, after the optional 3D warp.
        var out = masked

        // Click effects.
        let contentPx = contentRect.width / sourceSize.width   // canvas px per source px
        let effect = settings.clickEffect
        if settings.showClicks && effect != .none {
            let unit = pointScale * contentPx * z * CGFloat(settings.clickSize)   // points → canvas px
            for (index, c) in timeline.clicks.enumerated() {
                if c.t > t { break }
                let age = t - c.t
                guard age < effect.duration else { continue }
                let center = canvasPoint(CGPoint(x: c.x, y: c.y)).applying(Z)
                switch effect {
                case .confetti:
                    out = confetti(over: out, at: center, age: age, unit: unit, seed: index)
                    continue
                default:
                    break
                }
                for (radius, alpha) in Self.effectFrames(effect, age: age) where alpha > 0.005 {
                    let r = radius * unit
                    let k = 2 * r / effectImage.extent.width
                    let img = Self.tint(effectImage, settings.clickColor, alpha: alpha)
                        .transformed(by: CGAffineTransform(translationX: center.x - r, y: center.y - r).scaledBy(x: k, y: k))
                    out = img.composited(over: out)
                }
            }
        }

        // Cursor, motion-blurred along its path while the shutter is open.
        if settings.showCursor, let cursor = cursorImage(at: t, Z: Z, z: z, contentPx: contentPx) {
            out = cursor.composited(over: out)
        }

        // Background, shadow and window share one plane; in 3D the whole plane is tilted.
        let bg = cam.pulled ? background.composited(over: wideBackground ?? background) : background
        var scene = out.composited(over: Z.isIdentity ? bg : bg.transformed(by: Z))
        if let tilt = cam.tilt { scene = tilt.warp(scene, flat: bg.extent, zoom: Z) }
        return scene.cropped(to: canvas)
    }

    /// The recording placed in the window rect (under zoom `Z`). When it's shown larger than it
    /// was captured (a small window, and especially when zoomed in), it's resampled with a sharp cubic
    /// rather than bilinear filtering and lightly sharpened in step with the magnification,
    /// which keeps text edges crisp instead of soft.
    private func placeContent(_ source: CIImage, frame ext: CGRect, Z: CGAffineTransform, z: CGFloat) -> CIImage {
        let sx = contentRect.width / ext.width, sy = contentRect.height / ext.height
        let origin = CGPoint(x: contentRect.minX, y: contentRect.minY).applying(Z)
        let mag = max(sx, sy) * z
        var local = source.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
        if overflow {
            // The capture is the whole display: only process what can be on screen (with room
            // for motion blur's edges and 3D's perspective), not every popup-free pixel of it.
            let room: CGFloat = settings.threeD ? 0.5 : 0.2
            let seen = canvas.insetBy(dx: -room * canvas.width, dy: -room * canvas.height)
                .applying(CGAffineTransform(scaleX: sx * z, y: sy * z)
                    .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)).inverted())
                .integral
            local = local.cropped(to: seen.intersection(local.extent))
        }
        // All of the picture, which with popups reaches beyond the window's frame.
        let whole = local.extent
        guard settings.sharpUpscale && mag > 1.05 else {
            return local.transformed(by: CGAffineTransform(scaleX: sx * z, y: sy * z)
                .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y)))
        }
        // Clamp first so the filters don't darken the edges by sampling transparent pixels.
        let up = local.clampedToExtent().cropped(to: whole.insetBy(dx: -4, dy: -4))
            .applyingFilter("CIBicubicScaleTransform", parameters: [
                kCIInputScaleKey: sy * z,
                kCIInputAspectRatioKey: sx / sy,
                "inputB": 0.0,
                "inputC": 0.75,                    // sharp Catmull-Rom-like cubic
            ])
        let amount = min(1, (mag - 1) / 2)          // full strength from 3× magnification
        let sharp = up.applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 0.7 * mag,
            kCIInputIntensityKey: 0.6 * amount,
        ])
        let size = whole.applying(CGAffineTransform(scaleX: sx * z, y: sy * z))
        // Restore the capture's own alpha (transparent window corners), scaled the plain way.
        let alpha = local.transformed(by: CGAffineTransform(scaleX: sx * z, y: sy * z))
        return sharp.cropped(to: size)
            .applyingFilter("CIBlendWithAlphaMask", parameters: [
                kCIInputBackgroundImageKey: CIImage.empty(),
                kCIInputMaskImageKey: alpha,
            ])
            .transformed(by: CGAffineTransform(translationX: origin.x, y: origin.y))
    }

    private func cursorImage(at t: Double, Z: CGAffineTransform, z: CGFloat, contentPx: CGFloat) -> CIImage? {
        let n = timeline.cursor(at: t)
        var alpha: CGFloat = 1
        if settings.hideCursorOutside {
            // Outside the window and any popup that's open.
            var d = CGFloat.infinity
            for r in [NormRect(x: 0, y: 0, w: 1, h: 1)] + popups.filter({ t >= $0.start && t < $0.end }).map(\.rect) {
                let dx = max(0, r.x - n.x, n.x - (r.x + r.w)) * contentRect.width
                let dy = max(0, r.y - n.y, n.y - (r.y + r.h)) * contentRect.height
                d = min(d, hypot(dx, dy))
            }
            alpha = max(0, 1 - d / (14 * unit))
        }
        guard alpha > 0.01 else { return nil }
        let sprite = settings.cursorStyle == .system ? (sprites[timeline.shape(at: t)] ?? styleSprite) : styleSprite
        let press = settings.pressEffect ? CGFloat(timeline.press(at: t)) : 0
        let height = sprite.pointHeight * pointScale * contentPx * CGFloat(settings.cursorSize) * z * (1 - 0.14 * press)
        let k = height / sprite.image.extent.height
        let hot = CGPoint(x: sprite.hotspot.x, y: sprite.image.extent.height - sprite.hotspot.y)
        func stamp(_ p: CGPoint) -> CIImage {
            sprite.image.transformed(by: CGAffineTransform(translationX: p.x, y: p.y)
                .scaledBy(x: k, y: k)
                .translatedBy(x: -hot.x, y: -hot.y))
        }

        var img: CIImage
        let p0 = canvasPoint(timeline.cursor(at: max(0, t - shutter / 2))).applying(Z)
        let p1 = canvasPoint(timeline.cursor(at: t + shutter / 2)).applying(Z)
        let travel = hypot(p1.x - p0.x, p1.y - p0.y)
        if settings.blurCursor && shutter > 0.0005 && travel > 1.5 {
            // Over one shutter the cursor moves in a near-straight line, so a single directional
            // blur of the cursor at mid-shutter matches stamping it along the path, at a
            // fraction of the cost.
            let mid = CGPoint(x: (p0.x + p1.x) / 2, y: (p0.y + p1.y) / 2)
            img = stamp(mid).applyingFilter("CIMotionBlur", parameters: [
                kCIInputRadiusKey: travel / 2,
                kCIInputAngleKey: atan2(p1.y - p0.y, p1.x - p0.x),
            ])
        } else {
            img = stamp(canvasPoint(n).applying(Z))
        }
        if alpha < 0.99 { img = Self.scale(img, alpha) }
        return img
    }

    // MARK: - 3D

    /// The window's angles at time `t`: the slider pose plus the simulated reactive offset,
    /// eased toward flat while zoomed in so zoomed content reads straight-on.
    func pose(at t: Double, zoom z: CGFloat) -> Tilt? {
        guard settings.threeD else { return nil }
        var turn = settings.turn, tilt = settings.tilt
        if !motion.isEmpty {
            let f = max(0, t * Self.motionHz)
            let k = min(Int(f), motion.count - 1), k1 = min(k + 1, motion.count - 1), u = f - Double(k)
            turn += motion[k].turn + (motion[k1].turn - motion[k].turn) * u
            tilt += motion[k].tilt + (motion[k1].tilt - motion[k].tilt) * u
        }
        if z > 1.0005 {
            let k = min(1, Double(z - 1) / max(0.0001, settings.zoomLevel - 1))
            turn *= 1 - 0.7 * k
            tilt *= 1 - 0.7 * k
        }
        let intro = settings.introFlat
            ? CursorTimeline.minimumJerk(min(1, max(0, (t - activityStart) / Self.introEase))) : 1
        let straight = 1 - max(Self.regionWeight(settings.flatRegions, at: t), 1 - intro)
        turn *= straight
        tilt *= straight
        // Straight-on needs no room for perspective, so grow back to full size as it flattens.
        let fit = tiltFit + (1 - tiltFit) * CGFloat(1 - straight)
        return Tilt(rect: contentRect, turn: turn, tilt: tilt, fit: fit)
    }

    static let motionHz = 60.0
    /// Seconds for 3D to ease in once the recording gets going.
    static let introEase = 1.2

    /// The first click, or the first moment the cursor has moved more than 2% of the window
    /// from where it rested at `t0`, whichever comes first.
    static func activityStart(timeline: CursorTimeline, from t0: Double, duration: Double) -> Double {
        let click = timeline.clicks.first { $0.t >= t0 }?.t ?? duration
        let p0 = timeline.cursor(at: t0)
        var t = t0
        while t < click {
            let p = timeline.cursor(at: t)
            if hypot(p.x - p0.x, p.y - p0.y) > 0.02 { return t }
            t += 1.0 / 60
        }
        return min(click, duration)
    }
    /// Seconds to ease into or out of a timeline region (No 3D, No zoom).
    static let regionEase = 0.8

    /// How strongly a set of timeline regions applies at `t`: 0 outside, 1 inside. It eases in
    /// starting at a region's start and back out starting at its end (minimum-jerk curves, so
    /// there's no visible start or stop).
    static func regionWeight(_ regions: [TimeRange], at t: Double) -> Double {
        var f = 0.0
        for r in regions where r.end > r.start {
            guard t >= r.start, t < r.end + regionEase else { continue }
            let entered = CursorTimeline.minimumJerk(min(1, (min(t, r.end) - r.start) / regionEase))
            let left = t > r.end ? CursorTimeline.minimumJerk(min(1, (t - r.end) / regionEase)) : 0
            f = max(f, entered * (1 - left))
        }
        return f
    }

    /// Reactive 3D motion, simulated once at 60 Hz (frames render in any order, so it can't be
    /// stepped per frame). Targets: turn toward where the cursor is, lean with fast moves, and
    /// drift slowly when idle. A critically damped spring then follows those targets, so the
    /// window glides instead of jolting when the cursor jumps.
    private static func simulateMotion(timeline: CursorTimeline, duration: Double,
                                       amount m: Double) -> [(turn: Double, tilt: Double)] {
        guard m > 0.001 else { return [] }
        let dt = 1 / motionHz
        let n = Int((duration * motionHz).rounded(.up)) + 2
        let clamp = { (v: CGFloat) in min(max(Double(v), 0), 1) }
        let cursor = (0..<n).map { i -> (x: Double, y: Double) in
            let p = timeline.cursor(at: Double(i) * dt)
            return (clamp(p.x), clamp(p.y))
        }
        let omega = 2 * Double.pi / 1.1              // response time ≈ 0.35 s, no overshoot
        var out: [(turn: Double, tilt: Double)] = []
        out.reserveCapacity(n)
        var x = (0.0, 0.0), v = (0.0, 0.0)
        for i in 0..<n {
            let t = Double(i) * dt
            let c = cursor[i], b = cursor[max(0, i - 9)]  // 0.15 s ago
            let vx = (c.x - b.x) / 0.15, vy = (b.y - c.y) / 0.15
            // The side the action is on comes toward the viewer; fast moves add a lean.
            // (Split into typed steps: as one expression this takes the type checker minutes.)
            let faceX: Double = -24 * (c.x - 0.5), faceY: Double = -16 * (0.5 - c.y)
            let leanX: Double = 4 * tanh(vx / 1.5), leanY: Double = 3 * tanh(vy / 1.5)
            let driftX: Double = 1.6 * sin(t * Double.pi / 4.5)
            let driftY: Double = sin(t * Double.pi / 6.5 + 1)
            let target: (Double, Double) = (m * (faceX + leanX + driftX), m * (faceY + leanY + driftY))
            if i == 0 { x = target }
            v.0 += (omega * omega * (target.0 - x.0) - 2 * omega * v.0) * dt
            v.1 += (omega * omega * (target.1 - x.1) - 2 * omega * v.1) * dt
            x.0 += v.0 * dt
            x.1 += v.1 * dt
            out.append((x.0, x.1))
        }
        return out
    }

    /// Centre of the zoomed view. The focus is first kept inside the frame at full zoom,
    /// then blended toward the canvas centre in step with the zoom amount. Zoom and position
    /// therefore move as one curve, and the view never shows past the frame's edge.
    /// The blend is measured against the window (`content`): along each axis the offset is the
    /// share of the room the window leaves at this zoom, so whenever the view is wide enough to
    /// show the whole window (zoomed out, or framing a big popup) the window sits dead centre,
    /// with even margins. It eases in (squared) so the slide starts without a jolt.
    static func cameraCenter(focus f: CGPoint, zoom z: CGFloat, level: CGFloat, canvas: CGSize,
                             content: CGSize? = nil) -> CGPoint {
        let L = max(level, z, 1.0001)
        let hw = canvas.width / (2 * L), hh = canvas.height / (2 * L)
        let full = CGPoint(x: min(max(f.x, hw), canvas.width - hw), y: min(max(f.y, hh), canvas.height - hh))
        let win = content ?? canvas
        /// 0 while the view (at zoom z) spans the window along this axis, 1 at full zoom.
        func share(_ view: CGFloat, _ window: CGFloat) -> CGFloat {
            let room = max(0, window / 2 - view / (2 * L))
            guard room > 0.5 else { return 0 }
            let u = min(1, max(0, window / 2 - view / (2 * z)) / room)
            return u * u
        }
        return CGPoint(x: canvas.width / 2 + (full.x - canvas.width / 2) * share(canvas.width, win.width),
                       y: canvas.height / 2 + (full.y - canvas.height / 2) * share(canvas.height, win.height))
    }

    /// The view's centre at zoom `z` on the way to (or back from) full zoom `level`. The view
    /// rectangle moves in step with the scale (its edges travel straight from the whole canvas
    /// to the zoomed-in framing), so zooming in or out is one move toward a fixed spot on
    /// screen: never "in first, then across". At full zoom this is `cameraCenter`.
    static func zoomCenter(focus f: CGPoint, zoom z: CGFloat, level: CGFloat, canvas: CGSize,
                           content: CGSize? = nil) -> CGPoint {
        let L = max(level, z, 1.0001)
        let full = cameraCenter(focus: f, zoom: L, level: L, canvas: canvas, content: content)
        // How far along the zoom is, measured in view size (1/z), so the edges move evenly.
        let p = min(max((1 - 1 / z) / (1 - 1 / L), 0), 1)
        return CGPoint(x: canvas.width / 2 + (full.x - canvas.width / 2) * p,
                       y: canvas.height / 2 + (full.y - canvas.height / 2) * p)
    }

    /// The previous per-frame clamp (kept for comparison in `--analyze`).
    static func clampedCenter(focus f: CGPoint, zoom z: CGFloat, canvas: CGSize) -> CGPoint {
        let hw = canvas.width / (2 * z), hh = canvas.height / (2 * z)
        return CGPoint(x: min(max(f.x, hw), canvas.width - hw), y: min(max(f.y, hh), canvas.height - hh))
    }

    /// Where the recording sits on the canvas: fitted inside the padding and centred.
    static func contentRect(output: CGSize, source: CGSize, padding: Double) -> CGRect {
        let pad = CGFloat(padding) * min(output.width, output.height)
        let s = min((output.width - 2 * pad) / source.width, (output.height - 2 * pad) / source.height)
        let w = source.width * s, h = source.height * s
        return CGRect(x: ((output.width - w) / 2).rounded(), y: ((output.height - h) / 2).rounded(),
                      width: w.rounded(), height: h.rounded())
    }

    /// The part of the recording (normalised, origin top-left; may reach past its edges into
    /// the background) that's in view when the camera is fully zoomed in on content point `p`.
    static func zoomedView(on p: CGPoint, level: Double, output: CGSize, source: CGSize, padding: Double) -> NormRect {
        let cr = contentRect(output: output, source: source, padding: padding)
        let L = CGFloat(max(level, 1.01)), half = 0.5 / L
        let f = CGPoint(x: min(max(p.x, half), 1 - half), y: min(max(p.y, half), 1 - half))
        let c = cameraCenter(focus: CGPoint(x: cr.minX + f.x * cr.width, y: cr.minY + f.y * cr.height),
                             zoom: L, level: L, canvas: output, content: cr.size)
        let vw = output.width / L, vh = output.height / L
        return NormRect(x: (c.x - vw / 2 - cr.minX) / cr.width, y: (c.y - vh / 2 - cr.minY) / cr.height,
                        w: vw / cr.width, h: vh / cr.height)
    }

    func canvasPoint(_ n: CGPoint) -> CGPoint {
        CGPoint(x: contentRect.minX + n.x * contentRect.width, y: contentRect.maxY - n.y * contentRect.height)
    }

    // MARK: - Static layers

    /// The flat background plane (with the window's shadow) over `area`, which is the canvas,
    /// or larger in 3D where tilting the plane shows what lies beyond the canvas edges.
    private static func makeBackground(settings: EditSettings, canvas: CGRect, area: CGRect, contentRect: CGRect,
                                       radius: CGFloat, unit: CGFloat, image: CIImage?, rasterScale: CGFloat = 1) -> CIImage {
        var base: CIImage
        switch settings.backgroundKind {
        case .solid:
            base = CIImage(color: ciColor(settings.solidColor)).cropped(to: area)
        case .image where image != nil:
            let img = image!
            let e = img.extent
            let s = max(area.width / e.width, area.height / e.height)
            base = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)
                .concatenating(CGAffineTransform(scaleX: s, y: s))
                .concatenating(CGAffineTransform(translationX: area.midX - e.width * s / 2,
                                                 y: area.midY - e.height * s / 2)))
            if settings.backgroundBlur > 0.01 {
                base = base.clampedToExtent()
                    .applyingGaussianBlur(sigma: settings.backgroundBlur * Double(min(canvas.width, canvas.height)) * 0.03)
            }
            base = base.cropped(to: area)
        default:
            let preset = Presets.gradients[min(max(settings.gradientIndex, 0), Presets.gradients.count - 1)]
            let g = CIFilter.smoothLinearGradient()
            g.point0 = CGPoint(x: 0, y: canvas.height)
            g.point1 = CGPoint(x: canvas.width, y: 0)
            g.color0 = ciColor(settings.customGradient?.a ?? preset.a)
            g.color1 = ciColor(settings.customGradient?.b ?? preset.b)
            base = g.outputImage!.cropped(to: area)
        }

        if settings.shadow > 0.01 {
            let sh = CGFloat(settings.shadow)
            var shape = roundedRect(contentRect, radius: radius,
                                    color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.35 + 0.35 * sh))
            shape = shape.transformed(by: CGAffineTransform(translationX: 0, y: -unit * 14 * sh))
            let blurred = shape.applyingGaussianBlur(sigma: Double(unit * (10 + 34 * sh)))
            base = blurred.composited(over: base).cropped(to: area)
        }

        // Rasterise once (into GPU memory) so per-frame work is just a cheap image composite.
        let img = resident(base.cropped(to: area), scale: rasterScale)
        // Clamp in 3D so a pixel's worth of rounding at the far edge never shows a gap.
        return area == canvas ? img : img.clampedToExtent().cropped(to: area.insetBy(dx: -64, dy: -64))
    }

    /// `image` drawn once into GPU-shared memory (an IOSurface), so every render reads it in
    /// place. (With intermediates uncached, Core Image copies an image made from a CGImage to
    /// the GPU again on every render: for a 4K background, ~33 MB of CPU work per frame.)
    /// `scale` < 1 stores it at lower resolution (for areas only ever seen smaller).
    static func resident(_ image: CIImage, scale: CGFloat = 1) -> CIImage {
        let ext = image.extent.integral
        guard !ext.isInfinite, ext.width >= 1, ext.height >= 1 else { return image }
        let w = max(1, Int((ext.width * scale).rounded())), h = max(1, Int((ext.height * scale).rounded()))
        let kx = CGFloat(w) / ext.width, ky = CGFloat(h) / ext.height
        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
                     kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attrs, &pb) == kCVReturnSuccess,
              let pb, let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return image }
        context.render(image.transformed(by: CGAffineTransform(scaleX: kx, y: ky).translatedBy(x: -ext.minX, y: -ext.minY)), to: pb,
                       bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: srgb)
        CVBufferSetAttachment(pb, kCVImageBufferCGColorSpaceKey, srgb, .shouldPropagate)
        return CIImage(cvPixelBuffer: pb, options: [.colorSpace: srgb])
            .transformed(by: CGAffineTransform(translationX: ext.minX, y: ext.minY).scaledBy(x: 1 / kx, y: 1 / ky))
    }

    /// (radius in points, opacity) layers for a click effect `age` seconds after the click.
    static func effectFrames(_ e: ClickEffect, age: Double) -> [(CGFloat, CGFloat)] {
        let p = min(max(age / e.duration, 0), 1)
        let out = 1 - pow(1 - p, 3)   // ease-out
        switch e {
        case .ripple:
            return [(CGFloat(10 + 24 * out), CGFloat(pow(1 - p, 1.4) * 0.95))]
        case .pulse:
            return [(CGFloat(9 + 9 * out), CGFloat(pow(1 - p, 1.1) * 0.5))]
        case .doubleRing:
            return [0.0, 0.16].compactMap { delay in
                let q = (age - delay) / (e.duration - 0.16)
                guard q >= 0, q <= 1 else { return nil }
                return (CGFloat(8 + 28 * (1 - pow(1 - q, 3))), CGFloat(pow(1 - q, 1.3) * 0.9))
            }
        case .glow:
            return [(CGFloat(38 * (0.75 + 0.25 * out)), CGFloat(pow(sin(.pi * p), 0.7) * 0.7))]
        case .burst:
            return [(CGFloat(13 + 17 * out), CGFloat(min(1, pow(1 - p, 1.2) * 1.2)))]
        case .none, .confetti:
            return []
        }
    }

    // MARK: - Confetti

    /// Paper confetti: pieces fly up and out, spin, fall with gravity and fade.
    private func confetti(over base: CIImage, at center: CGPoint, age: Double, unit: CGFloat, seed: Int) -> CIImage {
        var out = base
        let d = ClickEffect.confetti.duration
        let fade = age < d * 0.55 ? 1 : max(0, 1 - (age - d * 0.55) / (d * 0.45))
        let gravity = 520.0                                   // points / s²
        for k in 0..<26 {
            var rng = SplitMix(seed: UInt64(seed * 1000 + k))
            let angle = (0.08 + 0.84 * rng.unit()) * .pi      // upper half-circle
            let speed = 140 + 230 * rng.unit()                // points / s
            let drag = 1 - min(age * 0.9, 0.6)                // air resistance
            let x = cos(angle) * speed * age * drag
            let y = sin(angle) * speed * age * drag - 0.5 * gravity * age * age
            let size = 5 + 4 * rng.unit()                     // points (long side)
            let spin = (rng.unit() - 0.5) * 22                // rad / s
            let tilt = rng.unit() * .pi
            let flip = abs(cos(age * (6 + 8 * rng.unit()) + tilt))   // 3-D flutter
            let color = Self.hue(rng.unit())
            let piece = effectImage
            let k0 = CGFloat(size) * unit / piece.extent.width
            let transform = CGAffineTransform(translationX: center.x + CGFloat(x) * unit, y: center.y + CGFloat(y) * unit)
                .rotated(by: CGFloat(spin * age + tilt))
                .scaledBy(x: k0, y: k0 * CGFloat(0.35 + 0.65 * flip))
                .translatedBy(x: -piece.extent.width / 2, y: -piece.extent.height / 2)
            out = Self.tint(piece, color, alpha: CGFloat(fade)).transformed(by: transform).composited(over: out)
        }
        return out
    }

    /// Saturated rainbow colour for confetti.
    private static func hue(_ h: Double) -> RGBA {
        let c = NSColor(calibratedHue: h, saturation: 0.9, brightness: 0.97, alpha: 1).usingColorSpace(.sRGB) ?? .white
        return RGBA(r: c.redComponent, g: c.greenComponent, b: c.blueComponent)
    }

    static func roundedRect(_ rect: CGRect, radius: CGFloat, color: CIColor) -> CIImage {
        let f = CIFilter.roundedRectangleGenerator()
        f.extent = rect
        f.radius = Float(max(0, radius))
        f.color = color
        return f.outputImage ?? CIImage.empty()
    }

    static func ciColor(_ c: RGBA) -> CIColor {
        CIColor(red: c.r, green: c.g, blue: c.b, alpha: c.a, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            ?? CIColor(red: c.r, green: c.g, blue: c.b, alpha: c.a)
    }

    private static func tint(_ img: CIImage, _ c: RGBA, alpha: CGFloat) -> CIImage {
        img.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: alpha * c.a),
            "inputBiasVector": CIVector(x: c.r, y: c.g, z: c.b, w: 0),
        ])
    }

}

// MARK: - AVFoundation glue

enum CompositionBuilder {
    /// The recording shifted half a frame earlier. Each output frame (on an exact 1/60 s grid)
    /// shows the latest source frame at or before its time. ScreenCaptureKit's timestamps sit
    /// close to that same grid but wobble by a millisecond or two, so without the shift some
    /// output frames get two new source frames (one is skipped) and the next gets none (a
    /// repeat), which reads as stutter during scrolling and typing. Shifted by half a frame,
    /// each output frame picks the nearest source frame and the wobble can't flip the choice.
    /// Dropped from the start of every recording by `retimed`.
    static let lead = CMTime(value: 1, timescale: 120)

    /// Editor playback: the recording with an audio track laid alongside, its 0:00 at
    /// `offset` seconds into the video. Only the player uses this; exports stay silent.
    static func withAudio(_ video: AVAsset, audio url: URL, offset: Double) async throws -> AVAsset {
        let comp = AVMutableComposition()
        let duration = try await video.load(.duration)
        for src in try await video.loadTracks(withMediaType: .video) {
            guard let dst = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            try dst.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: src, at: .zero)
            dst.preferredTransform = try await src.load(.preferredTransform)
        }
        let audio = AVURLAsset(url: url)
        guard let src = try await audio.loadTracks(withMediaType: .audio).first,
              let dst = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return comp }
        let skip = max(0, -offset), at = max(0, offset)
        let length = min(try await audio.load(.duration).seconds - skip, duration.seconds - at)
        guard length > 0.01 else { comp.removeTrack(dst); return comp }   // the track misses the recording
        let ts: CMTimeScale = 48000
        try dst.insertTimeRange(CMTimeRange(start: CMTime(seconds: skip, preferredTimescale: ts),
                                            duration: CMTime(seconds: length, preferredTimescale: ts)),
                                of: src, at: CMTime(seconds: at, preferredTimescale: ts))
        return comp
    }

    static func retimed(_ asset: AVAsset) async throws -> AVAsset {
        let comp = AVMutableComposition()
        guard let src = try await asset.loadTracks(withMediaType: .video).first,
              let dst = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return asset }
        let duration = try await asset.load(.duration)
        try dst.insertTimeRange(CMTimeRange(start: lead, end: duration), of: src, at: .zero)
        dst.preferredTransform = try await src.load(.preferredTransform)
        return comp
    }

    static func videoComposition(asset: AVAsset, renderer: FrameRenderer) async throws -> AVMutableVideoComposition {
        let comp = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
            let image = renderer.render(source: request.sourceImage, at: request.compositionTime.seconds)
            request.finish(with: image, context: FrameRenderer.context)
        }
        comp.renderSize = renderer.outputSize
        comp.frameDuration = CMTime(value: 1, timescale: 60)
        // Render on a fixed 60 fps grid instead of following the (sparse) capture timestamps,
        // so cursor motion and zooms stay smooth even when the screen content is static.
        comp.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        return comp
    }

    /// Renders the edited recording to a movie (60 fps; H.264, HEVC or ProRes) or an animated
    /// GIF (25 fps), straight from the video composition into a writer. With `audio`, movies
    /// also carry that track (its 0:00 at `offset` seconds into the recording), cut to the
    /// same range as the picture.
    static func export(asset: AVAsset, renderer: FrameRenderer, settings: EditSettings, preset: ExportPreset = .current,
                       audio: URL? = nil, audioOffset: Double = 0,
                       duration: Double, to url: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let fps: Int32 = preset.isGIF ? 25 : 60
        var source = asset
        if let audio, !preset.isGIF {
            source = try await withAudio(asset, audio: audio, offset: audioOffset)
        }
        let comp = try await videoComposition(asset: source, renderer: renderer)
        comp.frameDuration = CMTime(value: 1, timescale: fps)
        // The reader rejects a range past the movie's real end (a few ms short of the recorded
        // duration once retimed), so clamp to it.
        let length = min(duration, try await asset.load(.duration).seconds)
        let start = max(0, min(settings.trimStart, length - 0.1))
        let end = max(min(settings.trimEnd ?? length, length), start + 0.1)
        let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                end: CMTime(seconds: end, preferredTimescale: 600))
        let total = max(1, Int((end - start) * Double(fps)))

        let reader = try AVAssetReader(asset: source)
        reader.timeRange = range
        let tracks = try await source.loadTracks(withMediaType: .video)
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        output.videoComposition = comp
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Recorder.Failure(errorDescription: "Couldn’t read the recording.") }
        reader.add(output)
        // The audio, decoded to 48 kHz stereo PCM for the encoder.
        var audioOutput: AVAssetReaderOutput?
        let audioTracks = preset.isGIF ? [] : try await source.loadTracks(withMediaType: .audio)
        if !audioTracks.isEmpty {
            let out = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            out.alwaysCopiesSampleData = false
            if reader.canAdd(out) { reader.add(out); audioOutput = out }
        }
        try? FileManager.default.removeItem(at: url)

        if preset.isGIF {
            try await writeGIF(reader: reader, output: output, fps: Int(fps), total: total, to: url, progress: progress)
        } else {
            try await writeMovie(reader: reader, output: output, audio: audioOutput, start: range.start,
                                 size: renderer.outputSize, codec: settings.codec,
                                 bitsPerPixel: preset.bitsPerPixel, total: total, to: url, progress: progress)
        }
    }

    private static func writeMovie(reader: AVAssetReader, output: AVAssetReaderOutput, audio: AVAssetReaderOutput?,
                                   start: CMTime, size: CGSize, codec: ExportCodec,
                                   bitsPerPixel: Double, total: Int, to url: URL,
                                   progress: @escaping @Sendable (Double) -> Void) async throws {
        let w = Int(size.width), h = Int(size.height)
        var settings: [String: Any] = [AVVideoWidthKey: w, AVVideoHeightKey: h]
        switch codec {
        case .prores:
            settings[AVVideoCodecKey] = AVVideoCodecType.proRes422HQ
        case .h264, .hevc:
            // Screen content compresses well; these rates keep small text crisp at 60 fps.
            let bpp = bitsPerPixel > 0 ? bitsPerPixel : (codec == .hevc ? 0.09 : 0.14)
            settings[AVVideoCodecKey] = codec == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264
            var props: [String: Any] = [
                AVVideoAverageBitRateKey: Double(w * h) * 60 * bpp,
                AVVideoExpectedSourceFrameRateKey: 60,
                AVVideoMaxKeyFrameIntervalKey: 120,
            ]
            if codec == .h264 { props[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
            settings[AVVideoCompressionPropertiesKey] = props
        }
        let writer = try AVAssetWriter(outputURL: url, fileType: codec == .prores ? .mov : .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw Recorder.Failure(errorDescription: "Can’t write \(codec.rawValue) at \(w)×\(h).") }
        writer.add(input)
        // Audio: AAC for MP4s, uncompressed PCM alongside a ProRes master.
        var audioInput: AVAssetWriterInput?
        if audio != nil {
            let aSettings: [String: Any] = codec == .prores
                ? [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                   AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                   AVLinearPCMIsNonInterleaved: false]
                : [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                   AVEncoderBitRateKey: 256_000]
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
            a.expectsMediaDataInRealTime = false
            if writer.canAdd(a) { writer.add(a); audioInput = a }
        }
        guard reader.startReading() else { throw reader.error ?? Recorder.Failure(errorDescription: "Couldn’t read the recording.") }
        guard writer.startWriting() else { throw writer.error ?? Recorder.Failure(errorDescription: "Couldn’t start writing.") }
        writer.startSession(atSourceTime: start)

        /// Feeds each stream (picture, sound) from the reader to the writer on its own queue,
        /// and finishes once all of them have (or on the first failure, or a cancel).
        final class Pump: @unchecked Sendable {
            let reader: AVAssetReader, writer: AVAssetWriter
            private let lock = NSLock()
            private var remaining: Int
            private var cont: CheckedContinuation<Void, Error>?
            var frames = 0
            init(_ r: AVAssetReader, _ w: AVAssetWriter, streams: Int, _ c: CheckedContinuation<Void, Error>) {
                reader = r; writer = w; remaining = streams; cont = c
            }
            func done(_ error: Error?) {
                lock.lock(); defer { lock.unlock() }
                guard let c = cont else { return }
                if let error {
                    cont = nil
                    reader.cancelReading()
                    writer.cancelWriting()
                    c.resume(throwing: error)
                    return
                }
                remaining -= 1
                if remaining == 0 { cont = nil; c.resume() }
            }
            /// One stream's reader output and writer input, only ever touched on that stream's queue.
            final class Stream: @unchecked Sendable {
                let output: AVAssetReaderOutput, input: AVAssetWriterInput
                init(_ o: AVAssetReaderOutput, _ i: AVAssetWriterInput) { output = o; input = i }
            }
            func feed(_ output: AVAssetReaderOutput, into input: AVAssetWriterInput, label: String,
                      onSample: (@Sendable () -> Void)? = nil) {
                let stream = Stream(output, input)
                input.requestMediaDataWhenReady(on: DispatchQueue(label: "screencast.export.\(label)")) { [self] in
                    let output = stream.output, input = stream.input
                    while input.isReadyForMoreMediaData {
                        guard reader.status != .cancelled, let sb = output.copyNextSampleBuffer() else {
                            switch reader.status {
                            case .cancelled: done(CancellationError())
                            case .failed: done(reader.error ?? Recorder.Failure(errorDescription: "Reading failed."))
                            default: input.markAsFinished(); done(nil)
                            }
                            return
                        }
                        if !input.append(sb) {
                            done(writer.error ?? Recorder.Failure(errorDescription: "Writing failed."))
                            return
                        }
                        onSample?()
                    }
                }
            }
        }
        // Cancelling the task stops the reader; the pumps then stop the writer and throw.
        var pumpRef: Pump?
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let pump = Pump(reader, writer, streams: audioInput == nil ? 1 : 2, cont)
                pumpRef = pump
                pump.feed(output, into: input, label: "video") {
                    pump.frames += 1
                    progress(min(1, Double(pump.frames) / Double(total)))
                }
                if let audio, let audioInput { pump.feed(audio, into: audioInput, label: "audio") }
            }
        } onCancel: {
            reader.cancelReading()
        }
        _ = pumpRef
        await writer.finishWriting()
        if writer.status == .failed { throw writer.error ?? Recorder.Failure(errorDescription: "Writing failed.") }
    }

    private static func writeGIF(reader: AVAssetReader, output: AVAssetReaderOutput, fps: Int, total: Int, to url: URL,
                                 progress: @escaping @Sendable (Double) -> Void) async throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "com.compuserve.gif" as CFString, total, nil) else {
            throw Recorder.Failure(errorDescription: "Couldn’t create the GIF.")
        }
        CGImageDestinationSetProperties(dest, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0],
        ] as CFDictionary)
        let frameProps = [kCGImagePropertyGIFDictionary: [
            kCGImagePropertyGIFDelayTime: 1.0 / Double(fps),
            kCGImagePropertyGIFUnclampedDelayTime: 1.0 / Double(fps),
        ]] as CFDictionary
        guard reader.startReading() else { throw reader.error ?? Recorder.Failure(errorDescription: "Couldn’t read the recording.") }
        var count = 0
        while let sb = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let pb = sb.imageBuffer else { continue }
            var cg: CGImage?
            VTCreateCGImageFromCVPixelBuffer(pb, options: nil, imageOut: &cg)
            if let cg { CGImageDestinationAddImage(dest, cg, frameProps) }
            count += 1
            progress(min(1, Double(count) / Double(total)))
        }
        if reader.status == .failed { throw reader.error ?? Recorder.Failure(errorDescription: "Reading failed.") }
        guard CGImageDestinationFinalize(dest) else { throw Recorder.Failure(errorDescription: "Couldn’t finish the GIF.") }
    }
}
