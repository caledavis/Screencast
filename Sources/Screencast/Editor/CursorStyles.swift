import CoreGraphics
import Foundation

enum CursorStyle: String, Codable, CaseIterable, Identifiable {
    case system = "System"          // the real cursors as recorded (I-beams, hands…)
    case arrow = "Arrow"
    case whiteArrow = "White Arrow"
    case rounded = "Rounded"
    case dot = "Dot"
    case ring = "Ring"
    var id: String { rawValue }
}

enum ClickEffect: String, Codable, CaseIterable, Identifiable {
    case ripple = "Ripple"
    case pulse = "Pulse"
    case doubleRing = "Double Ring"
    case glow = "Glow"
    case burst = "Burst"
    case confetti = "Confetti"
    case none = "None"
    var id: String { rawValue }

    /// Unknown names (e.g. effects that were removed) fall back to Ripple instead of
    /// failing to load the whole project.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ClickEffect(rawValue: raw) ?? .ripple
    }

    /// How long the effect lasts (seconds).
    var duration: Double {
        switch self {
        case .ripple: 0.5
        case .pulse: 0.45
        case .doubleRing: 0.65
        case .glow: 0.6
        case .burst: 0.42
        case .confetti: 1.1
        case .none: 0
        }
    }
}

/// Bitmap cursor art: image, hotspot (pixels from top-left) and height in points.
struct SpriteArt {
    let image: CGImage
    let hotspot: CGPoint
    let pointHeight: CGFloat
}

/// Vector-drawn cursor styles and click-effect sprites (white; tinted at render time).
enum Art {
    private static let scale: CGFloat = 4

    static func cursor(_ style: CursorStyle) -> SpriteArt {
        switch style {
        case .system, .arrow: arrow
        case .whiteArrow: whiteArrow
        case .rounded: rounded
        case .dot: dot
        case .ring: ring
        }
    }

    static func effect(_ e: ClickEffect) -> CGImage {
        switch e {
        case .pulse: disc
        case .glow: softDisc
        case .doubleRing: thinRing
        case .burst: burst
        case .confetti: confettiPiece
        default: ripple
        }
    }

    // MARK: Cursors

    private static let arrowPoints: [(CGFloat, CGFloat)] =
        [(0, 0), (0, 17), (4.2, 13.2), (7, 19.6), (9.6, 18.5), (6.9, 12.2), (12.4, 12.2)]

    private static let arrow = arrowArt(fill: 0, stroke: 1)
    private static let whiteArrow = arrowArt(fill: 1, stroke: 0)

    private static func arrowArt(fill: CGFloat, stroke: CGFloat) -> SpriteArt {
        let size = CGSize(width: 22, height: 28), origin = CGPoint(x: 4, y: 3)
        let img = draw(size) { ctx in
            let path = CGMutablePath()
            path.addLines(between: arrowPoints.map { CGPoint(x: $0.0 + origin.x, y: $0.1 + origin.y) })
            path.closeSubpath()
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 2.5, color: CGColor(gray: 0, alpha: 0.45))
            ctx.setLineJoin(.round)
            ctx.addPath(path)
            ctx.setStrokeColor(CGColor(gray: stroke, alpha: 1))
            ctx.setLineWidth(2.4)
            ctx.strokePath()
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.addPath(path)
            ctx.setFillColor(CGColor(gray: fill, alpha: 1))
            ctx.fillPath()
        }
        return SpriteArt(image: img, hotspot: CGPoint(x: origin.x * scale, y: origin.y * scale), pointHeight: size.height)
    }

    /// Modern pointer: a rounded, slightly fuller triangle.
    private static let rounded: SpriteArt = {
        let size = CGSize(width: 26, height: 32), o = CGPoint(x: 4, y: 3)
        let img = draw(size) { ctx in
            let tip = CGPoint(x: o.x, y: o.y)
            let left = CGPoint(x: o.x + 0.5, y: o.y + 23.4)
            let right = CGPoint(x: o.x + 16.6, y: o.y + 17)
            let notch = CGPoint(x: o.x + 6.7, y: o.y + 17.5)
            let path = CGMutablePath()
            path.move(to: CGPoint(x: (tip.x + left.x) / 2, y: (tip.y + left.y) / 2))
            path.addArc(tangent1End: left, tangent2End: notch, radius: 2.2)
            path.addArc(tangent1End: notch, tangent2End: right, radius: 1.5)
            path.addArc(tangent1End: right, tangent2End: tip, radius: 2.2)
            path.addArc(tangent1End: tip, tangent2End: left, radius: 1.6)
            path.closeSubpath()
            ctx.setShadow(offset: CGSize(width: 0, height: -1.5), blur: 4, color: CGColor(gray: 0, alpha: 0.4))
            ctx.addPath(path)
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
            ctx.setLineWidth(2.6)
            ctx.setLineJoin(.round)
            ctx.strokePath()
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.addPath(path)
            ctx.setFillColor(CGColor(gray: 0.08, alpha: 1))
            ctx.fillPath()
        }
        return SpriteArt(image: img, hotspot: CGPoint(x: (o.x + 0.6) * scale, y: (o.y + 0.8) * scale), pointHeight: size.height)
    }()

    private static let dot: SpriteArt = {
        let size = CGSize(width: 24, height: 24)
        let img = draw(size) { ctx in
            let r = CGRect(x: 4, y: 4, width: 16, height: 16)
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 3, color: CGColor(gray: 0, alpha: 0.4))
            ctx.setFillColor(CGColor(gray: 0.08, alpha: 0.82))
            ctx.fillEllipse(in: r)
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
            ctx.setLineWidth(2)
            ctx.strokeEllipse(in: r)
        }
        return SpriteArt(image: img, hotspot: CGPoint(x: 12 * scale, y: 12 * scale), pointHeight: size.height)
    }()

    private static let ring: SpriteArt = {
        let size = CGSize(width: 30, height: 30)
        let img = draw(size) { ctx in
            let r = CGRect(x: 5, y: 5, width: 20, height: 20)
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 3, color: CGColor(gray: 0, alpha: 0.45))
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
            ctx.setLineWidth(3)
            ctx.strokeEllipse(in: r)
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.setStrokeColor(CGColor(gray: 0.1, alpha: 0.9))
            ctx.setLineWidth(1.2)
            ctx.strokeEllipse(in: r)
            ctx.setFillColor(CGColor(gray: 0.1, alpha: 0.9))
            ctx.fillEllipse(in: CGRect(x: 13.6, y: 13.6, width: 2.8, height: 2.8))
        }
        return SpriteArt(image: img, hotspot: CGPoint(x: 15 * scale, y: 15 * scale), pointHeight: size.height)
    }()

    // MARK: Click effects (256 px, white)

    private static let ripple = bitmap(256) { ctx in
        let r = CGRect(x: 14, y: 14, width: 228, height: 228)
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.28))
        ctx.fillEllipse(in: r)
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
        ctx.setLineWidth(14)
        ctx.strokeEllipse(in: r)
    }

    private static let disc = bitmap(256) { ctx in
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 6, y: 6, width: 244, height: 244))
    }

    /// One piece of confetti (white; tinted per particle).
    private static let confettiPiece = bitmap(width: 40, height: 24) { ctx in
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.addPath(CGPath(roundedRect: CGRect(x: 2, y: 2, width: 36, height: 20), cornerWidth: 5, cornerHeight: 5, transform: nil))
        ctx.fillPath()
    }

    private static let thinRing = bitmap(256) { ctx in
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
        ctx.setLineWidth(9)
        ctx.strokeEllipse(in: CGRect(x: 10, y: 10, width: 236, height: 236))
    }

    private static let softDisc = bitmap(256) { ctx in
        let colors = [CGColor(gray: 1, alpha: 0.95), CGColor(gray: 1, alpha: 0.55), CGColor(gray: 1, alpha: 0)] as CFArray
        let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: colors, locations: [0, 0.55, 1])!
        ctx.drawRadialGradient(g, startCenter: CGPoint(x: 128, y: 128), startRadius: 0,
                               endCenter: CGPoint(x: 128, y: 128), endRadius: 128, options: [])
    }

    private static let burst = bitmap(256) { ctx in
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
        ctx.setLineWidth(18)
        ctx.setLineCap(.round)
        for i in 0..<8 {
            let a = Double(i) / 8 * 2 * .pi
            let (c, s) = (CGFloat(cos(a)), CGFloat(sin(a)))
            ctx.move(to: CGPoint(x: 128 + c * 66, y: 128 + s * 66))
            ctx.addLine(to: CGPoint(x: 128 + c * 118, y: 128 + s * 118))
        }
        ctx.strokePath()
    }

    // MARK: Drawing helpers

    /// Draws in points with a top-left origin at `scale`×.
    private static func draw(_ size: CGSize, _ body: (CGContext) -> Void) -> CGImage {
        bitmap(width: Int(size.width * scale), height: Int(size.height * scale)) { ctx in
            ctx.translateBy(x: 0, y: size.height * scale)
            ctx.scaleBy(x: scale, y: -scale)
            body(ctx)
        }
    }

    private static func bitmap(_ side: Int, _ body: (CGContext) -> Void) -> CGImage {
        bitmap(width: side, height: side, body)
    }

    private static func bitmap(width: Int, height: Int, _ body: (CGContext) -> Void) -> CGImage {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        body(ctx)
        return ctx.makeImage()!
    }
}

/// Small deterministic random generator, so effects look identical in preview and export.
struct SplitMix {
    private var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 &+ 0x1234_5678 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in 0..<1.
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
}
