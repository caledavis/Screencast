import AVFoundation
import CoreVideo

/// A popup seen in the recording: a dialog, sheet, popover or menu drawn on top of the window
/// for a while. `rect` is normalised to the captured content (origin top-left).
struct Popup: Codable, Equatable {
    var start: Double
    var end: Double
    var rect: NormRect
    /// Where it was over time (same space as `rect`, which covers all of these), for popups
    /// recorded as windows; nil for ones found in the picture.
    var frames: [WindowSample]? = nil

    /// Where it was at `t`.
    func frame(at t: Double) -> NormRect {
        guard let f = frames, !f.isEmpty else { return rect }
        return f.last(where: { $0.t <= t })?.rect ?? f[0].rect
    }

    /// This popup normalised to `frame` (itself normalised the same way as `rect`).
    func relative(to frame: NormRect) -> Popup {
        Popup(start: start, end: end, rect: NormRect(x: (rect.x - frame.x) / frame.w, y: (rect.y - frame.y) / frame.h,
                                                     w: rect.w / frame.w, h: rect.h / frame.h))
    }

    /// Mostly inside the recorded window (auto-zoom frames these; ones reaching out of it
    /// are shown by zooming out instead).
    var isInsideWindow: Bool {
        rect.x > -0.03 && rect.y > -0.03 && rect.x + rect.w < 1.03 && rect.y + rect.h < 1.03
    }
}

/// Finds popups in a recording from the pictures alone, so it works on any app (and on
/// recordings made before this existed). It samples the video ten times a second at low
/// resolution and looks for a rectangle of new content appearing on top of an otherwise
/// unchanged (or uniformly dimmed, as behind a modal dialog) window, then follows it until
/// the rest of the window changes or the area goes back to what was there before.
enum PopupDetector {
    static let version = 1
    static let step = 0.1            // seconds between samples
    static let gridWidth = 240
    /// Prints why candidates are rejected (`SCREENCAST_POPUP_DEBUG=1`).
    static let debug = ProcessInfo.processInfo.environment["SCREENCAST_POPUP_DEBUG"] != nil
    nonisolated(unsafe) static var debugTime = 0.0

    struct Saved: Codable {
        var version: Int
        var popups: [Popup]
    }

    /// A low-resolution luminance picture (-1 = transparent).
    struct Frame {
        let w: Int, h: Int
        var v: [Float]
        subscript(x: Int, y: Int) -> Float { v[y * w + x] }
    }

    struct Box: Equatable {
        var x0: Int, y0: Int, x1: Int, y1: Int   // inclusive cells
        var area: Int { (x1 - x0 + 1) * (y1 - y0 + 1) }
        func contains(_ x: Int, _ y: Int) -> Bool { x >= x0 && x <= x1 && y >= y0 && y <= y1 }
        func iou(_ o: Box) -> Double {
            let ix = max(0, min(x1, o.x1) - max(x0, o.x0) + 1), iy = max(0, min(y1, o.y1) - max(y0, o.y0) + 1)
            let i = Double(ix * iy)
            return i / Double(area + o.area - ix * iy)
        }
    }

    // MARK: - Reading the video

    /// `inputs`: times of clicks and key presses. Popups open in response to one, so a change
    /// with no input just before it (scrolling, an animation, a page loading) is ignored.
    static func detect(video: URL, inputs: [Double], progress: (@Sendable (Double) -> Void)? = nil) async throws -> [Popup] {
        let asset = AVURLAsset(url: video)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return [] }
        let duration = try await asset.load(.duration).seconds
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Recorder.Failure(errorDescription: "Can’t read the recording.") }

        var tracker = Tracker(inputs: inputs.sorted())
        var next = 0.0
        var t0: Double?
        while let sb = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let pts = sb.presentationTimeStamp.seconds
            if t0 == nil { t0 = pts }
            let t = pts - (t0 ?? 0)
            guard t >= next, let pb = sb.imageBuffer else { continue }
            next = t + step * 0.98
            debugTime = t
            tracker.add(downsample(pb), at: t)
            if duration > 0 { progress?(min(1, t / duration)) }
        }
        tracker.finish(at: duration)
        return tracker.popups
    }

    static func downsample(_ pb: CVPixelBuffer) -> Frame {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let W = CVPixelBufferGetWidth(pb), H = CVPixelBufferGetHeight(pb)
        let row = CVPixelBufferGetBytesPerRow(pb)
        let w = gridWidth, h = max(8, Int(Double(gridWidth) * Double(H) / Double(W)))
        var v = [Float](repeating: -1, count: w * h)
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return Frame(w: w, h: h, v: v) }
        for gy in 0..<h {
            for gx in 0..<w {
                // Average a 3×3 pattern of pixels inside the cell.
                var sum: Float = 0, n: Float = 0
                for sy in 0..<3 {
                    let py = min(H - 1, Int((Double(gy) + (Double(sy) + 0.5) / 3) * Double(H) / Double(h)))
                    for sx in 0..<3 {
                        let px = min(W - 1, Int((Double(gx) + (Double(sx) + 0.5) / 3) * Double(W) / Double(w)))
                        let p = base + py * row + px * 4
                        guard p[3] > 128 else { continue }
                        let a = Float(p[3]) / 255
                        sum += (0.0722 * Float(p[0]) + 0.7152 * Float(p[1]) + 0.2126 * Float(p[2])) / 255 / a
                        n += 1
                    }
                }
                if n >= 5 { v[gy * w + gx] = sum / n }
            }
        }
        return Frame(w: w, h: h, v: v)
    }

    // MARK: - Tracking

    struct Tracker {
        let inputs: [Double]
        private(set) var popups: [Popup] = []
        /// The last settled picture with no popup open.
        private var base: Frame?
        private var previous: Frame?
        /// A candidate seen on the previous sample (popups are confirmed on two in a row,
        /// which also lets open animations finish).
        private var candidate: (box: Box, t: Double)?
        /// The popup that's open: its box, the picture once it had opened, and the base under it.
        private var open: (box: Box, t: Double, look: Frame, under: Frame)?

        // Explicit: with private stored properties, Swift 6.3 makes the memberwise init private.
        init(inputs: [Double]) { self.inputs = inputs }

        mutating func add(_ f: Frame, at t: Double) {
            defer { previous = f }
            guard let prev = previous else { base = f; return }

            if let o = open {
                if PopupDetector.closed(o.box, now: f, opened: o.look, under: o.under) {
                    close(at: t)
                    // Another popup may have replaced this one (over the same dimmed window).
                    base = o.under
                } else {
                    return
                }
            }

            guard let b = base else { base = f; return }
            let prompted = inputs.contains { t - $0 > -0.1 && t - $0 < 1.5 }
            if prompted, let box = PopupDetector.findPopup(now: f, before: b) {
                if let c = candidate, c.box.iou(box) > 0.6 {
                    open = (box, c.t, f, b)
                    candidate = nil
                } else {
                    candidate = (box, t)
                }
                return
            }
            candidate = nil
            if PopupDetector.changedFraction(f, prev, threshold: 0.04) < 0.004 { base = f }
        }

        mutating func finish(at t: Double) { close(at: t) }

        private mutating func close(at t: Double) {
            guard let o = open else { return }
            open = nil
            guard t - o.t >= 0.4 else { return }
            let w = Double(o.look.w), h = Double(o.look.h)
            popups.append(Popup(start: o.t, end: t,
                                rect: NormRect(x: Double(o.box.x0) / w, y: Double(o.box.y0) / h,
                                               w: Double(o.box.x1 - o.box.x0 + 1) / w,
                                               h: Double(o.box.y1 - o.box.y0 + 1) / h)))
        }
    }

    // MARK: - Picture tests

    /// How much brighter or darker `now` is than `before` overall (median ratio): about 1
    /// normally, about 0.5–0.8 when a modal dims the window.
    static func dimFactor(_ now: Frame, _ before: Frame) -> Float {
        var r: [Float] = []
        r.reserveCapacity(now.v.count / 3)
        var i = 0
        while i < now.v.count {
            let b = before.v[i], c = now.v[i]
            if b > 0.15 && c >= 0 { r.append(c / b) }
            i += 3
        }
        guard !r.isEmpty else { return 1 }
        r.sort()
        return r[r.count / 2]
    }

    static func changedFraction(_ a: Frame, _ b: Frame, threshold: Float, k: Float = 1, outside box: Box? = nil, inside: Box? = nil) -> Double {
        var changed = 0, total = 0
        for y in 0..<a.h {
            for x in 0..<a.w {
                if let box, box.contains(x, y) { continue }
                if let inside, !inside.contains(x, y) { continue }
                let p = a[x, y], q = b[x, y]
                guard p >= 0, q >= 0 else { continue }
                total += 1
                if abs(p - k * q) > threshold { changed += 1 }
            }
        }
        return total == 0 ? 0 : Double(changed) / Double(total)
    }

    /// The popup's rectangle, if `now` is `before` plus one rectangle of new content on top
    /// (with the rest of the window unchanged or uniformly dimmed).
    static func findPopup(now: Frame, before: Frame) -> Box? {
        let w = now.w, h = now.h
        let k = dimFactor(now, before)
        guard k < 1.05 else { return nil }   // brightening: a popup going away, not appearing
        var mask = [Bool](repeating: false, count: w * h)
        var any = 0
        for i in 0..<mask.count where now.v[i] >= 0 && before.v[i] >= 0 && abs(now.v[i] - k * before.v[i]) > 0.07 {
            mask[i] = true
            any += 1
        }
        guard Double(any) / Double(w * h) > 0.004 else { return nil }

        // Grow by a cell so a popup's text and its plain background join up, then take the
        // largest connected region.
        var grown = mask
        for y in 0..<h { for x in 0..<w where mask[y * w + x] {
            for dy in -2...2 { for dx in -2...2 {
                let xx = x + dx, yy = y + dy
                if xx >= 0, yy >= 0, xx < w, yy < h { grown[yy * w + xx] = true }
            } }
        } }
        var seen = [Bool](repeating: false, count: w * h)
        var best: (box: Box, count: Int)?
        for start in 0..<(w * h) where grown[start] && !seen[start] {
            var stack = [start]
            seen[start] = true
            var box = Box(x0: w, y0: h, x1: 0, y1: 0)
            var count = 0
            while let i = stack.popLast() {
                let x = i % w, y = i / w
                count += 1
                box.x0 = min(box.x0, x); box.x1 = max(box.x1, x); box.y0 = min(box.y0, y); box.y1 = max(box.y1, y)
                for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let xx = x + dx, yy = y + dy
                    guard xx >= 0, yy >= 0, xx < w, yy < h else { continue }
                    let j = yy * w + xx
                    if grown[j] && !seen[j] { seen[j] = true; stack.append(j) }
                }
            }
            if count > (best?.count ?? 0) { best = (box, count) }
        }
        guard var box = best?.box else { return nil }
        // Undo the growth.
        box = Box(x0: min(box.x0 + 2, box.x1), y0: min(box.y0 + 2, box.y1), x1: max(box.x1 - 2, box.x0), y1: max(box.y1 - 2, box.y0))

        let frac = Double(box.area) / Double(w * h)
        let outside = changedFraction(now, before, threshold: 0.07, k: k, outside: box.expanded(by: 3, w: w, h: h))
        let edge = edgeScore(now, box)
        if debug {
            print(String(format: "  %6.2f k %.2f box %d,%d–%d,%d frac %.3f outside %.4f edge %.2f",
                         debugTime, k, box.x0, box.y0, box.x1, box.y1, frac, outside, edge))
        }
        guard frac > 0.012, frac < 0.65, box.x1 - box.x0 >= 8, box.y1 - box.y0 >= 7 else { return nil }
        // Everything outside is the same as before (allowing for dimming).
        guard outside < 0.01 else { return nil }
        // A popup sits on top: its edge stands out from what's around it. (Content that
        // merely changed inside an existing panel continues into its surroundings.)
        guard edge > 0.45 || k < 0.9 else { return nil }
        return box
    }

    /// Share of the box's outline where the inside differs clearly from just outside.
    static func edgeScore(_ f: Frame, _ b: Box) -> Double {
        var hits = 0, total = 0
        func test(_ ix: Int, _ iy: Int, _ ox: Int, _ oy: Int) {
            guard ox >= 0, oy >= 0, ox < f.w, oy < f.h else { return }
            let a = f[ix, iy], o = f[ox, oy]
            guard a >= 0, o >= 0 else { return }
            total += 1
            if abs(a - o) > 0.03 { hits += 1 }
        }
        for x in b.x0...b.x1 { test(x, b.y0, x, b.y0 - 2); test(x, b.y1, x, b.y1 + 2) }
        for y in b.y0...b.y1 { test(b.x0, y, b.x0 - 2, y); test(b.x1, y, b.x1 + 2, y) }
        return total == 0 ? 0 : Double(hits) / Double(total)
    }

    /// The popup has gone: the rest of the window changed, or its area shows what was underneath again.
    static func closed(_ box: Box, now: Frame, opened: Frame, under: Frame) -> Bool {
        if changedFraction(now, opened, threshold: 0.07, outside: box.expanded(by: 3, w: now.w, h: now.h)) > 0.02 { return true }
        return changedFraction(now, under, threshold: 0.05, inside: box) < 0.08
    }
}

extension PopupDetector.Box {
    func expanded(by d: Int, w: Int, h: Int) -> Self {
        .init(x0: max(0, x0 - d), y0: max(0, y0 - d), x1: min(w - 1, x1 + d), y1: min(h - 1, y1 + d))
    }
}

extension RecordingFolder {
    var popupsURL: URL { url.appendingPathComponent("popups.json") }

    /// Popups found by `PopupDetector`, or nil if it hasn't run (or ran an older version).
    func loadPopups() -> [Popup]? {
        guard let s = JSONIO.read(PopupDetector.Saved.self, from: popupsURL), s.version == PopupDetector.version else { return nil }
        return s.popups
    }

    /// Detected popups, which are normalised to the whole capture, moved into the recorded
    /// window's space for recordings that capture its whole display.
    func detectedPopups(_ found: [Popup], meta: RecordingMeta) -> [Popup] {
        guard let w = meta.window else { return found }
        return found.map { $0.relative(to: w) }
    }

    func savePopups(_ p: [Popup]) {
        try? JSONIO.write(PopupDetector.Saved(version: PopupDetector.version, popups: p), to: popupsURL)
    }
}
