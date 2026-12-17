// Generates Resources/AppIcon.icns. Run: swift Scripts/make-icon.swift
import AppKit

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let iconset = root.appendingPathComponent("build/AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func draw(_ px: Int) -> Data {
    let s = CGFloat(px)
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let inset = s * 0.1
    let body = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let path = CGPath(roundedRect: body, cornerWidth: s * 0.18, cornerHeight: s * 0.18, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.01), blur: s * 0.03, color: CGColor(gray: 0, alpha: 0.35))
    ctx.addPath(path); ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(path); ctx.clip()
    let colors = [CGColor(red: 0.40, green: 0.22, blue: 0.85, alpha: 1), CGColor(red: 0.13, green: 0.45, blue: 0.98, alpha: 1)] as CFArray
    let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: colors, locations: [0, 1])!
    ctx.drawLinearGradient(g, start: CGPoint(x: body.minX, y: body.maxY), end: CGPoint(x: body.maxX, y: body.minY), options: [])
    // Inner "window"
    let win = body.insetBy(dx: s * 0.13, dy: s * 0.2).offsetBy(dx: 0, dy: s * 0.02)
    ctx.addPath(CGPath(roundedRect: win, cornerWidth: s * 0.04, cornerHeight: s * 0.04, transform: nil))
    ctx.setFillColor(CGColor(gray: 1, alpha: 0.95)); ctx.fillPath()
    // Record dot
    ctx.setFillColor(CGColor(red: 1, green: 0.27, blue: 0.27, alpha: 1))
    let r = s * 0.075
    ctx.fillEllipse(in: CGRect(x: win.minX + s * 0.07, y: win.maxY - s * 0.07 - r * 2 + r, width: r * 2, height: r * 2).offsetBy(dx: 0, dy: -r))
    // Cursor arrow
    let a = CGMutablePath()
    let ox = win.midX, oy = win.midY + s * 0.04, u = s * 0.017
    let pts: [(CGFloat, CGFloat)] = [(0, 0), (0, -17), (4.2, -13.2), (7, -19.6), (9.6, -18.5), (6.9, -12.2), (12.4, -12.2)]
    a.addLines(between: pts.map { CGPoint(x: ox + $0.0 * u, y: oy + $0.1 * u) })
    a.closeSubpath()
    ctx.setLineJoin(.round)
    ctx.addPath(a); ctx.setStrokeColor(CGColor(gray: 1, alpha: 1)); ctx.setLineWidth(u * 2.4); ctx.strokePath()
    ctx.addPath(a); ctx.setFillColor(CGColor(gray: 0.05, alpha: 1)); ctx.fillPath()
    ctx.restoreGState()
    return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try! draw(size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try! draw(size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let out = root.appendingPathComponent("Resources/AppIcon.icns")
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", out.path]
try! p.run()
p.waitUntilExit()
print(p.terminationStatus == 0 ? "Wrote \(out.path)" : "iconutil failed")
