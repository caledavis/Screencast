import AppKit
import ApplicationServices
import QuartzCore

/// Logs the mouse path (120 Hz), clicks and cursor shapes while recording, and optionally key
/// presses (shortcut labels, and when/where typing happened, never the typed text).
/// Times are host-clock seconds (same clock as ScreenCaptureKit sample timestamps).
final class InputTracker {
    private let lock = NSLock()
    private var log = InputLog()
    private var contentRect: CGRect
    private let windowID: CGWindowID?
    private let cursorsDir: URL?
    private let captureKeys: Bool

    private let queue = DispatchQueue(label: "screencast.input", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var shapeTimer: Timer?
    private var monitors: [Any] = []

    private var currentShape = -1
    private var shapeIDs: [Int: Int] = [:]
    private var lastPos: CGPoint?
    private var lastShape = -2
    private var lastTick = 0.0
    private var idle = false
    private var tickCount = 0

    /// - Parameters:
    ///   - contentRect: captured area in global CG coordinates (points).
    ///   - windowID: when recording a window, its frame is re-polled so moves are tracked.
    init(contentRect: CGRect, windowID: CGWindowID?, cursorsDir: URL?, captureKeys: Bool = false) {
        self.contentRect = contentRect
        self.windowID = windowID
        self.cursorsDir = cursorsDir
        self.captureKeys = captureKeys
    }

    func start() {
        sampleShape()
        shapeTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
            self?.sampleShape()
        }
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown,
                                           .leftMouseUp, .rightMouseUp, .otherMouseUp]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in self?.handle(e) }) {
            monitors.append(m)
        }
        if let m = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in self?.handle(e); return e }) {
            monitors.append(m)
        }
        // Key presses need Accessibility access (also used to find the text caret).
        if captureKeys && AXIsProcessTrusted(),
           let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in self?.handleKey(e) }) {
            monitors.append(m)
        }
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / 120), leeway: .microseconds(500))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func stop() -> InputLog {
        timer?.cancel()
        timer = nil
        shapeTimer?.invalidate()
        shapeTimer = nil
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        queue.sync {}
        lock.lock(); defer { lock.unlock() }
        log.keys.sort { $0.t < $1.t }
        if idle, let p = lastPos {
            log.samples.append(CursorSample(t: lastTick, x: p.x, y: p.y, c: lastShape))
        }
        return log
    }

    // MARK: - Sampling

    private func normalized(_ p: CGPoint, in r: CGRect) -> CGPoint {
        CGPoint(x: (p.x - r.minX) / max(r.width, 1), y: (p.y - r.minY) / max(r.height, 1))
    }

    private func tick() {
        let now = CACurrentMediaTime()
        guard let p = CGEvent(source: nil)?.location else { return }
        tickCount += 1
        if let windowID, tickCount % 4 == 0, let r = Self.windowFrame(windowID) {
            lock.lock(); contentRect = r; lock.unlock()
        }
        lock.lock(); defer { lock.unlock() }
        let n = normalized(p, in: contentRect)
        let shape = currentShape
        if n != lastPos || shape != lastShape {
            // After an idle stretch, re-emit the resting position so interpolation doesn't drift.
            if idle, let lp = lastPos {
                log.samples.append(CursorSample(t: lastTick, x: lp.x, y: lp.y, c: lastShape))
            }
            log.samples.append(CursorSample(t: now, x: n.x, y: n.y, c: shape))
            idle = false
        } else {
            idle = true
        }
        lastPos = n
        lastShape = shape
        lastTick = now
    }

    private func handle(_ e: NSEvent) {
        let now = CACurrentMediaTime()
        let p = e.cgEvent?.location ?? CGEvent(source: nil)?.location ?? .zero
        let button: Int
        let isDown: Bool
        switch e.type {
        case .leftMouseDown: button = 0; isDown = true
        case .rightMouseDown: button = 1; isDown = true
        case .otherMouseDown: button = 2; isDown = true
        case .leftMouseUp: button = 0; isDown = false
        case .rightMouseUp: button = 1; isDown = false
        default: button = 2; isDown = false
        }
        lock.lock()
        if isDown {
            let n = normalized(p, in: contentRect)
            log.clicks.append(ClickEvent(t: now, x: n.x, y: n.y, button: button, upT: nil))
        } else if let i = log.clicks.lastIndex(where: { $0.button == button && $0.upT == nil }) {
            log.clicks[i].upT = now
        }
        lock.unlock()
    }

    // MARK: - Keys

    private func handleKey(_ e: NSEvent) {
        guard !e.isARepeat else { return }
        let now = CACurrentMediaTime()
        if let label = Self.shortcutLabel(e) {
            lock.lock(); log.keys.append(KeyEvent(t: now, label: label)); lock.unlock()
            return
        }
        // Typing: note where the caret ends up once the app has handled the key.
        queue.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self else { return }
            let caret = Self.caretRect()
            self.lock.lock(); defer { self.lock.unlock() }
            var event = KeyEvent(t: now)
            if let c = caret {
                let n = self.normalized(CGPoint(x: c.midX, y: c.midY), in: self.contentRect)
                if (-0.02...1.02).contains(n.x) && (-0.02...1.02).contains(n.y) { (event.x, event.y) = (n.x, n.y) }
            }
            self.log.keys.append(event)
        }
    }

    private static let keyNames: [UInt16: String] = [
        36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "Esc", 76: "⌤", 117: "⌦",
        123: "←", 124: "→", 125: "↓", 126: "↑", 115: "↖", 119: "↘", 116: "⇞", 121: "⇟",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12",
    ]

    /// "⌘⇧S"-style label for shortcuts (⌘ or ⌃ held, or Esc / function keys); nil for typing.
    static func shortcutLabel(_ e: NSEvent) -> String? {
        let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let name = keyNames[e.keyCode]
        let standalone = e.keyCode == 53 || (name?.hasPrefix("F") ?? false)
        guard f.contains(.command) || f.contains(.control) || standalone else { return nil }
        var s = ""
        if f.contains(.control) { s += "⌃" }
        if f.contains(.option) { s += "⌥" }
        if f.contains(.shift) { s += "⇧" }
        if f.contains(.command) { s += "⌘" }
        guard let key = name ?? e.charactersIgnoringModifiers?.uppercased(), !key.isEmpty,
              key.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return s + key
    }

    /// The focused text caret in global coordinates (points, top-left origin), via Accessibility.
    static func caretRect() -> CGRect? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.05)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let element = focused, CFGetTypeID(element) == AXUIElementGetTypeID() else { return nil }
        let el = element as! AXUIElement
        var range: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &range) == .success,
              let r = range else { return nil }
        var bounds: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, kAXBoundsForRangeParameterizedAttribute as CFString, r, &bounds) == .success,
              let b = bounds, CFGetTypeID(b) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(b as! AXValue, .cgRect, &rect), rect.origin != .zero, rect.height > 0 else { return nil }
        return rect
    }

    /// Main thread: detects the current system cursor image and stores new shapes.
    private func sampleShape() {
        guard let cursor = NSCursor.currentSystem else { return }
        let image = cursor.image
        guard let tiff = image.tiffRepresentation else { return }
        var hasher = Hasher()
        hasher.combine(tiff)
        hasher.combine(cursor.hotSpot.x)
        hasher.combine(cursor.hotSpot.y)
        let key = hasher.finalize()

        var id = shapeIDs[key]
        if id == nil, let dir = cursorsDir {
            let newID = shapeIDs.count
            let file = "cursor-\(newID).png"
            if let png = Self.renderPNG(image, scale: 3) {
                try? png.write(to: dir.appendingPathComponent(file))
                shapeIDs[key] = newID
                id = newID
                lock.lock()
                log.shapes.append(CursorShape(id: newID, file: file, hotX: cursor.hotSpot.x, hotY: cursor.hotSpot.y,
                                              width: image.size.width, height: image.size.height))
                lock.unlock()
            }
        }
        lock.lock(); currentShape = id ?? -1; lock.unlock()
    }

    static func renderPNG(_ image: NSImage, scale: CGFloat) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ceil(size.width * scale)),
                                         pixelsHigh: Int(ceil(size.height * scale)), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    static func windowFrame(_ id: CGWindowID) -> CGRect? {
        guard let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
              let bounds = info.first?[kCGWindowBounds as String] as? NSDictionary
        else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }
}
