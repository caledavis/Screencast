import AppKit
import ApplicationServices

/// Resizes / moves other apps' windows through the Accessibility API.
enum WindowResizer {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// Recommended window size for a target video format: the export frame minus the
    /// background padding on every side, converted to points for the window's screen so
    /// the capture has (at least) as many pixels as the export needs. Scaled down,
    /// keeping its shape, if it doesn't fit on screen.
    static func recommendedSize(for format: VideoFormat, source: CaptureSource,
                                padding: Double = EditSettings().padding, margin: CGFloat = 24) -> (size: CGSize, fitted: Bool) {
        let out = format.outputSize
        let pad = CGFloat(padding) * min(out.width, out.height)
        let screen = ScreenGeometry.screen(containing: source.frame)
        let scale = screen?.backingScaleFactor ?? 2
        var w = (out.width - 2 * pad) / scale
        var h = (out.height - 2 * pad) / scale
        var fitted = false
        if let vf = screen?.cgVisibleFrame {
            let k = min(1, (vf.width - margin * 2) / w, (vf.height - margin * 2) / h)
            if k < 1 { w *= k; h *= k; fitted = true }
        }
        return (CGSize(width: w.rounded(), height: h.rounded()), fitted)
    }

    /// Resizes the window; returns the resulting frame (CG coordinates).
    @discardableResult
    static func resize(_ source: CaptureSource, to size: CGSize, center: Bool) throws -> CGRect {
        guard isTrusted else {
            requestTrust()
            throw Failure(errorDescription: "Allow Accessibility access for Screencast in System Settings → Privacy & Security, then try again.")
        }
        guard let window = axWindow(for: source) else {
            throw Failure(errorDescription: "Couldn’t find that window through Accessibility.")
        }
        let screen = ScreenGeometry.screen(containing: source.frame)?.cgVisibleFrame ?? source.frame
        let w = min(size.width, screen.width), h = min(size.height, screen.height)
        var origin = source.frame.origin
        if center {
            origin = CGPoint(x: screen.midX - w / 2, y: screen.midY - h / 2)
        } else {
            origin.x = min(max(origin.x, screen.minX), screen.maxX - w)
            origin.y = min(max(origin.y, screen.minY), screen.maxY - h)
        }
        // Size → position → size: some apps clamp the size against the current position.
        setSize(window, CGSize(width: w, height: h))
        setPosition(window, origin)
        setSize(window, CGSize(width: w, height: h))
        guard let result = frame(of: window) else { return CGRect(origin: origin, size: CGSize(width: w, height: h)) }
        if abs(result.width - w) > 2 || abs(result.height - h) > 2 {
            throw Failure(errorDescription: "The app limited the window to \(Int(result.width)) × \(Int(result.height)) pt.")
        }
        return result
    }

    static func bringToFront(_ source: CaptureSource) {
        if let pid = source.pid { NSRunningApplication(processIdentifier: pid)?.activate() }
        if isTrusted, let w = axWindow(for: source) {
            AXUIElementPerformAction(w, kAXRaiseAction as CFString)
        }
    }

    // MARK: AX helpers

    static func axWindow(for source: CaptureSource) -> AXUIElement? {
        guard let pid = source.pid else { return nil }
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        var best: (AXUIElement, CGFloat)?
        for w in windows {
            guard let f = frame(of: w) else { continue }
            var score = abs(f.minX - source.frame.minX) + abs(f.minY - source.frame.minY)
                + abs(f.width - source.frame.width) + abs(f.height - source.frame.height)
            if title(of: w) == source.title { score -= 40 }
            if best == nil || score < best!.1 { best = (w, score) }
        }
        return best?.0
    }

    static func frame(of w: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?, sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(posRef as! AXValue, .cgPoint, &p)
        AXValueGetValue(sizeRef as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }

    private static func title(of w: AXUIElement) -> String? {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &v)
        return v as? String
    }

    private static func setSize(_ w: AXUIElement, _ size: CGSize) {
        var s = size
        if let v = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, v) }
    }

    private static func setPosition(_ w: AXUIElement, _ point: CGPoint) {
        var p = point
        if let v = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) }
    }
}
