import AppKit
import ScreenCaptureKit

struct CaptureSource: Identifiable, Hashable {
    let id: String
    let kind: SourceKind
    let title: String
    let appName: String
    /// Frame in global CoreGraphics coordinates (points, origin top-left of the main display).
    let frame: CGRect
    let displayID: CGDirectDisplayID?
    let windowID: CGWindowID?
    let pid: pid_t?

    var icon: NSImage? {
        if let pid, let app = NSRunningApplication(processIdentifier: pid) { return app.icon }
        return NSImage(systemSymbolName: "display", accessibilityDescription: nil)
    }

    var sizeLabel: String { "\(Int(frame.width)) × \(Int(frame.height)) pt" }
}

@MainActor
final class SourceStore: ObservableObject {
    @Published var displays: [CaptureSource] = []
    @Published var windows: [CaptureSource] = []
    @Published var error: String?

    private var scWindows: [String: SCWindow] = [:]
    private var scDisplays: [String: SCDisplay] = [:]

    func source(id: String?) -> CaptureSource? {
        guard let id else { return nil }
        return (windows + displays).first { $0.id == id }
    }

    func refresh() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let myPID = getpid()
            scDisplays = Dictionary(uniqueKeysWithValues: content.displays.map { ("d\($0.displayID)", $0) })
            scWindows = Dictionary(uniqueKeysWithValues: content.windows.map { ("w\($0.windowID)", $0) })
            displays = content.displays.enumerated().map { i, d in
                let name = NSScreen.screens.first { $0.displayID == d.displayID }?.localizedName ?? "Display \(i + 1)"
                return CaptureSource(id: "d\(d.displayID)", kind: .display, title: name, appName: "Display",
                                     frame: d.frame, displayID: d.displayID, windowID: nil, pid: nil)
            }
            windows = content.windows.compactMap { w in
                guard w.windowLayer == 0, w.frame.width >= 120, w.frame.height >= 80,
                      let app = w.owningApplication, app.processID != myPID,
                      !app.applicationName.isEmpty else { return nil }
                let title = (w.title?.isEmpty == false) ? w.title! : app.applicationName
                return CaptureSource(id: "w\(w.windowID)", kind: .window, title: title, appName: app.applicationName,
                                     frame: w.frame, displayID: nil, windowID: w.windowID, pid: app.processID)
            }
            .sorted { ($0.appName, $0.title) < ($1.appName, $1.title) }
            error = nil
        } catch {
            self.error = "Couldn’t list screens and windows. Grant Screen Recording permission in System Settings → Privacy & Security, then relaunch.\n(\(error.localizedDescription))"
        }
    }

    /// Live still of a source (cursor hidden), for the preview stage.
    func thumbnail(for id: String, maxPixels: CGFloat = 1400) async -> CGImage? {
        let filter: SCContentFilter
        if let w = scWindows[id] {
            filter = SCContentFilter(desktopIndependentWindow: w)
        } else if let d = scDisplays[id] {
            filter = SCContentFilter(display: d, excludingApplications: [], exceptingWindows: [])
        } else { return nil }
        let size = filter.contentRect.size
        guard size.width > 0, size.height > 0 else { return nil }
        let k = min(maxPixels / max(size.width, size.height), CGFloat(filter.pointPixelScale))
        let config = SCStreamConfiguration()
        config.width = Int(size.width * k)
        config.height = Int(size.height * k)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.shouldBeOpaque = false
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// Screen frame in global CoreGraphics coordinates (top-left origin).
    var cgFrame: CGRect { ScreenGeometry.toCG(frame) }
    var cgVisibleFrame: CGRect { ScreenGeometry.toCG(visibleFrame) }
}

enum ScreenGeometry {
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    /// Converts between Cocoa (bottom-left) and CoreGraphics (top-left) global rects. Symmetric.
    static func toCG(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    static func toCocoa(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: primaryHeight - p.y) }

    static func screen(containing cgRect: CGRect) -> NSScreen? {
        NSScreen.screens.max { a, b in
            area(a.cgFrame.intersection(cgRect)) < area(b.cgFrame.intersection(cgRect))
        } ?? NSScreen.main
    }

    private static func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }
}
