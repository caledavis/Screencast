import AppKit
import ScreenCaptureKit
import QuartzCore
import UniformTypeIdentifiers
import AVFoundation

struct SessionOptions {
    var countdown = 3
    var targetMinutes = 0.0
    /// Format the window was sized for; becomes the editor's default output.
    var format: VideoFormat?
    /// Log shortcuts and typing (needs Accessibility access).
    var captureKeys = false
    /// Display recordings: leave notification banners and desktop icons out of the capture.
    var hideNotifications = true
    var hideDesktopIcons = false
    /// Window recordings: also capture the app's other windows that open in front of it
    /// (dialogs, menus, popovers…), within the window's bounds.
    var includePopups = true
    /// A track to play from the moment capture starts, so the screen can be driven in time
    /// with it (audio 0:00 = video 0:00). It's only played, never recorded.
    var playAudio: URL?
}

/// Drives a recording: countdown → capture + input logging → save → open editor.
@MainActor
final class SessionController: ObservableObject {
    enum Phase: Equatable { case idle, countdown, running, finishing }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var blink = true
    @Published private(set) var targetDuration: Double = 0
    @Published var errorMessage: String?
    @Published private(set) var libraryVersion = 0

    var openEditor: ((URL) -> Void)?

    private var recorder: Recorder?
    private var tracker: InputTracker?
    private var folder: RecordingFolder?
    private var source: CaptureSource?
    private var format: VideoFormat?
    private var meta: RecordingMeta?
    private let hud = HUDController()
    private let countdown = CountdownController()
    private var clock: Timer?
    private var startTime = 0.0
    private var hiddenWindows: [NSWindow] = []
    private var filterSignature = ""
    private var filterRefresh: Task<Void, Never>?
    /// Set while a window recording includes the app's popups (see `AppWindows`).
    private var popupCapture: PopupCapture?
    private var windowLog: AppWindows.Log?
    private var player: AVAudioPlayer?
    private var audioStart: Double?

    // MARK: - Start

    func start(source: CaptureSource, options: SessionOptions) {
        guard phase == .idle else { return }
        errorMessage = nil
        Task { await run(source: source, options: options) }
    }

    private func run(source: CaptureSource, options: SessionOptions) async {
        targetDuration = options.targetMinutes * 60
        elapsed = 0
        self.source = source
        format = source.kind == .window ? options.format : nil

        do {
            if !CGPreflightScreenCaptureAccess() {
                CGRequestScreenCaptureAccess()
                throw Recorder.Failure(errorDescription: "Screencast needs Screen Recording permission. Enable it in System Settings → Privacy & Security → Screen & System Audio Recording, then relaunch the app.")
            }

            let target = try await resolveFilter(source: source, options: options)
            let contentRect = target.contentRect
            let scale = CGFloat(target.filter.pointPixelScale)
            let px = CGSize(width: Layout.even(target.pointSize.width * scale),
                            height: Layout.even(target.pointSize.height * scale))
            let folder = try Library.newFolder()
            self.folder = folder
            let recorderOptions = Recorder.Options(filter: target.filter, pixelSize: px, hasAlpha: source.kind == .window,
                                                   outputURL: folder.video, transparentBackground: target.window != nil)
            meta = RecordingMeta(createdAt: Date(), sourceKind: source.kind,
                                 sourceName: source.kind == .window ? "\(source.appName) – \(source.title)" : source.title,
                                 pixelWidth: Int(px.width), pixelHeight: Int(px.height), scale: Double(scale),
                                 duration: 0, hasAlpha: source.kind == .window)
            meta?.window = target.window

            // Load the track up front so it starts without delay once capture does.
            if let url = options.playAudio {
                do {
                    let player = try AVAudioPlayer(contentsOf: url)
                    player.prepareToPlay()
                    self.player = player
                    meta?.audioPath = url.path
                } catch {
                    throw Recorder.Failure(errorDescription: "Couldn’t play “\(url.lastPathComponent)”: \(error.localizedDescription)")
                }
            }

            let screen = targetScreen(for: source)
            hideOwnWindows()
            if source.kind == .window { WindowResizer.bringToFront(source) }

            phase = .countdown
            await countdown.run(seconds: options.countdown, on: screen)

            let tracker = InputTracker(contentRect: contentRect, windowID: source.windowID, cursorsDir: folder.cursorsDir,
                                       captureKeys: options.captureKeys)
            self.tracker = tracker
            tracker.start()

            let recorder = Recorder()
            recorder.onStreamError = { [weak self] error in
                self?.errorMessage = "Capture stopped: \(error.localizedDescription)"
                self?.stop()
            }
            self.recorder = recorder
            try await recorder.start(recorderOptions)
            // Host time the track starts (same clock as the capture's frame times).
            audioStart = player != nil ? CACurrentMediaTime() : nil
            player?.play()

            startTime = CACurrentMediaTime()
            phase = .running
            hud.show(session: self, on: screen)
            registerHotKeys()
            if source.kind == .display && (options.hideNotifications || options.hideDesktopIcons),
               let displayID = source.displayID {
                startFilterRefresh(displayID: displayID, options: options)
            }
            if let pc = popupCapture {
                var log = AppWindows.Log(display: pc.display.frame)
                if let snap = AppWindows.snapshot(main: pc.main.windowID, pid: pc.pid, bounds: pc.display.frame) {
                    log.note(snap, at: startTime)
                }
                windowLog = log
                startPopupRefresh()
            }
            clock = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tickClock() }
            }
        } catch {
            errorMessage = error.localizedDescription
            _ = tracker?.stop()
            tracker = nil
            if let recorder { _ = try? await recorder.stop() }
            recorder = nil
            await teardown()
            if let folder { try? FileManager.default.removeItem(at: folder.url) }
            folder = nil
            phase = .idle
        }
    }

    /// What a recording or screenshot captures.
    private struct Target {
        var filter: SCContentFilter
        /// The captured area on screen, in global CG points.
        var contentRect: CGRect
        /// Window recordings with popups: the window within the captured display.
        var window: NormRect?
        /// Popups open in front of the window right now (normalised to the window).
        var popups: [Popup] = []
        var pointSize: CGSize { filter.contentRect.size }
    }

    private struct PopupCapture {
        var main: SCWindow
        var pid: pid_t
        var display: SCDisplay
        var snapshot: AppWindows.Snapshot
    }

    /// The capture filter and on-screen rect for `source`, from fresh shareable content.
    private func resolveFilter(source: CaptureSource, options: SessionOptions) async throws -> Target {
        popupCapture = nil
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        switch source.kind {
        case .display:
            guard let d = content.displays.first(where: { $0.displayID == source.displayID }) else {
                throw Recorder.Failure(errorDescription: "That display is no longer available.")
            }
            let clean = try await Self.cleanFilter(display: d, options: options)
            filterSignature = clean.signature
            return Target(filter: clean.filter, contentRect: d.frame)
        case .window:
            guard let w = content.windows.first(where: { $0.windowID == source.windowID }) else {
                throw Recorder.Failure(errorDescription: "That window is no longer on screen. Refresh the list and pick it again.")
            }
            if options.includePopups, let pid = w.owningApplication?.processID,
               let d = AppWindows.display(for: w.frame, in: content),
               let snap = AppWindows.snapshot(main: w.windowID, pid: pid, bounds: d.frame) {
                popupCapture = PopupCapture(main: w, pid: pid, display: d, snapshot: snap)
                let popups = snap.above.filter { $0.frame.width >= 40 && $0.frame.height >= 30 }.map {
                    Popup(start: 0, end: 1, rect: AppWindows.normalized($0.frame, toWindow: snap.frame))
                }
                return Target(filter: AppWindows.filter(main: w, snapshot: snap, display: d, content: content),
                              contentRect: snap.frame, window: AppWindows.normalized(snap.frame, on: d.frame),
                              popups: popups)
            }
            return Target(filter: SCContentFilter(desktopIndependentWindow: w), contentRect: w.frame)
        }
    }

    /// Keeps a popup-including window recording up to date: about 30 times a second, adds the
    /// app's windows that have opened in front of the window (and drops closed ones), and
    /// logs where the window and its popups are.
    private func startPopupRefresh() {
        guard let pc = popupCapture else { return }
        filterRefresh = Task { [weak self] in
            var last = pc.snapshot
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard let self, !Task.isCancelled, self.phase == .running,
                      let snap = AppWindows.snapshot(main: pc.main.windowID, pid: pc.pid, bounds: pc.display.frame)
                else { continue }
                self.windowLog?.note(snap, at: CACurrentMediaTime())
                guard snap.ids != last.ids else { continue }
                last = snap
                guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                else { last.above = []; continue }   // try again next time
                let main = content.windows.first { $0.windowID == pc.main.windowID } ?? pc.main
                try? await self.recorder?.update(filter: AppWindows.filter(main: main, snapshot: snap,
                                                                           display: pc.display, content: content))
            }
        }
    }

    // MARK: - Screenshot

    /// Instantly captures one full-resolution still of `source` (no countdown; cursor hidden;
    /// windows keep their transparent corners), saves it to the library and opens the editor.
    func screenshot(source: CaptureSource, options: SessionOptions) {
        guard phase == .idle else { return }
        errorMessage = nil
        Task { await runScreenshot(source: source, options: options) }
    }

    private func runScreenshot(source: CaptureSource, options: SessionOptions) async {
        var saved: RecordingFolder?
        do {
            if !CGPreflightScreenCaptureAccess() {
                CGRequestScreenCaptureAccess()
                throw Recorder.Failure(errorDescription: "Screencast needs Screen Recording permission. Enable it in System Settings → Privacy & Security → Screen & System Audio Recording, then relaunch the app.")
            }
            phase = .finishing
            let target = try await resolveFilter(source: source, options: options)
            let filter = target.filter
            let scale = CGFloat(filter.pointPixelScale)
            let config = SCStreamConfiguration()
            config.width = Int((target.pointSize.width * scale).rounded())
            config.height = Int((target.pointSize.height * scale).rounded())
            if target.window != nil {
                config.backgroundColor = CGColor.clear
                config.ignoreShadowsDisplay = true
            }
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            config.shouldBeOpaque = source.kind != .window
            config.colorSpaceName = CGColorSpace.sRGB
            config.captureResolution = .best
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)

            let folder = try Library.newFolder(prefix: "Screenshot")
            saved = folder
            try Self.writePNG(image, to: folder.image)
            let meta = RecordingMeta(createdAt: Date(), sourceKind: source.kind,
                                     sourceName: source.kind == .window ? "\(source.appName) – \(source.title)" : source.title,
                                     pixelWidth: image.width, pixelHeight: image.height, scale: Double(scale),
                                     duration: 0, hasAlpha: source.kind == .window,
                                     format: source.kind == .window ? options.format?.id : nil, still: true,
                                     window: target.window)
            try JSONIO.write(meta, to: folder.metaURL)
            if !target.popups.isEmpty {
                var log = InputLog()
                log.popups = target.popups
                try? JSONIO.write(log, to: folder.inputURL)
            }
            try? JSONIO.write(EditSettings.defaults(for: meta), to: folder.projectURL)
        } catch {
            errorMessage = "Screenshot failed: \(error.localizedDescription)"
            if let saved { try? FileManager.default.removeItem(at: saved.url) }
            saved = nil
        }
        phase = .idle
        libraryVersion += 1
        if let saved { openEditor?(saved.url) }
    }

    static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw Recorder.Failure(errorDescription: "Couldn’t create \(url.lastPathComponent).")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw Recorder.Failure(errorDescription: "Couldn’t write \(url.lastPathComponent).")
        }
    }

    private func tickClock() {
        elapsed = CACurrentMediaTime() - startTime
        blink.toggle()
    }

    func noteLibraryChanged() { libraryVersion += 1 }

    // MARK: - Stop

    func stop() {
        guard phase == .running else { return }
        phase = .finishing
        Task { await finish() }
    }

    private func finish() async {
        player?.stop()
        var log = tracker?.stop() ?? InputLog()
        tracker = nil
        if var w = windowLog {
            (log.window, log.popups) = w.finish(at: CACurrentMediaTime())
        }
        windowLog = nil

        var savedFolder: URL?
        if let recorder, let folder, var meta {
            do {
                let (start, movieDuration) = try await recorder.stop()
                log.shiftTimes(by: start.seconds)
                meta.duration = movieDuration
                // The editor's movie starts at the first frame (less the retiming lead).
                if let a = audioStart { meta.audioOffset = a - start.seconds - CompositionBuilder.lead.seconds }
                meta.format = format?.id
                try JSONIO.write(meta, to: folder.metaURL)
                try JSONIO.write(log, to: folder.inputURL)
                try? JSONIO.write(EditSettings.defaults(for: meta), to: folder.projectURL)
                savedFolder = folder.url
            } catch {
                errorMessage = "Recording failed: \(error.localizedDescription)"
                try? FileManager.default.removeItem(at: folder.url)
            }
        }
        recorder = nil
        folder = nil
        meta = nil

        await teardown()
        phase = .idle
        libraryVersion += 1
        if let savedFolder { openEditor?(savedFolder) }
    }

    private func teardown() async {
        player?.stop()
        player = nil
        filterRefresh?.cancel()
        filterRefresh = nil
        popupCapture = nil
        windowLog = nil
        clock?.invalidate()
        clock = nil
        HotKeyCenter.shared.unregisterAll()
        hud.close()
        restoreOwnWindows()
    }

    // MARK: - Clean recording (display captures)

    /// A display filter that leaves out this app, and optionally notification banners
    /// (Notification Center's windows) and desktop icons (Finder's desktop-level windows; its
    /// ordinary windows stay in). `signature` changes whenever the window set does.
    private static func cleanFilter(display: SCDisplay, options: SessionOptions) async throws -> (filter: SCContentFilter, signature: String) {
        let all = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        var apps = all.applications.filter { $0.processID == getpid() }
        if options.hideNotifications {
            apps += all.applications.filter { $0.bundleIdentifier == "com.apple.notificationcenterui" }
        }
        var keep: [SCWindow] = []
        if options.hideDesktopIcons, let finder = all.applications.first(where: { $0.bundleIdentifier == "com.apple.finder" }) {
            apps.append(finder)
            keep = all.windows.filter { $0.owningApplication?.processID == finder.processID && $0.windowLayer >= 0 }
        }
        let signature = (apps.map { "\($0.processID)" } + keep.map { "\($0.windowID)" }).joined(separator: ",")
        return (SCContentFilter(display: display, excludingApplications: apps, exceptingWindows: keep), signature)
    }

    /// Re-checks the clean filter once a second, so Finder windows opened (or Notification
    /// Center started) mid-recording are handled too.
    private func startFilterRefresh(displayID: CGDirectDisplayID, options: SessionOptions) {
        filterRefresh = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled, self.phase == .running,
                      let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                      let d = content.displays.first(where: { $0.displayID == displayID }),
                      let clean = try? await Self.cleanFilter(display: d, options: options),
                      clean.signature != self.filterSignature else { continue }
                self.filterSignature = clean.signature
                try? await self.recorder?.update(filter: clean.filter)
            }
        }
    }

    // MARK: - Helpers

    private func registerHotKeys() {
        let hk = HotKeyCenter.shared
        hk.register(keyCode: Shortcuts.stop, modifiers: Shortcuts.mods) { [weak self] in
            MainActor.assumeIsolated { self?.stop() }
        }
    }

    private func targetScreen(for source: CaptureSource) -> NSScreen {
        if let id = source.displayID, let s = NSScreen.screens.first(where: { $0.displayID == id }) { return s }
        return ScreenGeometry.screen(containing: source.frame) ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func hideOwnWindows() {
        hiddenWindows = NSApp.windows.filter { $0.isVisible && !($0 is NSPanel) }
        hiddenWindows.forEach { $0.orderOut(nil) }
    }

    private func restoreOwnWindows() {
        hiddenWindows.forEach { $0.makeKeyAndOrderFront(nil) }
        hiddenWindows.removeAll()
        NSApp.activate()
    }
}
