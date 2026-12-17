import AppKit
import AVFoundation
import CoreImage

@MainActor
final class EditorModel: ObservableObject {
    let folder: RecordingFolder
    let player = AVPlayer()

    @Published private(set) var meta: RecordingMeta?
    @Published private(set) var loadError: String?
    @Published var settings = EditSettings() {
        didSet { if settings != oldValue { settingsChanged(from: oldValue) } }
    }
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var exportProgress: Double?
    @Published private(set) var exportedURL: URL?
    @Published var message: String?
    /// A short informational note (not an error); clears itself.
    @Published var notice: String?
    @Published private(set) var filmstrip: [CGImage] = []
    /// Progress while building the Smooth motion copy.
    @Published private(set) var smoothProgress: Double?
    /// Screenshots: the edited still at preview size (there's no video to play).
    @Published private(set) var stillPreview: CGImage?

    private var log = InputLog()
    /// The recording as played and exported (retimed; see `CompositionBuilder.retimed`).
    private var asset: AVAsset?
    private var timeline: CursorTimeline?
    private var timelineKey = ""
    private var backgroundCache: (path: String, image: CIImage)?
    private var refreshTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var sourceURL: URL?
    private var smoothTask: Task<Void, Never>?
    /// Screenshots: the captured image.
    private var stillSource: CIImage?
    /// Dialogs and menus found in the recording (auto-zoom frames them whole).
    private var popups: [Popup] = []

    var duration: Double { meta?.duration ?? 0 }
    var isStill: Bool { meta?.isStill == true }
    var defaults: EditSettings { EditSettings.defaults(for: meta) }

    /// Restores every setting to this recording's defaults, keeping the trim.
    func resetAll() {
        var d = defaults
        d.trimStart = settings.trimStart
        d.trimEnd = settings.trimEnd
        settings = d
    }
    var trimEnd: Double { settings.trimEnd ?? duration }
    var hasTyping: Bool { log.keys.contains { $0.label == nil } }
    var hasShortcuts: Bool { log.keys.contains { $0.label != nil } }
    var clickTimes: [Double] { log.clicks.filter { $0.button == 0 }.map(\.t) }

    init(url: URL) {
        folder = RecordingFolder(url: url)
        guard let meta = folder.loadMeta(),
              FileManager.default.fileExists(atPath: (meta.isStill ? folder.image : folder.video).path) else {
            loadError = "This recording is missing or incomplete."
            return
        }
        self.meta = meta
        log = folder.loadInput()
        if let saved = folder.loadSettings() { settings = saved }
        if meta.isStill {
            guard let image = CIImage(contentsOf: folder.image) else {
                loadError = "This screenshot can’t be read."
                return
            }
            stillSource = image
            Task { await applyPreview() }
            return
        }
        let asset = AVURLAsset(url: folder.video)
        self.asset = asset
        player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.currentTime = t.seconds
                let playing = self.player.rate != 0
                if playing != self.isPlaying { self.isPlaying = playing }
            }
        }
        if let saved = folder.loadPopups() { popups = saved } else { findPopups() }
        Task {
            await updateSource()
            await loadFilmstrip(asset: asset, meta: meta)
            if settings.smoothMotion && !folder.hasSmoothVideo { buildSmooth() }
        }
    }

    // MARK: - Source (original or Smooth motion copy)

    /// Plays (and exports) the Smooth motion copy when it's on and built, else the original.
    private func updateSource() async {
        let url = settings.smoothMotion && folder.hasSmoothVideo ? folder.smoothVideo : folder.video
        guard url != sourceURL else { return }
        sourceURL = url
        let raw = AVURLAsset(url: url)
        let timed = (try? await CompositionBuilder.retimed(raw)) ?? raw
        asset = timed
        playbackKey = nil
        await updatePlayerItem()
    }

    // MARK: - Audio (playback only)

    private var playbackKey: String?

    /// The audio file to play along, if it's switched on and still there.
    private var audioURL: URL? {
        guard settings.playAudio, let path = settings.audioPath, FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// The track to put in exports: Play audio and Include in export both on, file present.
    nonisolated static func exportAudio(_ s: EditSettings) -> URL? {
        guard s.playAudio, s.exportAudio, let path = s.audioPath, FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    var audioMissing: Bool {
        guard let path = settings.audioPath else { return false }
        return !FileManager.default.fileExists(atPath: path)
    }

    /// Gives the player the recording, with the audio track alongside when it's on. (Exports
    /// use `asset`, which never has audio.)
    private func updatePlayerItem() async {
        guard let asset else { return }
        let url = audioURL
        loadWaveform(url)
        let key = "\(sourceURL?.path ?? "")|\(url?.path ?? "")"
        guard key != playbackKey else { return }
        playbackKey = key
        var playback = asset
        if let url {
            do {
                playback = try await CompositionBuilder.withAudio(asset, audio: url, offset: meta?.audioOffset ?? 0)
            } catch {
                message = "Couldn’t play “\(url.lastPathComponent)”: \(error.localizedDescription)"
            }
        }
        guard key == playbackKey else { return }   // a newer change took over
        let time = player.currentTime()
        let wasPlaying = player.rate != 0
        player.replaceCurrentItem(with: AVPlayerItem(asset: playback))
        await applyPreview()
        await player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        if wasPlaying { player.play() }
    }

    /// The track's loudness over the recording's timeline, for the Audio lane: one peak
    /// (0...1) per `waveformStep` seconds of video, placed where the track plays. Empty when
    /// no track is playing.
    @Published private(set) var audioWaveform: [Float] = []
    nonisolated static let waveformStep = 0.005
    private var waveformURL: URL?
    private var waveformTask: Task<Void, Never>?

    private func loadWaveform(_ url: URL?) {
        guard url != waveformURL else { return }
        waveformURL = url
        waveformTask?.cancel()
        guard let url else { audioWaveform = []; return }
        let duration = self.duration, offset = meta?.audioOffset ?? 0
        waveformTask = Task {
            let peaks = await Task.detached(priority: .utility) {
                Self.waveform(url, duration: duration, offset: offset)
            }.value
            guard !Task.isCancelled, waveformURL == url else { return }
            audioWaveform = peaks
        }
    }

    nonisolated private static func waveform(_ url: URL, duration: Double, offset: Double) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url), duration > 0 else { return [] }
        let format = file.processingFormat
        let rate = format.sampleRate
        let count = Int((duration / waveformStep).rounded(.up))
        var peaks = [Float](repeating: 0, count: count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536) else { return [] }
        var frame: AVAudioFramePosition = 0
        while (try? file.read(into: buffer)) != nil, buffer.frameLength > 0 {
            if Task.isCancelled { return [] }
            guard let data = buffer.floatChannelData else { break }
            let channels = Int(format.channelCount)
            for i in 0..<Int(buffer.frameLength) {
                // Where this moment of the track falls in the recording.
                let b = Int(((Double(frame + AVAudioFramePosition(i)) / rate) + offset) / waveformStep)
                guard b >= 0 else { continue }
                guard b < count else { break }
                var v: Float = 0
                for c in 0..<channels { v = max(v, abs(data[c][i])) }
                if v > peaks[b] { peaks[b] = v }
            }
            frame += AVAudioFramePosition(buffer.frameLength)
            if (Double(frame) / rate) + offset > duration { break }
        }
        // Scaled so the loudest part fills the lane.
        let top = max(peaks.max() ?? 0, 0.0001)
        return peaks.map { min(1, $0 / top) }
    }

    func chooseAudio() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.canChooseDirectories = false
        if let path = settings.audioPath { panel.directoryURL = URL(fileURLWithPath: path).deletingLastPathComponent() }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.audioPath = url.path
        settings.playAudio = true
    }

    private func buildSmooth() {
        guard smoothTask == nil, let meta else { return }
        smoothProgress = 0
        let folder = self.folder
        smoothTask = Task {
            do {
                let stats = try await SmoothMotion.build(source: folder.video, to: folder.smoothVideo, hasAlpha: meta.hasAlpha) { p in
                    Task { @MainActor in if self.smoothProgress != nil { self.smoothProgress = p } }
                }
                let note = stats.interpolated == 0
                    ? "Smooth motion: no skipped frames found, this recording is already smooth."
                    : "Smooth motion filled in \(stats.interpolated) skipped frames."
                notice = note
                Task {
                    try? await Task.sleep(for: .seconds(6))
                    if notice == note { notice = nil }
                }
            } catch is CancellationError {
            } catch {
                message = "Smooth motion failed: \(error.localizedDescription)"
                settings.smoothMotion = false
            }
            smoothProgress = nil
            smoothTask = nil
            await updateSource()
        }
    }

    /// Runs the popup detector once per recording (a few seconds, in the background) and
    /// saves the result next to it.
    private func findPopups() {
        let folder = self.folder
        let inputs = log.clicks.map(\.t) + log.keys.map(\.t)
        Task {
            guard let raw = try? await Task.detached(priority: .utility, operation: {
                try await PopupDetector.detect(video: folder.video, inputs: inputs)
            }).value, let meta = self.meta else { return }
            let found = folder.detectedPopups(raw, meta: meta)
            folder.savePopups(found)
            popups = found
            timeline = nil
            await applyPreview()
        }
    }

    /// Thumbnails along the recording: a quick 14, then (for zooming into the timeline)
    /// about one per second, up to 300.
    private func loadFilmstrip(asset: AVAsset, meta: RecordingMeta) async {
        await loadFilmstrip(asset: asset, meta: meta, count: 14)
        let dense = min(300, Int(meta.duration))
        if dense > 14 { await loadFilmstrip(asset: asset, meta: meta, count: dense) }
    }

    private func loadFilmstrip(asset: AVAsset, meta: RecordingMeta, count: Int) async {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.maximumSize = CGSize(width: 240, height: 240)
        gen.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 4)
        gen.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 4)
        var frames: [CGImage] = []
        for i in 0..<count {
            let t = meta.duration * (Double(i) + 0.5) / Double(count)
            if let (img, _) = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)) {
                frames.append(img)
            }
        }
        // (Thumbnails are picked by position, so only an evenly spaced, complete set will do.)
        if frames.count == count { filmstrip = frames } else if filmstrip.isEmpty { filmstrip = frames }
    }

    // MARK: - Timeline regions (No 3D, No zoom, Focus, Blur)

    enum RegionKind: CaseIterable {
        case flat, noZoom, focus, highlight, blur
        var keyPath: WritableKeyPath<EditSettings, [TimeRange]> {
            switch self {
            case .flat: \.flatRegions
            case .noZoom: \.noZoomRegions
            case .focus: \.focusRanges
            case .highlight: \.highlightRanges
            case .blur: \.blurRanges
            }
        }
        var title: String {
            switch self {
            case .flat: "No 3D"
            case .noZoom: "No zoom"
            case .focus: "Focus"
            case .highlight: "Highlight"
            case .blur: "Blur"
            }
        }
        var help: String {
            switch self {
            case .flat: "Add a No 3D region at the playhead: the scene eases straight-on inside it"
            case .noZoom: "Add a No zoom region at the playhead: auto-zoom eases out and ignores clicks inside it"
            case .focus: "Add a Focus region at the playhead, then click the spot the camera should pan and zoom to"
            case .highlight: "Add a Highlight at the playhead, then drag an oval around what to circle: it's painted on with a brush, then wiped off"
            case .blur: "Add a Blur region at the playhead, then draw boxes over anything private"
            }
        }
    }

    /// The blur region whose boxes are being edited (shows the blur editor sheet).
    @Published var editingBlur: Int?

    /// The focus region whose point is being picked (shows the focus editor sheet).
    @Published var editingFocus: Int?

    /// Focus marking mode: the player shows the whole recording (no zoom or 3D) and clicking
    /// it sets where the camera should look from the playhead on.
    @Published var markingFocus = false {
        didSet {
            guard markingFocus != oldValue else { return }
            if markingFocus { selectedRegion = nil; markingHighlights = false }
            previewModeChanged()
        }
    }

    /// Highlight marking mode: the player shows the whole recording and dragging an oval on
    /// it adds a highlight at the playhead (or redraws the one already there).
    @Published var markingHighlights = false {
        didSet {
            guard markingHighlights != oldValue else { return }
            if markingHighlights { selectedRegion = nil; markingFocus = false }
            previewModeChanged()
        }
    }

    /// The highlight playing at the playhead, if any.
    var highlightAtPlayhead: Int? {
        settings.highlights.firstIndex { currentTime >= $0.start && currentTime < $0.end }
    }

    /// An oval drawn on the player while marking: redraws the highlight at the playhead, or
    /// adds a 3-second one there (shortened to fit before the next).
    func markHighlight(_ rect: NormRect) {
        if let i = highlightAtPlayhead { setHighlightRect(i, rect); return }
        let t = currentTime
        let next = settings.highlights.map(\.start).filter { $0 > t }.min() ?? duration
        let end = min(t + 3, next, duration)
        guard end - t >= 0.2 else { return }
        settings.highlights = (settings.highlights + [Highlight(start: t, end: end, rect: rect.clamped)])
            .sorted { $0.start < $1.start }
    }

    /// A region picked in the timeline (Delete removes it). A selected Focus region shows
    /// its point on the zoomed-out player, where it can be dragged.
    struct RegionRef: Hashable {
        var kind: RegionKind
        var index: Int
    }
    @Published var selectedRegion: RegionRef? {
        didSet { if Self.zoomsOut(oldValue?.kind) != Self.zoomsOut(selectedRegion?.kind) { previewModeChanged() } }
    }
    var selectedFocus: Int? { selectedRegion?.kind == .focus ? selectedRegion?.index : nil }
    var selectedHighlight: Int? { selectedRegion?.kind == .highlight ? selectedRegion?.index : nil }
    /// Regions edited on the zoomed-out player (their positions are on the whole recording).
    private static func zoomsOut(_ kind: RegionKind?) -> Bool { kind == .focus || kind == .highlight }

    func select(_ kind: RegionKind, _ index: Int) {
        guard settings[keyPath: kind.keyPath].indices.contains(index) else { return }
        markingFocus = false
        markingHighlights = false
        selectedRegion = RegionRef(kind: kind, index: index)
        // Show the picture the region covers.
        let r = settings[keyPath: kind.keyPath][index]
        if currentTime < r.start || currentTime >= r.end {
            player.pause()
            // A highlight is shown fully painted on.
            seek(to: kind == .highlight ? min(r.start + BrushLoop.timing(length: r.end - r.start).on, (r.start + r.end) / 2) : r.start)
        }
    }

    func deleteSelected() {
        guard let sel = selectedRegion else { return }
        removeRegion(sel.kind, sel.index)
    }

    /// The player shows the whole recording (no zoom or 3D) while marking or moving focus points.
    var previewZoomedOut: Bool { markingFocus || markingHighlights || Self.zoomsOut(selectedRegion?.kind) }

    func setHighlightRect(_ index: Int, _ rect: NormRect) {
        guard settings.highlights.indices.contains(index) else { return }
        settings.highlights[index].rect = rect.clamped
    }

    private func previewModeChanged() {
        refreshTask?.cancel()
        refreshTask = Task { await applyPreview() }
    }

    // MARK: Timeline zoom

    /// How many times wider than the view the timeline is drawn (1 = whole recording fits).
    @Published var timelineZoom: Double = 1
    /// Zoomed all the way in, about two seconds fill the timeline.
    var maxTimelineZoom: Double { max(1, duration / 2) }

    func zoomTimeline(by factor: Double) {
        timelineZoom = min(max(timelineZoom * factor, 1), maxTimelineZoom)
    }

    /// The settings the player previews with: while marking or moving focus points, the
    /// camera stays zoomed out and straight-on so the whole recording is in view.
    var previewSettings: EditSettings {
        guard previewZoomedOut else { return settings }
        var s = settings
        s.autoZoom = false
        s.focusRegions = []
        s.threeD = false
        return s
    }

    /// A click on the player while marking: "from now, look here". Inside the first moment of
    /// a Focus region it moves that region's point; later in one, the region ends here and a
    /// new one starts (so the camera glides on); elsewhere it adds a 3-second region.
    func markFocus(at p: CGPoint) {
        let t = currentTime
        let point = CGPoint(x: min(max(p.x, 0), 1), y: min(max(p.y, 0), 1))
        var regions = settings.focusRegions
        if let i = regions.firstIndex(where: { t >= $0.start && t < $0.end }) {
            if t - regions[i].start < 0.4 {
                regions[i].x = point.x; regions[i].y = point.y
                settings.focusRegions = regions
                return
            }
            regions[i].end = t
        }
        let next = regions.map(\.start).filter { $0 > t }.min() ?? duration
        let end = min(t + 3, next, duration)
        guard end - t >= 0.2 else { settings.focusRegions = regions; return }
        regions.append(FocusRegion(start: t, end: end, x: point.x, y: point.y))
        settings.focusRegions = regions.sorted { $0.start < $1.start }
    }

    func setFocusPoint(_ index: Int, _ p: CGPoint) {
        guard settings.focusRegions.indices.contains(index) else { return }
        settings.focusRegions[index].x = min(max(p.x, 0), 1)
        settings.focusRegions[index].y = min(max(p.y, 0), 1)
    }

    func setBlurRects(_ index: Int, _ rects: [NormRect]) {
        guard settings.blurRegions.indices.contains(index) else { return }
        settings.blurRegions[index].rects = rects.map(\.clamped)
    }

    /// A still of the raw recording (for drawing blur boxes on).
    func stillFrame(at t: Double) async -> CGImage? {
        if let stillSource { return FrameRenderer.context.createCGImage(stillSource, from: stillSource.extent) }
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: folder.video))
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        guard let image = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image else { return nil }
        // Recordings of a window with its popups: just the window (what blur boxes are drawn on).
        guard let w = log.windowRect(at: t) ?? meta?.window else { return image }
        let crop = CGRect(x: w.x * Double(image.width), y: w.y * Double(image.height),
                          width: w.w * Double(image.width), height: w.h * Double(image.height)).integral
        return image.cropping(to: crop) ?? image
    }

    /// Adds a 3-second region at the playhead (shortened to fit before the next one). Does
    /// nothing if the playhead is already inside a region of this kind.
    func addRegion(_ kind: RegionKind) {
        let regions = settings[keyPath: kind.keyPath]
        let t = currentTime
        guard !regions.contains(where: { t >= $0.start && t < $0.end }) else { return }
        let next = regions.map(\.start).filter { $0 > t }.min() ?? duration
        let end = min(t + 3, next, duration)
        guard end - t >= 0.2 else { return }
        let added = TimeRange(start: t, end: end)
        settings[keyPath: kind.keyPath] = (regions + [added]).sorted { $0.start < $1.start }
        let index = settings[keyPath: kind.keyPath].firstIndex(of: added)
        if kind == .blur { editingBlur = index }
        if (kind == .focus && !markingFocus) || (kind == .highlight && !markingHighlights), let index { select(kind, index) }
    }

    /// Moves or resizes region `index`, keeping it inside the recording, at least 0.2 s long
    /// and clear of its neighbours.
    func setRegion(_ kind: RegionKind, _ index: Int, _ r: TimeRange) {
        var regions = settings[keyPath: kind.keyPath]
        guard regions.indices.contains(index) else { return }
        let lo = index > 0 ? regions[index - 1].end : 0
        let hi = index + 1 < regions.count ? regions[index + 1].start : duration
        var start = max(lo, r.start), end = min(hi, r.end)
        if end - start < 0.2 {
            // Keep the length when a move hits a neighbour; otherwise enforce the minimum.
            if r.end - r.start >= 0.2 && r.start < lo { start = lo; end = min(hi, lo + (r.end - r.start)) }
            else if r.end - r.start >= 0.2 && r.end > hi { end = hi; start = max(lo, hi - (r.end - r.start)) }
            else { return }
        }
        regions[index] = TimeRange(start: start, end: end)
        settings[keyPath: kind.keyPath] = regions
    }

    /// Screenshots have one blur region covering the whole still; opens its box editor.
    func editStillBlur() {
        if settings.blurRegions.isEmpty { settings.blurRegions = [BlurRegion(start: 0, end: 1, rects: [])] }
        editingBlur = 0
    }

    func removeRegion(_ kind: RegionKind, _ index: Int) {
        guard settings[keyPath: kind.keyPath].indices.contains(index) else { return }
        if let sel = selectedRegion, sel.kind == kind {
            if sel.index == index { selectedRegion = nil }
            else if sel.index > index { selectedRegion?.index -= 1 }
        }
        settings[keyPath: kind.keyPath].remove(at: index)
    }

    /// Lanes shown under the filmstrip: No 3D while 3D is on, No zoom while auto-zoom is on,
    /// and Focus and Blur always.
    var visibleLanes: [RegionKind] {
        RegionKind.allCases.filter {
            switch $0 {
            case .flat: settings.threeD
            case .noZoom: settings.autoZoom
            case .focus, .highlight, .blur: true
            }
        }
    }

    // MARK: - Trim

    func setIn() { settings.trimStart = min(currentTime, trimEnd - 0.5) }

    func setOut() {
        let e = max(currentTime, settings.trimStart + 0.5)
        settings.trimEnd = e >= duration - 0.01 ? nil : e
    }

    func setTrimStart(_ t: Double) { settings.trimStart = min(max(0, t), trimEnd - 0.5) }

    func setTrimEnd(_ t: Double) {
        let e = min(max(t, settings.trimStart + 0.5), duration)
        settings.trimEnd = e >= duration - 0.01 ? nil : e
    }

    func revealInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([folder.url])
    }

    // MARK: - Preview

    private func settingsChanged(from old: EditSettings) {
        try? JSONIO.write(settings, to: folder.projectURL)
        refreshTask?.cancel()
        refreshTask = Task {
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else { return }
            await applyPreview()
        }
        if settings.smoothMotion != old.smoothMotion {
            if settings.smoothMotion && !folder.hasSmoothVideo { buildSmooth() } else { Task { await updateSource() } }
        }
        if !isStill && (settings.playAudio != old.playAudio || settings.audioPath != old.audioPath) {
            Task { await updatePlayerItem() }
        }
        if settings.trimStart != old.trimStart { seek(to: settings.trimStart) }
        else if settings.trimEnd != old.trimEnd { seek(to: trimEnd) }
    }

    private func makeRenderer(size: CGSize, settings override: EditSettings? = nil) -> FrameRenderer? {
        guard let meta else { return nil }
        var settings = override ?? self.settings
        if meta.isStill { settings = settings.forStill }
        let key = "\(settings.cursorMotion.rawValue)|\(settings.smoothing)|\(settings.arcCurve)|\(settings.zoomLevel)|\(settings.zoomEasing.rawValue)|\(settings.zoomDuration)|\(settings.noZoomRegions)|\(settings.zoomOnTyping)|\(settings.autoZoom)|\(settings.focusRegions)"
        if timeline == nil || timelineKey != key {
            timeline = CursorTimeline(log: log, duration: meta.duration + 1, options: Self.timelineOptions(meta, settings, popups: popups + (log.popups ?? [])))
            timelineKey = key
        }
        return FrameRenderer(meta: meta, log: log, timeline: timeline!, settings: settings, outputSize: size,
                             cursorsDir: folder.cursorsDir, backgroundImage: backgroundImage())
    }

    private func backgroundImage() -> CIImage? {
        guard settings.backgroundKind == .image, let path = settings.imagePath else { return nil }
        if let c = backgroundCache, c.path == path { return c.image }
        // Downsample large images (wallpapers are 6K+) so previews and exports stay fast.
        guard let cg = WallpaperLibrary.image(at: URL(fileURLWithPath: path), maxPixels: 4096) else {
            message = "Couldn’t load the background image."
            return nil
        }
        let img = CIImage(cgImage: cg)
        backgroundCache = (path, img)
        return img
    }

    private func applyPreview() async {
        guard let meta else { return }
        let full = Layout.outputSize(meta: meta, settings: settings)
        let scale = min(1, 1440 / max(full.width, full.height))
        let size = CGSize(width: Layout.even(full.width * scale), height: Layout.even(full.height * scale))
        if meta.isStill {
            guard let renderer = makeRenderer(size: size), let source = stillSource else { return }
            let image = await Self.renderStill(source, renderer)
            if !Task.isCancelled, let image { stillPreview = image }
            return
        }
        guard let item = player.currentItem else { return }
        guard let renderer = makeRenderer(size: size, settings: previewSettings),
              let comp = try? await CompositionBuilder.videoComposition(asset: item.asset, renderer: renderer) else { return }
        guard item === player.currentItem else { return }
        item.videoComposition = comp
        item.forwardPlaybackEndTime = settings.trimEnd.map { CMTime(seconds: $0, preferredTimescale: 600) } ?? .invalid
        if player.rate == 0 {
            await player.seek(to: player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    /// Renders a screenshot off the main thread.
    nonisolated private static func renderStill(_ source: CIImage, _ renderer: FrameRenderer) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            let image = renderer.render(source: source, at: 0)
            return FrameRenderer.context.createCGImage(image, from: image.extent,
                                                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        }.value
    }

    func seek(to t: Double) {
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func togglePlay() {
        if player.rate != 0 { player.pause(); return }
        if currentTime < settings.trimStart || currentTime >= trimEnd - 0.05 { seek(to: settings.trimStart) }
        player.play()
    }

    nonisolated static func timelineOptions(_ meta: RecordingMeta, _ s: EditSettings, popups: [Popup] = []) -> CursorTimeline.Options {
        CursorTimeline.Options(motion: s.cursorMotion, smoothing: s.smoothing, curve: s.arcCurve,
                               contentSize: CGSize(width: Double(meta.contentPixelSize.width) / meta.scale,
                                                   height: Double(meta.contentPixelSize.height) / meta.scale),
                               zoomLevel: s.zoomLevel, zoomEasing: s.zoomEasing, zoomDuration: s.zoomDuration,
                               autoZoom: s.autoZoom, noZoom: s.noZoomRegions, focus: s.focusRegions,
                               followTyping: s.zoomOnTyping, popups: popups.filter(\.isInsideWindow))
    }

    // MARK: - Background helpers

    func useWallpaper() {
        guard let screen = NSScreen.main, let url = NSWorkspace.shared.desktopImageURL(for: screen),
              CIImage(contentsOf: url) != nil else {
            message = "Couldn’t read the current wallpaper (dynamic wallpapers aren’t supported). Choose an image instead."
            return
        }
        settings.imagePath = url.path
        settings.backgroundKind = .image
    }

    func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            settings.imagePath = url.path
            settings.backgroundKind = .image
        }
    }

    // MARK: - Export

    private var exportTask: Task<Void, Never>?

    /// Lets progress through only when it reaches a new step (called from the export's queue).
    private final class ProgressSteps: @unchecked Sendable {
        private let lock = NSLock()
        private var last = -1
        func advance(to step: Int) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard step > last else { return false }
            last = step
            return true
        }
    }

    /// Stops the export under way and deletes the partly written file.
    func cancelExport() { exportTask?.cancel() }

    func export(_ preset: ExportPreset = .current) {
        if isStill { exportStill(); return }
        guard let meta, let asset else { return }
        let settings = preset.apply(to: self.settings)
        let ext = preset == .current ? settings.codec.fileExtension : preset.fileExtension
        let panel = NSSavePanel()
        panel.allowedContentTypes = [ext == "gif" ? .gif : ext == "mov" ? .quickTimeMovie : .mpeg4Movie]
        panel.nameFieldStringValue = folder.url.lastPathComponent + preset.suffix + "." + ext
        panel.directoryURL = Library.root
        guard panel.runModal() == .OK, let url = panel.url else { return }

        player.pause()
        let size = Layout.outputSize(meta: meta, settings: settings)
        guard let renderer = makeRenderer(size: size, settings: settings) else { return }
        exportProgress = 0
        exportedURL = nil
        message = nil
        let steps = ProgressSteps()
        exportTask = Task {
            defer { exportTask = nil }
            do {
                try await CompositionBuilder.export(asset: asset, renderer: renderer, settings: settings, preset: preset,
                                                    audio: Self.exportAudio(settings), audioOffset: meta.audioOffset ?? 0,
                                                    duration: meta.duration, to: url) { p in
                    // Only whole 0.5% steps reach the window: each update redraws the editor,
                    // which per frame would cost more CPU than the export itself.
                    guard steps.advance(to: Int(p * 200)) else { return }
                    Task { @MainActor in if self.exportTask != nil { self.exportProgress = p } }
                }
                exportProgress = nil
                exportedURL = url
            } catch is CancellationError {
                // Stopped by the user: remove the unfinished file.
                exportProgress = nil
                try? FileManager.default.removeItem(at: url)
                let note = "Export cancelled."
                notice = note
                Task {
                    try? await Task.sleep(for: .seconds(4))
                    if notice == note { notice = nil }
                }
            } catch {
                exportProgress = nil
                message = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Screenshot export

    /// Saves the edited screenshot as a PNG at the Output resolution.
    func exportStill() {
        guard isStill else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = folder.url.lastPathComponent + ".png"
        panel.directoryURL = Library.root
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exportedURL = nil
        message = nil
        exportProgress = 0
        Task {
            defer { exportProgress = nil }
            do {
                guard let image = await fullStill() else { throw Recorder.Failure(errorDescription: "rendering failed") }
                try SessionController.writePNG(image, to: url)
                exportedURL = url
            } catch {
                message = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    /// Copies the edited screenshot (Output resolution) to the clipboard.
    func copyStill() {
        guard isStill else { return }
        message = nil
        Task {
            guard let image = await fullStill() else {
                message = "Couldn’t render the screenshot."
                return
            }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))])
            let note = "Copied \(image.width) × \(image.height) image to the clipboard."
            exportedURL = nil
            notice = note
            Task {
                try? await Task.sleep(for: .seconds(4))
                if notice == note { notice = nil }
            }
        }
    }

    private func fullStill() async -> CGImage? {
        guard let meta, let source = stillSource,
              let renderer = makeRenderer(size: Layout.outputSize(meta: meta, settings: settings)) else { return nil }
        return await Self.renderStill(source, renderer)
    }

    func deleteRecording() {
        smoothTask?.cancel()
        player.pause()
        try? FileManager.default.trashItem(at: folder.url, resultingItemURL: nil)
    }
}
