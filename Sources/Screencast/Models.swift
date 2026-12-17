import Foundation
import CoreGraphics

// MARK: - Recording data (written at capture time)

enum SourceKind: String, Codable {
    case display, window
}

struct RecordingMeta: Codable {
    var version = 1
    var createdAt: Date
    var sourceKind: SourceKind
    var sourceName: String
    var pixelWidth: Int
    var pixelHeight: Int
    /// Source pixels per point.
    var scale: Double
    var duration: Double
    var hasAlpha: Bool
    /// Video format the window was sized for (VideoFormat id), if any.
    var format: String? = nil
    /// A screenshot (`capture.png`) rather than a video recording.
    var still: Bool? = nil
    /// The track played along while recording (Record → Play audio), if any.
    var audioPath: String? = nil
    /// Where the track's 0:00 falls in the recording, in seconds (negative: it was already
    /// playing when the first frame arrived).
    var audioOffset: Double? = nil
    /// Window recordings that include popups capture the window's whole display (only the
    /// app's windows, the rest transparent). This is where the window was in that picture when
    /// recording started (normalised, origin top-left); `InputLog.window` follows it after.
    var window: NormRect? = nil

    var isStill: Bool { still == true }

    /// Size in pixels of what's laid out in the frame: the window itself (popups may spill
    /// out of it), else the whole capture.
    var contentPixelSize: CGSize {
        let full = CGSize(width: pixelWidth, height: pixelHeight)
        guard let w = window else { return full }
        return CGSize(width: max(2, (w.w * full.width).rounded()), height: max(2, (w.h * full.height).rounded()))
    }
}

/// Where the recorded window was at time `t` (normalised to the capture, origin top-left).
struct WindowSample: Codable, Equatable {
    var t: Double
    var rect: NormRect
}

/// Cursor position normalised to the captured content (0...1, origin top-left).
/// `c` is the cursor-shape id (-1 = default arrow).
struct CursorSample: Codable {
    var t: Double
    var x: Double
    var y: Double
    var c: Int
}

struct ClickEvent: Codable {
    var t: Double
    var x: Double
    var y: Double
    /// 0 = left, 1 = right, 2 = other
    var button: Int
    var upT: Double?
}

struct CursorShape: Codable {
    var id: Int
    var file: String
    /// Hotspot in points from the top-left of the image.
    var hotX: Double
    var hotY: Double
    /// Image size in points.
    var width: Double
    var height: Double
}

/// A key press. Typed text is never stored: plain typing is logged only as *when* it happened
/// and where the text caret was (`label` nil); shortcuts (⌘ or ⌃ held, or Esc / F-keys) carry
/// a display label such as "⌘⇧S".
struct KeyEvent: Codable {
    var t: Double
    /// Caret position normalised to the captured content (origin top-left), if the app exposes it.
    var x: Double?
    var y: Double?
    var label: String?
}

struct InputLog: Codable {
    var samples: [CursorSample] = []
    var clicks: [ClickEvent] = []
    var shapes: [CursorShape] = []
    var keys: [KeyEvent] = []
    /// Window recordings with popups: the window's position over time (see `RecordingMeta.window`).
    var window: [WindowSample]? = nil
    /// Window recordings with popups: the app's windows that opened in front of the recorded
    /// one, normalised to the recorded window (so they can reach outside 0...1).
    var popups: [Popup]? = nil

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        samples = try c.decodeIfPresent([CursorSample].self, forKey: .samples) ?? []
        clicks = try c.decodeIfPresent([ClickEvent].self, forKey: .clicks) ?? []
        shapes = try c.decodeIfPresent([CursorShape].self, forKey: .shapes) ?? []
        keys = try c.decodeIfPresent([KeyEvent].self, forKey: .keys) ?? []
        window = try c.decodeIfPresent([WindowSample].self, forKey: .window)
        popups = try c.decodeIfPresent([Popup].self, forKey: .popups)
    }

    /// Where the recorded window was at `t` (interpolated), or nil if it wasn't tracked.
    func windowRect(at t: Double) -> NormRect? {
        guard let w = window, let first = w.first else { return nil }
        guard let i = w.firstIndex(where: { $0.t > t }) else { return w.last!.rect }
        if i == 0 { return first.rect }
        let a = w[i - 1], b = w[i]
        let u = (t - a.t) / max(b.t - a.t, 1e-6)
        func mix(_ x: Double, _ y: Double) -> Double { x + (y - x) * u }
        return NormRect(x: mix(a.rect.x, b.rect.x), y: mix(a.rect.y, b.rect.y),
                        w: mix(a.rect.w, b.rect.w), h: mix(a.rect.h, b.rect.h))
    }

    mutating func shiftTimes(by offset: Double) {
        for i in keys.indices { keys[i].t -= offset }
        for i in samples.indices { samples[i].t -= offset }
        if window != nil { for i in window!.indices { window![i].t -= offset } }
        if popups != nil {
            for i in popups!.indices {
                popups![i].start -= offset
                popups![i].end -= offset
                if popups![i].frames != nil { for k in popups![i].frames!.indices { popups![i].frames![k].t -= offset } }
            }
        }
        for i in clicks.indices {
            clicks[i].t -= offset
            if let u = clicks[i].upT { clicks[i].upT = u - offset }
        }
    }
}

// MARK: - Edit settings (per recording, editable in post)

struct TimeRange: Codable, Hashable {
    var start: Double
    var end: Double
}

/// A rectangle normalised to the captured content (0...1, origin top-left).
struct NormRect: Codable, Hashable {
    var x: Double, y: Double, w: Double, h: Double
    static let `default` = NormRect(x: 0.35, y: 0.4, w: 0.3, h: 0.2)

    /// Kept inside the content and at least 1% across.
    var clamped: NormRect {
        let w = min(max(self.w, 0.01), 1), h = min(max(self.h, 0.01), 1)
        return NormRect(x: min(max(x, 0), 1 - w), y: min(max(y, 0), 1 - h), w: w, h: h)
    }
}

/// Privacy blur: these areas of the recording are blurred between `start` and `end`.
struct BlurRegion: Codable, Hashable {
    var start: Double
    var end: Double
    var rects: [NormRect] = [.default]
}

/// Manual camera ("Focus"): pan and zoom to the point (x, y) by `start` and hold it until `end`.
struct FocusRegion: Codable, Hashable {
    var start: Double
    var end: Double
    var x = 0.5, y = 0.5   // normalised to the captured content (origin top-left)
}

/// A painted highlight: a brush loop around the oval the user drew (`rect`, normalised to
/// the content), painted on from `start` and wiped off by `end`. A new highlight has no oval
/// (nothing shows) until one is drawn.
struct Highlight: Codable, Hashable {
    var start: Double
    var end: Double
    var rect: NormRect? = nil
    /// Each loop's own hand-drawn wobble.
    var seed = Int.random(in: 0..<10_000)
}

/// A two-colour background gradient the user made. Saved ones live in the gradient library
/// (shared by all recordings); a project keeps its own copy of the one it uses.
struct CustomGradient: Codable, Hashable, Identifiable {
    var id = UUID()
    var name: String
    var a: RGBA     // top left
    var b: RGBA     // bottom right
}

struct RGBA: Codable, Hashable {
    var r: Double, g: Double, b: Double, a: Double = 1
}

enum BackgroundKind: String, Codable {
    case gradient, solid, image
}

enum AspectPreset: String, Codable, CaseIterable, Identifiable {
    case auto = "Auto", wide = "16:9", standard = "4:3", square = "1:1", vertical = "9:16"
    var id: String { rawValue }
}

enum ExportCodec: String, Codable, CaseIterable, Identifiable {
    case h264 = "H.264", hevc = "HEVC", prores = "ProRes"
    var id: String { rawValue }
    var fileExtension: String { self == .prores ? "mov" : "mp4" }
}

/// One-click export targets. Each adjusts a copy of the settings for that export only.
enum ExportPreset: String, CaseIterable, Identifiable {
    case current, youtube4K, square, vertical, share, prores, gif
    var id: String { rawValue }

    var title: String {
        switch self {
        case .current: "Export with Output Settings…"
        case .youtube4K: "4K for YouTube"
        case .square: "Square 1:1 (social feeds)"
        case .vertical: "Vertical 9:16 (Shorts, Reels, TikTok)"
        case .share: "Compact 720p (sharing, chat, email)"
        case .prores: "ProRes 422 HQ (editing master)"
        case .gif: "Animated GIF"
        }
    }

    var isGIF: Bool { self == .gif }
    var fileExtension: String { self == .gif ? "gif" : self == .prores ? "mov" : "mp4" }

    /// Bits per pixel per frame for H.264/HEVC (ProRes and GIF ignore it).
    var bitsPerPixel: Double { self == .share ? 0.045 : 0 }

    func apply(to s: EditSettings) -> EditSettings {
        var s = s
        switch self {
        case .current: break
        case .youtube4K: s.resolution = 2160; s.codec = .hevc
        case .square: s.aspect = .square; s.resolution = 1080; s.codec = .h264
        case .vertical: s.aspect = .vertical; s.resolution = 1080; s.codec = .h264
        case .share: s.resolution = 720; s.codec = .h264
        case .prores: s.codec = .prores
        case .gif: s.resolution = min(s.resolution, 540); s.codec = .h264
        }
        return s
    }

    var suffix: String {
        switch self {
        case .current, .prores, .gif: ""
        case .youtube4K: " 4K"
        case .square: " Square"
        case .vertical: " Vertical"
        case .share: " 720p"
        }
    }
}

struct EditSettings: Codable, Equatable {
    // Background
    var backgroundKind: BackgroundKind = .gradient
    var gradientIndex = 0
    var customGradient: CustomGradient? = nil   // a saved gradient (overrides gradientIndex)
    var solidColor = RGBA(r: 0.12, g: 0.12, b: 0.14)
    var imagePath: String? = nil
    var backgroundBlur = 0.0

    // Frame
    var padding = 0.08          // fraction of the canvas' short side
    var cornerRadius = 16.0     // pixels at 1080p
    var shadow = 0.6            // 0...1
    var popupShadow = 0.6       // 0...1, recordings that include popups
    var aspect: AspectPreset = .wide
    var threeD = false
    var turn = 18.0             // degrees about the vertical axis
    var tilt = 8.0              // degrees about the horizontal axis
    var threeDMotion = 0.6      // 0 = fixed pose, 1 = strongly reactive
    var introFlat = true        // 3D starts straight-on and eases in once something happens
    var flatRegions: [TimeRange] = []   // "No 3D": the scene eases to straight-on inside these

    // Motion blur
    var motionBlur = 0.5        // shutter = 2 × this, in frames (0 = off)
    var blurCursor = true
    var blurCamera = true       // pans, zooms and 3D movement

    // Cursor
    var showCursor = true
    var cursorSize = 1.5
    var cursorMotion: CursorMotion = .arcs
    var arcCurve = 0.5          // 0 = straight, 1 = strongly curved
    var smoothing = 0.55        // spring amount for Smooth mode and drags
    var showClicks = true
    var cursorStyle: CursorStyle = .system
    var clickEffect: ClickEffect = .ripple
    var clickSize = 1.0
    var clickColor = RGBA(r: 0.25, g: 0.55, b: 1.0)
    var pressEffect = true
    var hideCursorOutside = true

    // Keystrokes (recorded with keyboard capture on)
    var showKeys = true
    var keySize = 1.0

    // Zoom
    var autoZoom = false
    var zoomLevel = 1.8
    var zoomEasing: ZoomEasing = .smooth
    var zoomDuration = 0.9      // seconds per camera move
    var noZoomRegions: [TimeRange] = []   // auto-zoom eases out and ignores clicks inside these
    var blurRegions: [BlurRegion] = []   // privacy blur boxes, each for a span of time
    var focusRegions: [FocusRegion] = [] // manual camera: pan and zoom to a chosen point for a span
    var highlights: [Highlight] = []     // brush loops painted around things, each for a span
    var highlightColor = RGBA(r: 1, g: 0.23, b: 0.2)
    var highlightSize = 1.0              // brush thickness
    var zoomOnTyping = true     // typing bursts zoom in on the text caret (needs keyboard capture)

    // Timing / output
    var trimStart = 0.0
    var trimEnd: Double? = nil
    var resolution = 1080       // short side in pixels
    var smoothMotion = false    // play from the frame-interpolated copy (fills frames apps skipped)
    var sharpUpscale = true     // Lanczos + sharpening when the recording is shown larger than captured
    var codec: ExportCodec = .h264

    // Audio: plays along in the editor and (with exportAudio) goes into movie exports
    var playAudio = false
    var audioPath: String? = nil
    var exportAudio = true      // movie exports carry the track too (when Play audio is on)
}

extension EditSettings {
    /// The blur regions' time spans, for the shared timeline-lane editing. Setting keeps each
    /// region's boxes: spans are matched to regions by index when the count is unchanged
    /// (moves, resizes), otherwise by exact time (adds, removes; new spans get one default box).
    var blurRanges: [TimeRange] {
        get { blurRegions.map { TimeRange(start: $0.start, end: $0.end) } }
        set {
            if newValue.count == blurRegions.count {
                for i in newValue.indices { blurRegions[i].start = newValue[i].start; blurRegions[i].end = newValue[i].end }
                return
            }
            var pool = blurRegions
            blurRegions = newValue.map { r in
                if let i = pool.firstIndex(where: { $0.start == r.start && $0.end == r.end }) { return pool.remove(at: i) }
                return BlurRegion(start: r.start, end: r.end)
            }
        }
    }

    /// The focus regions' time spans, for the shared timeline-lane editing (matched to regions
    /// like `blurRanges`; new spans start at the centre of the recording).
    var focusRanges: [TimeRange] {
        get { focusRegions.map { TimeRange(start: $0.start, end: $0.end) } }
        set {
            if newValue.count == focusRegions.count {
                for i in newValue.indices { focusRegions[i].start = newValue[i].start; focusRegions[i].end = newValue[i].end }
                return
            }
            var pool = focusRegions
            focusRegions = newValue.map { r in
                if let i = pool.firstIndex(where: { $0.start == r.start && $0.end == r.end }) { return pool.remove(at: i) }
                return FocusRegion(start: r.start, end: r.end)
            }
        }
    }

    /// The highlights' time spans, for the shared timeline-lane editing (matched like `blurRanges`).
    var highlightRanges: [TimeRange] {
        get { highlights.map { TimeRange(start: $0.start, end: $0.end) } }
        set {
            if newValue.count == highlights.count {
                for i in newValue.indices { highlights[i].start = newValue[i].start; highlights[i].end = newValue[i].end }
                return
            }
            var pool = highlights
            highlights = newValue.map { r in
                if let i = pool.firstIndex(where: { $0.start == r.start && $0.end == r.end }) { return pool.remove(at: i) }
                return Highlight(start: r.start, end: r.end)
            }
        }
    }

    /// Starting settings for a recording: displays get slightly tighter framing, and a
    /// window sized for a video format opens (and resets) to that format.
    static func defaults(for meta: RecordingMeta?) -> EditSettings {
        var s = EditSettings()
        if meta?.sourceKind == .display {
            s.padding = 0.06
            s.cornerRadius = 12
        }
        if let f = VideoFormat.find(meta?.format) {
            s.aspect = f.aspect
            s.resolution = f.resolution
        }
        // The track played while recording plays along in the editor.
        if let path = meta?.audioPath {
            s.audioPath = path
            s.playAudio = true
        }
        // Screenshots default to a 4K-class still (a format the window was sized for still wins).
        if meta?.isStill == true && meta?.format == nil { s.resolution = 2160 }
        return s
    }

    /// The settings a screenshot renders with: everything time-based is off (no cursor, clicks,
    /// keystrokes, zoom or motion), 3D holds its slider pose, and blur boxes always apply.
    var forStill: EditSettings {
        var s = self
        s.showCursor = false
        s.showClicks = false
        s.showKeys = false
        s.autoZoom = false
        s.motionBlur = 0
        s.threeDMotion = 0
        s.introFlat = false
        s.flatRegions = []
        s.noZoomRegions = []
        s.focusRegions = []
        s.highlights = []
        s.trimStart = 0
        s.trimEnd = nil
        s.smoothMotion = false
        s.blurRegions = s.blurRegions.map { BlurRegion(start: -1, end: .greatestFiniteMagnitude, rects: $0.rects) }
        return s
    }
}

struct GradientPreset {
    let name: String
    let a: RGBA
    let b: RGBA
}

extension GradientPreset {
    /// As an (unsaved) custom gradient, to start a new one from.
    var asCustom: CustomGradient { CustomGradient(name: name, a: a, b: b) }
}

enum Presets {
    static let gradients: [GradientPreset] = [
        .init(name: "Ocean", a: RGBA(r: 0.13, g: 0.35, b: 0.95), b: RGBA(r: 0.42, g: 0.82, b: 0.98)),
        .init(name: "Grape", a: RGBA(r: 0.40, g: 0.22, b: 0.85), b: RGBA(r: 0.93, g: 0.42, b: 0.75)),
        .init(name: "Sunset", a: RGBA(r: 0.98, g: 0.42, b: 0.35), b: RGBA(r: 0.99, g: 0.78, b: 0.42)),
        .init(name: "Mint", a: RGBA(r: 0.12, g: 0.66, b: 0.56), b: RGBA(r: 0.68, g: 0.94, b: 0.70)),
        .init(name: "Peach", a: RGBA(r: 1.00, g: 0.80, b: 0.70), b: RGBA(r: 0.93, g: 0.58, b: 0.76)),
        .init(name: "Midnight", a: RGBA(r: 0.04, g: 0.06, b: 0.18), b: RGBA(r: 0.28, g: 0.16, b: 0.46)),
        .init(name: "Graphite", a: RGBA(r: 0.13, g: 0.14, b: 0.17), b: RGBA(r: 0.36, g: 0.38, b: 0.44)),
        .init(name: "Sand", a: RGBA(r: 0.95, g: 0.91, b: 0.84), b: RGBA(r: 0.80, g: 0.73, b: 0.63)),
    ]
}

// MARK: - Library on disk

/// A recording folder:
///   capture.mov    – raw capture (system cursor hidden)
///   meta.json      – RecordingMeta
///   input.json     – InputLog (cursor path, clicks, cursor shapes)
///   project.json   – EditSettings
///   cursors/*.png  – captured cursor images
///   capture.png    – the image, for screenshots (instead of capture.mov)
struct RecordingFolder: Hashable {
    let url: URL
    var video: URL { url.appendingPathComponent("capture.mov") }
    var image: URL { url.appendingPathComponent("capture.png") }
    var metaURL: URL { url.appendingPathComponent("meta.json") }
    var inputURL: URL { url.appendingPathComponent("input.json") }
    var projectURL: URL { url.appendingPathComponent("project.json") }
    var cursorsDir: URL { url.appendingPathComponent("cursors", isDirectory: true) }
    /// The recording with skipped frames filled in (see `SmoothMotion`), made on demand.
    var smoothVideo: URL { url.appendingPathComponent("smooth.mov") }
    var hasSmoothVideo: Bool { FileManager.default.fileExists(atPath: smoothVideo.path) }

    func loadMeta() -> RecordingMeta? { JSONIO.read(RecordingMeta.self, from: metaURL) }
    func loadInput() -> InputLog { JSONIO.read(InputLog.self, from: inputURL) ?? InputLog() }
    /// Saved settings layered over the current defaults, so projects saved by older
    /// versions (missing newer keys) still load.
    func loadSettings() -> EditSettings? {
        guard let data = try? Data(contentsOf: projectURL),
              let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let defaults = try? JSONEncoder().encode(EditSettings()),
              var merged = try? JSONSerialization.jsonObject(with: defaults) as? [String: Any],
              let _ = Optional(merged.merge(saved) { _, new in new }),
              let mergedData = try? JSONSerialization.data(withJSONObject: merged)
        else { return nil }
        return try? JSONDecoder().decode(EditSettings.self, from: mergedData)
    }
}

enum JSONIO {
    static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(type, from: data)
    }

    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        try e.encode(value).write(to: url, options: .atomic)
    }
}

enum Library {
    static var root: URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first!
        return movies.appendingPathComponent("Screencast", isDirectory: true)
    }

    static func newFolder(prefix: String = "Recording") throws -> RecordingFolder {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let name = prefix + " " + f.string(from: Date())
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let folder = RecordingFolder(url: url)
        try FileManager.default.createDirectory(at: folder.cursorsDir, withIntermediateDirectories: true)
        return folder
    }

    static func list() -> [(RecordingFolder, RecordingMeta)] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return urls.compactMap { url in
            let folder = RecordingFolder(url: url)
            guard let meta = folder.loadMeta() else { return nil }
            return (folder, meta)
        }
        .sorted { $0.1.createdAt > $1.1.createdAt }
    }
}

// MARK: - Video formats (window-size presets → editor defaults)

struct VideoFormat: Identifiable, Hashable {
    let id: String
    let name: String
    let platform: String
    let aspect: AspectPreset
    let resolution: Int

    var outputSize: CGSize { Layout.outputSize(aspect: aspect, contentRatio: 16.0 / 9.0, resolution: resolution) }
    var pixelLabel: String { "\(Int(outputSize.width))×\(Int(outputSize.height))" }

    static let all: [VideoFormat] = [
        .init(id: "yt1080", name: "1080p", platform: "YouTube", aspect: .wide, resolution: 1080),
        .init(id: "yt1440", name: "1440p", platform: "YouTube", aspect: .wide, resolution: 1440),
        .init(id: "yt2160", name: "4K", platform: "YouTube", aspect: .wide, resolution: 2160),
        .init(id: "shorts", name: "Shorts", platform: "YouTube", aspect: .vertical, resolution: 1080),
        .init(id: "square", name: "Square", platform: "Social", aspect: .square, resolution: 1080),
    ]

    static func find(_ id: String?) -> VideoFormat? { all.first { $0.id == id } }
}

// MARK: - Output layout

enum Layout {
    static func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }

    static func outputSize(meta: RecordingMeta, settings: EditSettings) -> CGSize {
        outputSize(aspect: settings.aspect, contentRatio: Double(meta.contentPixelSize.width) / Double(max(meta.contentPixelSize.height, 1)),
                   resolution: settings.resolution)
    }

    static func outputSize(aspect: AspectPreset, contentRatio: Double, resolution: Int) -> CGSize {
        let short = Double(resolution)
        let ratio: Double
        switch aspect {
        case .auto: ratio = contentRatio
        case .wide: ratio = 16.0 / 9.0
        case .standard: ratio = 4.0 / 3.0
        case .square: ratio = 1
        case .vertical: ratio = 9.0 / 16.0
        }
        if ratio >= 1 {
            return CGSize(width: even(short * ratio), height: even(short))
        } else {
            return CGSize(width: even(short), height: even(short / ratio))
        }
    }
}

func formatDuration(_ t: Double) -> String {
    let s = max(0, Int(t.rounded(.down)))
    return String(format: "%d:%02d", s / 60, s % 60)
}
