import AppKit
import CoreImage
import CoreText

/// On-screen shortcut display ("⌘ ⇧ S" keycaps in a dark pill near the bottom of the frame).
/// Drawn in screen space after the camera, so it never zooms, tilts or blurs.
struct KeyOverlay {
    struct Item { var t: Double; var end: Double; var label: String; var count: Int; var fadeIn: Bool; var fadeOut: Bool }

    static let hold = 1.5          // seconds a shortcut stays up
    static let repeatGap = 1.0     // same shortcut again within this → "×2"
    private static let fadeInTime = 0.12, fadeOutTime = 0.35

    let items: [Item]

    init(keys: [KeyEvent]) {
        var items: [Item] = []
        for k in keys {
            guard let label = k.label else { continue }
            if var last = items.last, k.t - last.t < Self.hold {
                // The new shortcut replaces the current one without a fade.
                last.end = k.t
                last.fadeOut = false
                items[items.count - 1] = last
                let count = last.label == label && k.t - last.t < Self.repeatGap ? last.count + 1 : 1
                items.append(Item(t: k.t, end: k.t + Self.hold, label: label, count: count, fadeIn: false, fadeOut: true))
            } else {
                items.append(Item(t: k.t, end: k.t + Self.hold, label: label, count: 1, fadeIn: true, fadeOut: true))
            }
        }
        self.items = items
    }

    /// The item showing at `t`, with its opacity and a small "pop" scale.
    func state(at t: Double) -> (item: Item, alpha: Double, scale: Double)? {
        guard let i = items.lastIndex(where: { $0.t <= t }), t < items[i].end else { return nil }
        let it = items[i]
        var a = 1.0, scale = 1.0
        if it.fadeIn {
            let u = min(1, (t - it.t) / Self.fadeInTime)
            a = CursorTimeline.smoothstep(u)
            scale = 0.92 + 0.08 * CursorTimeline.smoothstep(u)
        }
        if it.fadeOut { a *= CursorTimeline.smoothstep(min(1, (it.end - t) / Self.fadeOutTime)) }
        return (it, a, scale)
    }

    // MARK: - Drawing

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: CGImage] = [:]

    /// "⌘⇧S" → ["⌘", "⇧", "S"].
    static func tokens(_ label: String) -> [String] {
        var out: [String] = []
        var rest = Substring(label)
        while let f = rest.first, "⌃⌥⇧⌘".contains(f) { out.append(String(f)); rest = rest.dropFirst() }
        if !rest.isEmpty { out.append(String(rest)) }
        return out
    }

    /// The pill for a label, `height` pixels tall (cached).
    static func image(label: String, count: Int, height: CGFloat) -> CGImage? {
        let h = max(12, height.rounded())
        let key = "\(label)|\(count)|\(h)"
        lock.lock(); defer { lock.unlock() }
        if let img = cache[key] { return img }

        let pad = h * 0.2, capH = h - 2 * pad, gap = h * 0.1
        let font = NSFont.systemFont(ofSize: capH * 0.56, weight: .semibold) as CTFont
        let small = NSFont.systemFont(ofSize: capH * 0.42, weight: .semibold) as CTFont
        func line(_ s: String, _ f: CTFont, _ alpha: CGFloat) -> CTLine {
            CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [
                .font: f, .foregroundColor: CGColor(gray: 1, alpha: alpha),
            ]))
        }
        let caps = tokens(label).map { tok -> (CTLine, CGFloat) in
            let l = line(tok, font, 1)
            let w = CTLineGetTypographicBounds(l, nil, nil, nil)
            return (l, max(capH, CGFloat(w) + capH * 0.56))
        }
        let countLine = count > 1 ? line("×\(count)", small, 0.7) : nil
        let countW = countLine.map { CGFloat(CTLineGetTypographicBounds($0, nil, nil, nil)) + gap * 1.5 } ?? 0
        let width = pad * 2 + caps.reduce(0) { $0 + $1.1 } + gap * CGFloat(max(0, caps.count - 1)) + countW
        let margin = (h * 0.35).rounded()   // room for the shadow
        let W = Int(width + 2 * margin), H = Int(h + 2 * margin)
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let pill = CGRect(x: margin, y: margin, width: width, height: h)
        ctx.setShadow(offset: CGSize(width: 0, height: -h * 0.06), blur: h * 0.3, color: CGColor(gray: 0, alpha: 0.35))
        ctx.addPath(CGPath(roundedRect: pill, cornerWidth: h * 0.3, cornerHeight: h * 0.3, transform: nil))
        ctx.setFillColor(CGColor(gray: 0.1, alpha: 0.93))
        ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.addPath(CGPath(roundedRect: pill.insetBy(dx: 0.5, dy: 0.5), cornerWidth: h * 0.3, cornerHeight: h * 0.3, transform: nil))
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.12))
        ctx.setLineWidth(1)
        ctx.strokePath()

        var x = pill.minX + pad
        for (l, w) in caps {
            let cap = CGRect(x: x, y: pill.minY + pad, width: w, height: capH)
            let r = capH * 0.2
            ctx.addPath(CGPath(roundedRect: cap, cornerWidth: r, cornerHeight: r, transform: nil))
            ctx.setFillColor(CGColor(gray: 1, alpha: 0.13))
            ctx.fillPath()
            ctx.addPath(CGPath(roundedRect: cap.insetBy(dx: 0.5, dy: 0.5), cornerWidth: r, cornerHeight: r, transform: nil))
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.16))
            ctx.strokePath()
            draw(l, centeredIn: cap, ctx)
            x += w + gap
        }
        if let countLine {
            draw(countLine, centeredIn: CGRect(x: x - gap * 0.5, y: pill.minY, width: countW, height: h), ctx)
        }
        let img = ctx.makeImage()
        cache[key] = img
        return img
    }

    private static func draw(_ line: CTLine, centeredIn r: CGRect, _ ctx: CGContext) {
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let w = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        ctx.textPosition = CGPoint(x: r.midX - w / 2, y: r.midY - (ascent - descent) / 2)
        CTLineDraw(line, ctx)
    }
}
