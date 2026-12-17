import Foundation
import CoreGraphics

/// Speed curve for camera moves (zoom in, pans, zoom out).
enum ZoomEasing: String, Codable, CaseIterable, Identifiable {
    case smooth = "Smooth"          // ease in + out (minimum jerk)
    case easeIn = "Ease In"         // accelerate
    case easeOut = "Ease Out"       // decelerate
    case linear = "Linear"
    case overshoot = "Overshoot"    // goes slightly past, then settles
    var id: String { rawValue }

    func apply(_ x: Double) -> Double {
        let u = min(max(x, 0), 1)
        switch self {
        case .smooth: return CursorTimeline.minimumJerk(u)
        case .easeIn: return u * u * u
        case .easeOut: return 1 - pow(1 - u, 3)
        case .linear: return u
        case .overshoot:
            let c1 = 1.4, c3 = c1 + 1
            return 1 + c3 * pow(u - 1, 3) + c1 * pow(u - 1, 2)
        }
    }
}

enum CursorMotion: String, Codable, CaseIterable, Identifiable {
    /// Glide in smooth arcs between the points where the mouse rested or clicked.
    case arcs = "Arcs"
    /// Spring-smoothed version of the real path.
    case smooth = "Smooth"
    /// Exactly as recorded.
    case raw = "Raw"
    var id: String { rawValue }
}

/// Pre-computed cursor path + auto-zoom curve for a recording.
/// Positions are normalised to the captured content (origin top-left).
struct CursorTimeline {
    static let hz = 240.0

    struct Options {
        var motion: CursorMotion = .arcs
        var smoothing = 0.55        // spring amount (Smooth mode, and drags in Arcs mode)
        var curve = 0.5             // arc bend, 0 = straight lines
        var contentSize = CGSize(width: 1440, height: 900)   // captured area in points
        var zoomLevel = 1.8
        var zoomEasing: ZoomEasing = .smooth
        var zoomDuration = 0.9      // seconds per camera move
        var autoZoom = true            // clicks, typing and popups drive the camera
        var noZoom: [TimeRange] = []   // clicks in these don't trigger a zoom
        var focus: [FocusRegion] = []  // manual camera points (work with or without auto-zoom)
        var followTyping = true        // typing bursts zoom in on the text caret
        var popups: [Popup] = []       // dialogs and menus found in the picture (framed whole)
    }

    let samples: [CursorSample]
    let clicks: [ClickEvent]
    private var xs: [Float] = []
    private var ys: [Float] = []
    private var fxs: [Float] = []
    private var fys: [Float] = []
    private var zs: [Float] = []
    /// The camera's zoom level at full zoom-in (lower while framing a big popup).
    private var ls: [Float] = []
    /// How much the manual (Focus) camera is in charge, 0...1.
    private var ms: [Float] = []

    init(log: InputLog, duration: Double, options o: Options) {
        samples = log.samples.sorted { $0.t < $1.t }
        clicks = log.clicks.sorted { $0.t < $1.t }

        let n = max(2, Int((duration * Self.hz).rounded(.up)) + 2)
        let raw = (0..<n).map { k in Self.rawPosition(samples, at: Double(k) / Self.hz) }
        let smooth = Self.springPath(raw, clicks: clicks, smoothing: o.smoothing)

        var path: [CGPoint]
        switch o.motion {
        case .raw:
            path = raw
        case .smooth:
            path = smooth
        case .arcs:
            let moves = ArcPlanner(samples: samples, clicks: clicks, size: o.contentSize, curve: o.curve).plan()
            path = Self.render(moves: moves, raw: raw, smooth: smooth, count: n)
        }

        // Auto-zoom camera: planned shots, eased, then lightly smoothed.
        // Focus regions are the user's call: auto-zoom leaves the action inside them alone.
        let typing = o.autoZoom && o.followTyping ? Self.typingPoints(log.keys, clicks: clicks, path: path) : []
        let ignored = o.noZoom + o.focus.map { TimeRange(start: $0.start, end: $0.end) }
        let zoomClicks = o.autoZoom ? (clicks + typing).filter { c in !ignored.contains { c.t >= $0.start && c.t < $0.end } }
            .sorted { $0.t < $1.t } : []
        let camera = ZoomCamera(clicks: zoomClicks, path: path, level: max(o.zoomLevel, 1.01),
                                easing: o.zoomEasing, duration: o.zoomDuration, typing: typing.map(\.t),
                                popups: o.autoZoom ? o.popups.filter { p in !ignored.contains { p.start >= $0.start && p.start < $0.end } } : [])
        let manual = FocusCamera(regions: o.focus, level: max(o.zoomLevel, 1.01), easing: o.zoomEasing, duration: o.zoomDuration)
        var cz = 1.0, cvz = 0.0, cl = max(o.zoomLevel, 1.01), cvl = 0.0
        var fx = Double(path[0].x), fy = Double(path[0].y), fvx = 0.0, fvy = 0.0
        xs.reserveCapacity(n); ys.reserveCapacity(n); fxs.reserveCapacity(n); fys.reserveCapacity(n); zs.reserveCapacity(n)
        for k in 0..<n {
            let t = Double(k) / Self.hz
            var shot = camera.state(at: t)
            var mw = 0.0
            if let m = manual.state(at: t) {
                // Blend the manual camera over the automatic one. Focus only cross-fades while
                // auto-zoom is actually zoomed; otherwise the manual camera aims from the start.
                mw = min(max(m.weight, 0), 1)
                let autoAmount = shot.level > 1.0001 ? (shot.zoom - 1) / (shot.level - 1) : 0
                let fw = autoAmount < 0.001 ? 1 : mw
                shot = (zoom: shot.zoom + (manual.level - shot.zoom) * m.weight,
                        focus: CGPoint(x: shot.focus.x + (m.focus.x - shot.focus.x) * fw,
                                       y: shot.focus.y + (m.focus.y - shot.focus.y) * fw),
                        level: shot.level + (manual.level - shot.level) * mw)
            }
            if k == 0 {
                (cz, fx, fy, cl) = (shot.zoom, Double(shot.focus.x), Double(shot.focus.y), shot.level)
            } else {
                Self.spring(&cz, &cvz, target: shot.zoom, omega: 14, dt: 1 / Self.hz)
                Self.spring(&cl, &cvl, target: shot.level, omega: 14, dt: 1 / Self.hz)
                Self.spring(&fx, &fvx, target: Double(shot.focus.x), omega: 14, dt: 1 / Self.hz)
                Self.spring(&fy, &fvy, target: Double(shot.focus.y), omega: 14, dt: 1 / Self.hz)
            }
            xs.append(Float(path[k].x)); ys.append(Float(path[k].y))
            fxs.append(Float(fx)); fys.append(Float(fy)); zs.append(Float(max(cz, 1))); ls.append(Float(max(cl, 1.0001)))
            ms.append(Float(mw))
        }
    }

    /// Typing as camera targets: where the caret was (or, if the app didn't say, the last click
    /// before it, or the mouse), thinned to one point every half second unless the caret jumps.
    static func typingPoints(_ keys: [KeyEvent], clicks: [ClickEvent], path: [CGPoint]) -> [ClickEvent] {
        var out: [ClickEvent] = []
        for k in keys where k.label == nil && k.t >= 0 {
            let p: CGPoint
            if let x = k.x, let y = k.y {
                p = CGPoint(x: x, y: y)
            } else if let c = clicks.last(where: { $0.t <= k.t && k.t - $0.t < 60 }) {
                p = CGPoint(x: c.x, y: c.y)
            } else {
                let i = min(max(Int(k.t * hz), 0), path.count - 1)
                p = path[i]
            }
            if let last = out.last, k.t - last.t < 0.5, hypot(p.x - last.x, p.y - last.y) < 0.03 { continue }
            out.append(ClickEvent(t: k.t, x: p.x, y: p.y, button: 0, upT: nil))
        }
        return out
    }

    // MARK: Queries

    func cursor(at t: Double) -> CGPoint { lookup(xs, ys, t) }
    func focus(at t: Double) -> CGPoint { lookup(fxs, fys, t) }

    func zoom(at t: Double) -> Double {
        guard !zs.isEmpty else { return 1 }
        let f = max(0, t * Self.hz)
        let k = min(Int(f), zs.count - 1), k1 = min(k + 1, zs.count - 1)
        return Double(zs[k] + (zs[k1] - zs[k]) * Float(f - Double(k)))
    }

    /// The zoom level the camera is framing for at `t` (the Zoom amount setting, or less while
    /// a large popup is framed whole). The renderer centres the view against this.
    func level(at t: Double) -> Double {
        guard !ls.isEmpty else { return 1 }
        let f = max(0, t * Self.hz)
        let k = min(Int(f), ls.count - 1), k1 = min(k + 1, ls.count - 1)
        return Double(ls[k] + (ls[k1] - ls[k]) * Float(f - Double(k)))
    }

    /// 0...1 – how much a Focus region (rather than auto-zoom) is steering the camera at `t`.
    func manual(at t: Double) -> Double {
        guard !ms.isEmpty else { return 0 }
        let k = min(max(Int(t * Self.hz), 0), ms.count - 1)
        return Double(ms[k])
    }

    /// 0...1 – how "pressed" the mouse is (for the cursor squish animation).
    func press(at t: Double) -> Double {
        var best = 0.0
        for c in clicks {
            if c.t - 0.06 > t { break }
            let up = c.upT ?? (c.t + 0.12)
            guard t <= up + 0.1 else { continue }
            let v = min((t - (c.t - 0.06)) / 0.06, (up + 0.1 - t) / 0.1, 1)
            best = max(best, v)
        }
        return best
    }

    func shape(at t: Double) -> Int {
        guard !samples.isEmpty else { return -1 }
        if samples[0].t > t { return samples[0].c }
        var lo = 0, hi = samples.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if samples[mid].t <= t { lo = mid } else { hi = mid - 1 }
        }
        return samples[lo].c
    }

    // MARK: - Building

    /// Linear interpolation of the recorded samples.
    static func rawPosition(_ s: [CursorSample], at t: Double) -> CGPoint {
        guard let first = s.first else { return CGPoint(x: 0.5, y: 0.5) }
        if t <= first.t { return CGPoint(x: first.x, y: first.y) }
        var lo = 0, hi = s.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if s[mid].t <= t { lo = mid } else { hi = mid - 1 }
        }
        guard lo + 1 < s.count else { return CGPoint(x: s[lo].x, y: s[lo].y) }
        let a = s[lo], b = s[lo + 1]
        let u = (t - a.t) / max(b.t - a.t, 1e-6)
        return CGPoint(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u)
    }

    /// Critically-damped spring over the raw path; stiffens before clicks/releases so it lands on target.
    private static func springPath(_ raw: [CGPoint], clicks: [ClickEvent], smoothing: Double) -> [CGPoint] {
        let s = min(max(smoothing, 0), 1)
        guard s > 0.001 else { return raw }
        let events = (clicks.map(\.t) + clicks.compactMap(\.upT)).sorted()
        let base = 38.0 * (1 - s) + 6.0 * s
        var px = Double(raw[0].x), py = Double(raw[0].y), vx = 0.0, vy = 0.0
        var ei = 0
        var out = [raw[0]]
        out.reserveCapacity(raw.count)
        for k in 1..<raw.count {
            let t = Double(k) / hz
            while ei < events.count && events[ei] < t { ei += 1 }
            var omega = base
            if ei < events.count {
                let ahead = events[ei] - t
                if ahead < 0.3 { omega *= 1 + 3 * (1 - ahead / 0.3) }
            }
            spring(&px, &vx, target: Double(raw[k].x), omega: omega, dt: 1 / hz)
            spring(&py, &vy, target: Double(raw[k].y), omega: omega, dt: 1 / hz)
            out.append(CGPoint(x: px, y: py))
        }
        return out
    }

    /// Samples the planned moves on the 240 Hz grid; holds still between moves.
    private static func render(moves: [ArcPlanner.Move], raw: [CGPoint], smooth: [CGPoint], count n: Int) -> [CGPoint] {
        guard let first = moves.first else { return raw }
        var out: [CGPoint] = []
        out.reserveCapacity(n)
        var mi = 0
        var resting = first.from
        for k in 0..<n {
            let t = Double(k) / hz
            while mi < moves.count && t > moves[mi].end {
                resting = moves[mi].to
                mi += 1
            }
            guard mi < moves.count, t >= moves[mi].start else {
                out.append(resting)
                continue
            }
            let m = moves[mi]
            switch m.kind {
            case .drag:
                // Follow the real (smoothed) path, blended so it starts and ends exactly on the anchors.
                let u = (t - m.start) / max(m.end - m.start, 1e-6)
                let p = smooth[k]
                let w0 = smoothstep(1 - u / 0.15), w1 = smoothstep((u - 0.85) / 0.15)
                out.append(CGPoint(x: p.x + (m.from.x - p.x) * w0 + (m.to.x - p.x) * w1,
                                   y: p.y + (m.from.y - p.y) * w0 + (m.to.y - p.y) * w1))
            case .arc(let control):
                let u = minimumJerk((t - m.start) / max(m.end - m.start, 1e-6))
                let a = 1 - u
                out.append(CGPoint(x: a * a * m.from.x + 2 * a * u * control.x + u * u * m.to.x,
                                   y: a * a * m.from.y + 2 * a * u * control.y + u * u * m.to.y))
            }
        }
        return out
    }

    // MARK: Math

    private func lookup(_ a: [Float], _ b: [Float], _ t: Double) -> CGPoint {
        guard !a.isEmpty else { return CGPoint(x: 0.5, y: 0.5) }
        let f = max(0, t * Self.hz)
        let k = min(Int(f), a.count - 1)
        let k1 = min(k + 1, a.count - 1)
        let u = Float(f - Double(k))
        return CGPoint(x: CGFloat(a[k] + (a[k1] - a[k]) * u), y: CGFloat(b[k] + (b[k1] - b[k]) * u))
    }

    /// Exact critically-damped spring step (unconditionally stable).
    @inline(__always)
    static func spring(_ x: inout Double, _ v: inout Double, target: Double, omega: Double, dt: Double) {
        let x0 = x - target
        let e = exp(-omega * dt)
        let tmp = (v + omega * x0) * dt
        x = target + (x0 + tmp) * e
        v = (v - omega * tmp) * e
    }

    /// Minimum-jerk profile: the bell-shaped speed curve of natural hand movements.
    static func minimumJerk(_ x: Double) -> Double {
        let u = min(max(x, 0), 1)
        return u * u * u * (10 + u * (-15 + 6 * u))
    }

    static func smoothstep(_ x: Double) -> Double {
        let u = min(max(x, 0), 1)
        return u * u * (3 - 2 * u)
    }

}

// MARK: - Arc planning

/// Splits the recorded mouse path into rests (stops and clicks) and the moves between them,
/// and turns each move into a single smooth arc.
struct ArcPlanner {
    struct Move {
        enum Kind { case arc(control: CGPoint), drag }
        var start: Double
        var end: Double
        var from: CGPoint
        var to: CGPoint
        var kind: Kind
    }

    private struct Anchor {
        var t0: Double
        var t1: Double
        var p: CGPoint
        var isClick = false
    }

    let samples: [CursorSample]
    let clicks: [ClickEvent]
    let size: CGSize
    let curve: Double

    /// Tunables (seconds / points).
    private let restTolerance = 4.0       // movement within this radius counts as resting (hand jitter)
    private let minRest = 1.0             // how long the mouse must stay put to count as a stop
    private let minMoveDuration = 0.28    // quick flicks are stretched to at least this long

    func plan() -> [Move] {
        guard samples.count >= 2 else { return [] }
        let anchors = buildAnchors()
        guard anchors.count >= 2 else { return [] }

        var moves: [Move] = []
        for i in 0..<(anchors.count - 1) {
            let a = anchors[i], b = anchors[i + 1]
            var start = a.t1, end = b.t0
            guard end > start || a.p != b.p else { continue }
            if distance(a.p, b.p) < 1.5 { continue }   // effectively no move
            // Stretch very quick moves into the preceding rest so they still read as a glide.
            if end - start < minMoveDuration {
                start = max(a.t0, end - minMoveDuration)
                if let last = moves.last { start = max(start, last.end) }
            }
            if end <= start { end = start + 1 / CursorTimeline.hz }

            if isDrag(from: a.t1, to: b.t0) {
                moves.append(Move(start: start, end: end, from: a.p, to: b.p, kind: .drag))
            } else {
                moves.append(Move(start: start, end: end, from: a.p, to: b.p,
                                  kind: .arc(control: controlPoint(from: a.p, to: b.p, between: a.t1, and: b.t0))))
            }
        }
        return moves
    }

    // MARK: Anchors

    /// The points the cursor glides between: only clicks (and their releases, so drags land
    /// right) and places the cursor dwelt for at least `minRest`, plus the recording's start
    /// and end. Everything the hand did in between is replaced by one arc.
    private func buildAnchors() -> [Anchor] {
        var anchors: [Anchor] = []

        // 1. Dwells: the cursor stays within a small radius for at least `minRest`.
        var i = 0
        while i < samples.count {
            var j = i
            while j + 1 < samples.count && distance(pt(samples[j + 1]), pt(samples[i])) < restTolerance { j += 1 }
            if samples[j].t - samples[i].t >= minRest {
                anchors.append(Anchor(t0: samples[i].t, t1: samples[j].t, p: pt(samples[i])))
                i = j + 1
            } else {
                i += 1
            }
        }

        // 2. Start and end of the recording.
        let first = samples[0], last = samples[samples.count - 1]
        if anchors.first.map({ $0.t0 > first.t + 0.001 }) ?? true {
            anchors.insert(Anchor(t0: first.t, t1: first.t, p: pt(first)), at: 0)
        }
        if anchors.last.map({ $0.t1 < last.t - 0.001 }) ?? true {
            anchors.append(Anchor(t0: last.t, t1: last.t, p: pt(last)))
        }

        // 3. Clicks (and releases): the cursor must land exactly where the click happened.
        for c in clicks {
            addPinned(&anchors, t: c.t, p: CGPoint(x: c.x, y: c.y), click: true)
            if let up = c.upT {
                addPinned(&anchors, t: up, p: CursorTimeline.rawPosition(samples, at: up), click: false)
            }
        }

        return anchors
    }

    private func addPinned(_ anchors: inout [Anchor], t: Double, p: CGPoint, click: Bool) {
        if let i = anchors.firstIndex(where: { t >= $0.t0 - 0.03 && t <= $0.t1 + 0.03 }) {
            if click || !anchors[i].isClick { anchors[i].p = p }
            anchors[i].isClick = anchors[i].isClick || click
            anchors[i].t0 = min(anchors[i].t0, t)
            anchors[i].t1 = max(anchors[i].t1, t)
        } else {
            let idx = anchors.firstIndex { $0.t0 > t } ?? anchors.count
            anchors.insert(Anchor(t0: t, t1: t, p: p, isClick: click), at: idx)
        }
    }

    private func isDrag(from t0: Double, to t1: Double) -> Bool {
        clicks.contains { c in c.t <= t0 + 0.02 && (c.upT ?? .infinity) >= t1 - 0.02 }
    }

    // MARK: Geometry

    /// Quadratic Bézier control point: bows the path to the side the hand actually curved
    /// (or upward if it moved in a straight line).
    private func controlPoint(from a: CGPoint, to b: CGPoint, between t0: Double, and t1: Double) -> CGPoint {
        let ax = a.x * size.width, ay = a.y * size.height
        let bx = b.x * size.width, by = b.y * size.height
        let dx = bx - ax, dy = by - ay
        let len = hypot(dx, dy)
        let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        guard len > 8, curve > 0.001 else { return mid }
        var nx = -dy / len, ny = dx / len   // unit normal (points)

        // Which side did the real path bend to?
        var dev = 0.0, count = 0.0
        for s in samples where s.t > t0 && s.t < t1 {
            dev += Double((s.x * size.width - ax) * nx + (s.y * size.height - ay) * ny)
            count += 1
        }
        let meanDev = count > 0 ? dev / count : 0
        if abs(meanDev) > 2 {
            if meanDev < 0 { nx = -nx; ny = -ny }
        } else if ny > 0 {
            nx = -nx; ny = -ny            // default: bow upward on screen
        }
        let offset = min(len * (0.08 + 0.32 * curve), 160)
        return CGPoint(x: mid.x + nx * offset / size.width, y: mid.y + ny * offset / size.height)
    }

    private func pt(_ s: CursorSample) -> CGPoint { CGPoint(x: s.x, y: s.y) }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> Double {
        hypot((a.x - b.x) * size.width, (a.y - b.y) * size.height)
    }
}

// MARK: - Auto-zoom camera

/// Plans the auto-zoom like a camera operator: zoom in once ahead of a burst of clicks,
/// hold steady, pan only when the next click (or the cursor) would leave the comfortable
/// middle of the frame, then zoom out once. Every move uses the minimum-jerk ease.
struct ZoomCamera {
    /// A camera move. `follow` pans track the cursor (aimed slightly ahead) for the whole span,
    /// used for drags that are too big to frame in one shot.
    struct Pan {
        var start: Double; var end: Double; var from: CGPoint; var to: CGPoint; var follow = false
        /// Zoom level before and after (they differ when framing a popup, or leaving one).
        var fromLevel: Double; var toLevel: Double
    }
    struct Shot {
        var zoomInStart: Double, zoomInEnd: Double, zoomOutStart: Double, zoomOutEnd: Double
        var focus: CGPoint
        var level: Double
        var pans: [Pan]
    }

    private(set) var shots: [Shot] = []
    let level: Double
    private let path: [CGPoint]
    private let half: Double
    private let followLead = 0.3          // follow pans aim this far ahead of the cursor

    private let clusterGap = 3.0       // clicks closer than this share one zoom
    private let zoomIn: Double         // seconds
    private let zoomOut: Double
    let easing: ZoomEasing
    private let lead = 0.5             // fully zoomed this long before the first click
    private let hold = 1.6             // stay zoomed after the last click
    private let minZoomedOut = 4.0     // only zoom out between shots if it can stay out this long
    private let anticipate = 0.35      // pans to a click finish at least this long before it
    private let panDuration: Double

    init(clicks: [ClickEvent], path: [CGPoint], level: Double, easing: ZoomEasing = .smooth, duration: Double = 0.9,
         typing: [Double] = [], popups: [Popup] = []) {
        self.level = level
        self.path = path
        self.half = 0.5 / level
        self.easing = easing
        let d = min(max(duration, 0.3), 3)
        zoomIn = d
        zoomOut = d * 1.1
        panDuration = d * 0.95
        // Clicks outside the recorded content (menu bar, another window) aren't framed.
        let downs = clicks.filter { $0.button == 0 && $0.x > -0.02 && $0.x < 1.02 && $0.y > -0.02 && $0.y < 1.02 }
        guard !downs.isEmpty else { return }

        // 1. Group clicks into bursts.
        var groups: [[ClickEvent]] = [[downs[0]]]
        for c in downs.dropFirst() {
            if c.t - groups[groups.count - 1].last!.t <= clusterGap { groups[groups.count - 1].append(c) }
            else { groups.append([c]) }
        }

        // 2. One shot per burst. Bursts merge (the camera stays in and pans across) unless it
        //    could stay fully zoomed out for a while: a quick out-and-back-in reads as indecision.
        var raw: [(start: Double, end: Double, clicks: [ClickEvent])] = []
        for g in groups {
            let inEnd = max(g[0].t - lead, zoomIn)
            let start = inEnd - zoomIn
            let end = max(g.last!.t, g.last!.upT ?? g.last!.t) + hold
            if let last = raw.last, start < last.end + zoomOut + minZoomedOut {
                raw[raw.count - 1].end = max(last.end, end)
                raw[raw.count - 1].clicks += g
            } else {
                raw.append((start, end, g))
            }
        }

        // A popup that opens during a shot keeps the camera in until it closes (people read
        // and type in dialogs without clicking); shots that then meet are merged.
        for i in raw.indices {
            for p in popups where p.start >= raw[i].start && p.start <= raw[i].end {
                raw[i].end = max(raw[i].end, p.end + 0.4)
            }
        }
        var merged: [(start: Double, end: Double, clicks: [ClickEvent])] = []
        for r in raw {
            if let last = merged.last, r.start < last.end + zoomOut + minZoomedOut {
                merged[merged.count - 1].end = max(last.end, r.end)
                merged[merged.count - 1].clicks += r.clicks
            } else {
                merged.append(r)
            }
        }
        raw = merged

        let half = 0.5 / level                 // visible half-extent (normalised content)
        let safe = half * 0.62                 // keep the wandering cursor inside this box
        let centred = half * 0.2               // clicks closer than this to the centre need no pan
        func clamp(_ p: CGPoint, _ L: Double? = nil) -> CGPoint {
            let half = 0.5 / (L ?? level)
            guard half < 0.5 else { return CGPoint(x: 0.5, y: 0.5) }
            return CGPoint(x: min(max(p.x, half), 1 - half), y: min(max(p.y, half), 1 - half))
        }

        // Popups are framed whole and centred: the zoom eases off for ones too big to fit.
        func popupLevel(_ p: Popup) -> Double { min(level, max(1.0001, 1 / (max(p.rect.w, p.rect.h) * 1.18))) }
        func popupFocus(_ p: Popup) -> CGPoint {
            clamp(CGPoint(x: p.rect.x + p.rect.w / 2, y: p.rect.y + p.rect.h / 2), popupLevel(p))
        }
        func inPopup(_ p: Popup, _ q: CGPoint) -> Bool {
            q.x >= p.rect.x - 0.02 && q.x <= p.rect.x + p.rect.w + 0.02 && q.y >= p.rect.y - 0.02 && q.y <= p.rect.y + p.rect.h + 0.02
        }

        func pathAt(_ t: Double) -> CGPoint {
            let k = min(max(Int(t * CursorTimeline.hz), 0), path.count - 1)
            return path[k]
        }

        /// Where the action is around click `i`: the centre of it and the clicks that quickly
        /// follow nearby (a double-click, a few taps in one area), so they're framed as one.
        func actionCentre(_ list: [ClickEvent], from i: Int) -> CGPoint {
            let c = list[i]
            var x = c.x, y = c.y, n = 1.0
            var j = i + 1
            while j < list.count, list[j].t - list[j - 1].t < 1.5,
                  hypot(list[j].x - c.x, list[j].y - c.y) < half * 0.6 {
                x += list[j].x; y += list[j].y; n += 1
                j += 1
            }
            return clamp(CGPoint(x: x / n, y: y / n))
        }

        var handledPopups = Set<Int>()
        for r in raw {
            var focus = actionCentre(r.clicks, from: 0)
            var lvl = level
            var popup: Popup?
            // The shot opens on a click inside a popup that's already up: frame the popup.
            let first = r.clicks[0]
            if let i = popups.indices.first(where: { popups[$0].start <= first.t && popups[$0].end > first.t
                                                     && inPopup(popups[$0], CGPoint(x: first.x, y: first.y)) }) {
                popup = popups[i]
                handledPopups.insert(i)
                focus = popupFocus(popups[i])
                lvl = popupLevel(popups[i])
            }
            let initial = focus, initialLevel = lvl
            var pans: [Pan] = []
            var busyUntil = r.start + zoomIn
            let step = 1.0 / 30

            // Plan with look-ahead (the whole recording is known): pans start *before* the
            // action reaches the edge of the frame, aimed at where it's heading.
            var drags = r.clicks.compactMap { c -> (start: Double, end: Double)? in
                guard let up = c.upT, up - c.t > 0.25 else { return nil }
                return (c.t, up)
            }
            let laterClicks = Array(r.clicks.dropFirst().filter { c in !drags.contains { $0.start == c.t } })
            var ci = laterClicks.startIndex
            func isOutside(_ p: CGPoint) -> Bool { abs(p.x - focus.x) > safe || abs(p.y - focus.y) > safe }
            /// Longer pans take a little longer, so big moves glide instead of whipping.
            func panTime(to target: CGPoint) -> Double {
                let frames = hypot(target.x - focus.x, target.y - focus.y) / (2 * half)
                return panDuration * min(1.6, max(0.8, 0.75 + 0.45 * frames))
            }
            /// When the cursor gets to (near) a click's spot: the camera aims to arrive with it.
            func arrival(of c: ClickEvent) -> Double {
                let cp = CGPoint(x: c.x, y: c.y)
                var u = c.t
                while u > c.t - 3, hypot(pathAt(u - step).x - cp.x, pathAt(u - step).y - cp.y) < safe * 0.5 { u -= step }
                return u
            }
            func addPan(_ start: Double, _ end: Double, to target: CGPoint, follow: Bool = false, level L: Double? = nil) {
                let L = L ?? level
                pans.append(Pan(start: start, end: end, from: focus, to: target, follow: follow, fromLevel: lvl, toLevel: L))
                focus = target
                lvl = L
                busyUntil = end
            }
            /// Clicks inside the popup being framed need no camera move.
            func framed(_ c: ClickEvent) -> Bool { popup.map { inPopup($0, CGPoint(x: c.x, y: c.y)) } ?? false }

            var t = r.start + zoomIn * 0.5
            while t < r.end {
                defer { t = max(t + step, busyUntil) }
                guard t >= busyUntil else { continue }

                // 0. Popups: one opens now → glide over and frame it whole, centred. When it
                //    closes the framing stays put; the next move (to the next click, or after the
                //    cursor) returns to the normal zoom level as part of the same glide, rather
                //    than zooming in on where the popup was.
                if let p = popup, t >= p.end { popup = nil }
                // (Popups open a moment after the click that asks for them; the camera sets off with
                //  the click.)
                if let i = popups.indices.first(where: { !handledPopups.contains($0) && popups[$0].start <= t + 0.35
                                                         && popups[$0].end > t + 0.5 }) {
                    handledPopups.insert(i)
                    let p = popups[i]
                    popup = p
                    let target = popupFocus(p), L = popupLevel(p)
                    if hypot(target.x - focus.x, target.y - focus.y) > half * 0.05 || abs(L - lvl) > 0.01 {
                        addPan(t, t + panTime(to: target), to: target, level: L)
                    }
                    continue
                }

                // 1. A drag (e.g. selecting text) is about to start: frame all of it, or follow it.
                if let di = drags.firstIndex(where: { $0.start <= t + 0.3 }) {
                    let d = drags.remove(at: di)
                    if let p = popup, inPopup(p, pathAt(d.start)), inPopup(p, pathAt(d.end)) { continue }
                    var minX = 1.0, minY = 1.0, maxX = 0.0, maxY = 0.0
                    var u = d.start
                    while u <= d.end {
                        let p = pathAt(u)
                        minX = min(minX, p.x); maxX = max(maxX, p.x); minY = min(minY, p.y); maxY = max(maxY, p.y)
                        u += step
                    }
                    let begin = max(busyUntil, d.start - 0.25)
                    if maxX - minX <= 2 * safe && maxY - minY <= 2 * safe {
                        let target = clamp(CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2))
                        if hypot(target.x - focus.x, target.y - focus.y) > half * 0.08 {
                            addPan(begin, begin + panDuration * 0.8, to: target)
                        }
                    } else {
                        addPan(begin, d.end, to: clamp(pathAt(d.end + followLead)), follow: true)
                    }
                    continue
                }

                // 2. A click is coming up away from the centre: bring it to the middle of the frame,
                //    arriving with the cursor and settled before the click.
                while ci < laterClicks.endIndex && (laterClicks[ci].t < t || framed(laterClicks[ci])) {
                    ci = laterClicks.index(after: ci)
                }
                if ci < laterClicks.endIndex {
                    let c = laterClicks[ci]
                    let target = actionCentre(laterClicks, from: ci)
                    let dur = panTime(to: target)
                    let end = max(min(c.t - anticipate, arrival(of: c) + 0.15), t + 0.4)
                    let offCentre = max(abs(target.x - focus.x), abs(target.y - focus.y)) > centred
                    if offCentre && end - dur <= t + step {
                        addPan(t, max(end, t + dur * 0.6), to: target)
                        continue
                    }
                }
                // A click is coming soon anyway: don't chase the cursor in the meantime.
                if ci < laterClicks.endIndex && laterClicks[ci].t - t < 4 { continue }

                // 3. The cursor will leave the comfortable area soon: move now, toward where it's heading.
                //    (Not while typing: the mouse usually sits idle somewhere else then.)
                let typingNow = typing.contains { abs($0 - t) < 1.2 }
                if popup != nil { continue }   // the popup is the action; the cursor is in or near it
                // Judged against the current framing (wider after a big popup), and only for a
                // cursor that's on the move: one resting where it was left isn't the action.
                let ahead = pathAt(t + panDuration * 0.6), soon = pathAt(t + 1)
                let roomy = 0.5 / lvl * 0.62
                let moving = hypot(soon.x - pathAt(t).x, soon.y - pathAt(t).y) > 0.02
                if !typingNow && moving && (abs(ahead.x - focus.x) > roomy || abs(ahead.y - focus.y) > roomy) {
                    // Aim at where the cursor spends the next moment, not where it passes through.
                    var x = 0.0, y = 0.0
                    for k in 0..<10 {
                        let q = pathAt(t + 0.5 + Double(k) * 0.1)
                        x += q.x; y += q.y
                    }
                    let target = clamp(CGPoint(x: x / 10, y: y / 10))
                    if max(abs(target.x - focus.x), abs(target.y - focus.y)) > centred {
                        addPan(t, t + panTime(to: target), to: target)
                    }
                }
            }
            if ProcessInfo.processInfo.environment["SCREENCAST_ZOOM_DEBUG"] != nil {
                print(String(format: "shot %.2f–%.2f focus %.2f,%.2f level %.2f", r.start, max(r.end, busyUntil), initial.x, initial.y, initialLevel))
                for p in pans {
                    print(String(format: "  pan %.2f–%.2f → %.2f,%.2f level %.2f%@", p.start, p.end, p.to.x, p.to.y, p.toLevel, p.follow ? " follow" : ""))
                }
            }
            shots.append(Shot(zoomInStart: r.start, zoomInEnd: r.start + zoomIn,
                              zoomOutStart: max(r.end, busyUntil), zoomOutEnd: max(r.end, busyUntil) + zoomOut,
                              focus: initial, level: initialLevel, pans: pans))
        }
    }

    /// Where a follow pan points: the cursor a little ahead in time, averaged to avoid jitter.
    private func followTarget(at t: Double) -> CGPoint {
        var x = 0.0, y = 0.0
        for k in -3...3 {
            let p = pathAt(t + followLead + Double(k) * 0.05)
            x += p.x; y += p.y
        }
        return clamp(CGPoint(x: x / 7, y: y / 7))
    }

    private func pathAt(_ t: Double) -> CGPoint {
        let k = min(max(Int(t * CursorTimeline.hz), 0), path.count - 1)
        return path[k]
    }

    private func clamp(_ p: CGPoint) -> CGPoint {
        guard half < 0.5 else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: min(max(p.x, half), 1 - half), y: min(max(p.y, half), 1 - half))
    }

    func state(at t: Double) -> (zoom: Double, focus: CGPoint, level: Double) {
        guard let i = shots.lastIndex(where: { $0.zoomInStart <= t }) else {
            return (1, shots.first?.focus ?? CGPoint(x: 0.5, y: 0.5), shots.first?.level ?? level)
        }
        let s = shots[i]
        let ease = easing.apply
        var amount: Double
        if t < s.zoomInEnd { amount = ease((t - s.zoomInStart) / (s.zoomInEnd - s.zoomInStart)) }
        else if t < s.zoomOutStart { amount = 1 }
        else { amount = 1 - ease((t - s.zoomOutStart) / (s.zoomOutEnd - s.zoomOutStart)) }

        var focus = s.focus
        var lvl = s.level
        for p in s.pans {
            if t >= p.end { focus = p.to; lvl = p.toLevel; continue }
            if t > p.start {
                lvl = p.fromLevel + (p.toLevel - p.fromLevel) * ease((t - p.start) / (p.end - p.start))
                if p.follow {
                    // Ease from the previous framing onto the cursor (aimed ahead), then track it.
                    let w = ease(min(1, (t - p.start) / 0.35))
                    let target = followTarget(at: t)
                    focus = CGPoint(x: p.from.x + (target.x - p.from.x) * w, y: p.from.y + (target.y - p.from.y) * w)
                } else {
                    let u = ease((t - p.start) / (p.end - p.start))
                    focus = CGPoint(x: p.from.x + (p.to.x - p.from.x) * u, y: p.from.y + (p.to.y - p.from.y) * u)
                }
            }
            break
        }
        return (1 + (lvl - 1) * amount, focus, lvl)
    }
}

/// The manual camera for Focus regions: arrives at each point (zoomed to the Zoom amount) by
/// the region's start, holds it until the end, then zooms out, or, when the next point comes
/// soon after, glides straight across to it instead of zooming out and back in.
struct FocusCamera {
    private struct Stop {
        var arrive: Double     // when the move toward this point begins
        var start: Double, end: Double
        var focus: CGPoint
        var linked: Bool       // glides over from the previous point (no zoom out between)
    }
    private var stops: [Stop] = []
    let level: Double
    private let easing: ZoomEasing
    private let zoomOut: Double

    init(regions: [FocusRegion], level: Double, easing: ZoomEasing, duration: Double) {
        self.level = level
        self.easing = easing
        let d = min(max(duration, 0.3), 3)
        zoomOut = d * 1.1
        let half = 0.5 / level
        for r in regions.filter({ $0.end > $0.start }).sorted(by: { $0.start < $1.start }) {
            // Kept far enough from the edges that the zoomed view stays on the content.
            let p = half < 0.5 ? CGPoint(x: min(max(r.x, half), 1 - half), y: min(max(r.y, half), 1 - half))
                               : CGPoint(x: 0.5, y: 0.5)
            if let prev = stops.last, r.start - prev.end < zoomOut + 1.5 {
                let arrive = max(prev.start, min(prev.end, r.start - d))
                stops.append(Stop(arrive: arrive, start: r.start, end: r.end, focus: p, linked: true))
            } else {
                stops.append(Stop(arrive: max(0, r.start - d), start: r.start, end: r.end, focus: p, linked: false))
            }
        }
    }

    /// How much the manual camera is in charge at `t` (may overshoot 1 with the Overshoot
    /// curve) and where it's pointing; nil when no Focus region is near.
    func state(at t: Double) -> (weight: Double, focus: CGPoint)? {
        guard let i = stops.lastIndex(where: { $0.arrive <= t }) else { return nil }
        let s = stops[i]
        if t < s.start {
            let u = s.start > s.arrive ? easing.apply((t - s.arrive) / (s.start - s.arrive)) : 1
            if s.linked {
                let a = stops[i - 1].focus
                return (1, CGPoint(x: a.x + (s.focus.x - a.x) * u, y: a.y + (s.focus.y - a.y) * u))
            }
            return (u, s.focus)
        }
        if t <= s.end || (i + 1 < stops.count && stops[i + 1].linked) { return (1, s.focus) }
        guard t < s.end + zoomOut else { return nil }
        return (1 - easing.apply((t - s.end) / zoomOut), s.focus)
    }
}
