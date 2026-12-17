import CoreGraphics
import CoreImage
import Foundation

/// A hand-painted loop around a highlight's oval, like circling something with a marker.
/// It starts at the upper right, goes once around (a little past where it started, so the
/// ends overlap) with a slight wobble and spiral, and thins out at both ends like a brush.
/// Painted on along the stroke at the start of the highlight, and wiped off along the same
/// path at the end.
enum BrushLoop {
    static let segments = 260

    /// Paint-on and wipe-off times for a highlight of `length` seconds.
    static func timing(length: Double) -> (on: Double, off: Double) {
        (min(0.7, length * 0.35), min(0.45, length * 0.25))
    }

    /// The painted part of the stroke at `t`: from `from` to `to` along it (0...1).
    static func visible(_ h: Highlight, at t: Double) -> (from: Double, to: Double)? {
        let (on, off) = timing(length: h.end - h.start)
        let p = min(max((t - h.start) / max(on, 0.001), 0), 1)
        let q = min(max((t - (h.end - off)) / max(off, 0.001), 0), 1)
        let to = 1 - pow(1 - p, 3)                                       // eases out: a confident stroke
        let from = q < 0.5 ? 4 * q * q * q : 1 - pow(-2 * q + 2, 3) / 2  // eases in and out
        return to - from > 0.002 ? (from, to) : nil
    }

    /// The stroke's centre line, in the coordinates of `rect` (y up), and its thickness at
    /// each point (0...1, multiplied by the brush width).
    static func path(_ rect: CGRect, seed: Int) -> [(p: CGPoint, w: Double)] {
        var rng = SplitMix(seed: UInt64(seed))
        let phase1 = rng.unit() * 2 * .pi, phase2 = rng.unit() * 2 * .pi, phase3 = rng.unit() * 2 * .pi
        let tilt = (rng.unit() - 0.5) * 0.12
        let start = 0.3 * .pi + (rng.unit() - 0.5) * 0.3
        let turns = 1.1 + rng.unit() * 0.06
        // A little outside the box, so the loop goes around what's in it.
        let a = rect.width / 2 * 1.1, b = rect.height / 2 * 1.14
        let c = CGPoint(x: rect.midX, y: rect.midY)
        return (0...segments).map { i in
            let u = Double(i) / Double(segments)
            let th = start + u * turns * 2 * .pi                         // anticlockwise on screen
            let k = 1 + 0.06 * (0.5 - u) + 0.022 * sin(3 * th + phase1) + 0.012 * sin(5 * th + phase2)
            let x = a * k * cos(th), y = b * k * sin(th)
            let p = CGPoint(x: c.x + x * cos(tilt) - y * sin(tilt), y: c.y + x * sin(tilt) + y * cos(tilt))
            // Brush pressure: lands thin, full through the stroke, lifts off thinner.
            let land = smooth(min(u / 0.07, 1)), lift = smooth(min((1 - u) / 0.14, 1))
            let w = (0.3 + 0.7 * land) * (0.25 + 0.75 * lift) * (1 + 0.07 * sin(u * 11 + phase3))
            return (p, w)
        }
    }

    /// The painted loop for `h` at `t` over a source image covering `ext`, or nil when none of
    /// it shows (or no oval has been drawn yet).
    static func image(_ h: Highlight, at t: Double, in ext: CGRect, color: RGBA, size: Double) -> CIImage? {
        guard let r = h.rect, let (from, to) = visible(h, at: t) else { return nil }
        let width = max(3, 0.011 * min(ext.width, ext.height) * size)
        let points = path(CGRect(x: ext.minX + r.x * ext.width, y: ext.minY + (1 - r.y - r.h) * ext.height,
                                 width: r.w * ext.width, height: r.h * ext.height), seed: h.seed)
        let bounds = points.reduce(CGRect.null) { $0.union(CGRect(origin: $1.p, size: .zero)) }
            .insetBy(dx: -width * 1.5, dy: -width * 1.5).integral.intersection(ext.insetBy(dx: -width, dy: -width))
        guard !bounds.isEmpty, bounds.width < 16_384, bounds.height < 16_384 else { return nil }

        let W = Int(bounds.width), H = Int(bounds.height)
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.translateBy(x: -bounds.minX, y: -bounds.minY)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setStrokeColor(CGColor(srgbRed: color.r, green: color.g, blue: color.b, alpha: 1))
        // Short segments, each at its own thickness; round caps join them into one stroke.
        let n = Double(segments)
        for i in 0..<segments {
            let u0 = Double(i) / n, u1 = Double(i + 1) / n
            guard u1 > from, u0 < to else { continue }
            func at(_ u: Double) -> CGPoint {
                let f = min(max(u * n - Double(i), 0), 1)
                let a = points[i].p, b = points[i + 1].p
                return CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)
            }
            ctx.setLineWidth(width * (points[i].w + points[i + 1].w) / 2)
            ctx.move(to: at(max(u0, from)))
            ctx.addLine(to: at(min(u1, to)))
            ctx.strokePath()
        }
        guard let cg = ctx.makeImage() else { return nil }
        var img = CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: bounds.minX, y: bounds.minY))
        // Drawn opaque (so overlapping caps don't darken), then given the paint's opacity.
        if color.a < 0.999 {
            img = img.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(color.a))])
        }
        return img
    }

    private static func smooth(_ x: Double) -> Double { x * x * (3 - 2 * x) }

    /// Small deterministic random numbers, so a loop looks the same every frame and export.
    private struct SplitMix {
        var state: UInt64
        init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
        mutating func unit() -> Double {
            state = state &+ 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z = z ^ (z >> 31)
            return Double(z >> 11) / Double(1 << 53)
        }
    }
}
