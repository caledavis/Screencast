import AppKit
import ScreenCaptureKit

/// Window recordings with "Include popups": instead of capturing the one window on its own,
/// capture the window's whole display, showing only that window plus the app's windows in
/// front of it (dialogs, alerts, menus, popovers, open/save panels), wherever they open on
/// that display. Everything else is transparent. The window's position and each popup's are
/// logged, so the editor can lay the video out around the window and zoom out to show popups.
enum AppWindows {
    struct Entry: Equatable {
        var id: CGWindowID
        /// Global CG points.
        var frame: CGRect
    }

    /// What to capture right now: the main window's frame (global CG points) and the app's
    /// windows in front of it on the display, front to back.
    struct Snapshot: Equatable {
        var frame: CGRect
        var above: [Entry]
        var ids: [CGWindowID] { above.map(\.id) }
    }

    /// Bundle IDs of system helpers that draw windows on an app's behalf (open/save panels).
    private static let helperPrefixes = ["com.apple.appkit.xpc.", "com.apple.ViewBridgeAuxiliary"]

    /// Cheap (CGWindowList only), so it can be polled many times a second. Nil once the
    /// main window has closed. `bounds`: the captured display's frame.
    static func snapshot(main: CGWindowID, pid: pid_t, bounds: CGRect) -> Snapshot? {
        guard let frame = InputTracker.windowFrame(main) else { return nil }
        let info = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements], main) as? [[String: Any]] ?? []
        var above: [Entry] = []
        for w in info {
            guard let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let owner = w[kCGWindowOwnerPID as String] as? pid_t,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b),
                  r.intersects(bounds), (w[kCGWindowAlpha as String] as? Double ?? 1) > 0
            else { continue }
            if owner == pid || isHelper(owner) { above.append(Entry(id: id, frame: r)) }
        }
        return Snapshot(frame: frame, above: above)
    }

    private static func isHelper(_ pid: pid_t) -> Bool {
        guard let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return false }
        return helperPrefixes.contains { id.hasPrefix($0) }
    }

    /// The display showing most of `frame`.
    static func display(for frame: CGRect, in content: SCShareableContent) -> SCDisplay? {
        func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }
        return content.displays.max { area($0.frame.intersection(frame)) < area($1.frame.intersection(frame)) }
    }

    /// Filter showing the main window and the snapshot's windows on `display`.
    static func filter(main: SCWindow, snapshot: Snapshot, display: SCDisplay, content: SCShareableContent) -> SCContentFilter {
        let ids = Set(snapshot.ids)
        let windows = [main] + content.windows.filter { ids.contains($0.windowID) }
        return SCContentFilter(display: display, including: windows)
    }

    /// `frame` (global CG points) normalised to `display` (origin top-left).
    static func normalized(_ frame: CGRect, on display: CGRect) -> NormRect {
        NormRect(x: (frame.minX - display.minX) / display.width, y: (frame.minY - display.minY) / display.height,
                 w: frame.width / display.width, h: frame.height / display.height)
    }

    /// `frame` normalised to the window `window` (both global CG points; may reach outside 0...1).
    static func normalized(_ frame: CGRect, toWindow window: CGRect) -> NormRect {
        normalized(frame, on: window)
    }

    /// Logs the window's moves and the popups' lifetimes while recording. Times are host-clock
    /// seconds (the same clock as the capture's frame times).
    struct Log {
        private(set) var window: [WindowSample] = []
        private var open: [CGWindowID: Popup] = [:]
        private var opened: [CGWindowID: Double] = [:]
        private(set) var closed: [Popup] = []
        let display: CGRect

        init(display: CGRect) { self.display = display }

        mutating func note(_ s: Snapshot, at t: Double) {
            let rect = AppWindows.normalized(s.frame, on: display)
            if window.last?.rect != rect { window.append(WindowSample(t: t, rect: rect)) }
            let ids = Set(s.ids)
            for id in open.keys where !ids.contains(id) { close(id, at: t) }
            for e in s.above {
                // Tooltips and other slivers don't need the camera's attention.
                guard e.frame.width >= 40, e.frame.height >= 30 else { continue }
                let r = AppWindows.normalized(e.frame, toWindow: s.frame)
                if var p = open[e.id] {
                    // A popup that moves or grows: frame everywhere it's been.
                    let x0 = min(p.rect.x, r.x), y0 = min(p.rect.y, r.y)
                    let x1 = max(p.rect.x + p.rect.w, r.x + r.w), y1 = max(p.rect.y + p.rect.h, r.y + r.h)
                    p.rect = NormRect(x: x0, y: y0, w: x1 - x0, h: y1 - y0)
                    p.end = t
                    if p.frames?.last?.rect != r { p.frames?.append(WindowSample(t: t, rect: r)) }
                    open[e.id] = p
                } else {
                    open[e.id] = Popup(start: t, end: t, rect: r, frames: [WindowSample(t: t, rect: r)])
                }
            }
        }

        private mutating func close(_ id: CGWindowID, at t: Double) {
            guard var p = open.removeValue(forKey: id) else { return }
            p.end = t
            // Flickers (a menu flashing past, a window being replaced) aren't popups.
            if p.end - p.start >= 0.25 { closed.append(p) }
        }

        /// Everything logged, closing popups still open at `end`.
        mutating func finish(at end: Double) -> (window: [WindowSample], popups: [Popup]) {
            for id in Array(open.keys) { close(id, at: end) }
            return (window, closed.sorted { $0.start < $1.start })
        }
    }
}
