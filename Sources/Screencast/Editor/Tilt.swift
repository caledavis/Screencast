import CoreImage
import CoreGraphics

/// The 3D look: the framed window turned and tilted in perspective, then scaled to fit
/// the space it had when flat. Rotating a plane and projecting it is a homography, so
/// `project` maps any flat canvas point exactly where Core Image's perspective warp puts it.
struct Tilt {
    private let center: CGPoint
    private var fit: CGFloat = 1
    private var shift = CGPoint.zero
    private let cy: CGFloat, sy: CGFloat, cp: CGFloat, sp: CGFloat
    private let distance: CGFloat

    /// `fit` scales the projected quad (default: just fits `rect`'s bounds). When the angles
    /// change over time, pass one fixed `fit` for every frame: re-fitting each frame makes the
    /// size kink whenever the limiting edge switches. The quad is centred on its corners'
    /// centroid, which (unlike its bounding box) moves smoothly with the angles.
    init(rect: CGRect, turn: Double, tilt: Double, fit: CGFloat? = nil) {
        center = CGPoint(x: rect.midX, y: rect.midY)
        let yaw = CGFloat(turn) * .pi / 180, pitch = CGFloat(tilt) * .pi / 180
        cy = cos(yaw); sy = sin(yaw); cp = cos(pitch); sp = sin(pitch)
        distance = 1.9 * max(rect.width, rect.height)
        let pts = Self.corners(rect).map { raw($0) }
        let xs = pts.map(\.x), ys = pts.map(\.y)
        let f = fit ?? min(1, rect.width / (xs.max()! - xs.min()!), rect.height / (ys.max()! - ys.min()!))
        self.fit = f
        shift = CGPoint(x: -f * xs.reduce(0, +) / 4, y: -f * ys.reduce(0, +) / 4)
    }

    /// The scale that fits this pose's projected quad inside the flat rect.
    var naturalFit: CGFloat { fit }

    /// Rotated and projected offset from the centre, before fitting.
    private func raw(_ p: CGPoint) -> CGPoint {
        let x = p.x - center.x, y = p.y - center.y
        // Turn about the vertical axis (positive: right side moves away),
        // then tilt about the horizontal axis (positive: top leans back).
        let x1 = x * cy, z1 = -x * sy
        let y2 = y * cp + z1 * sp, z2 = -y * sp + z1 * cp
        let k = distance / (distance - z2)
        return CGPoint(x: x1 * k, y: y2 * k)
    }

    func project(_ p: CGPoint) -> CGPoint {
        let r = raw(p)
        return CGPoint(x: center.x + shift.x + fit * r.x, y: center.y + shift.y + fit * r.y)
    }

    /// The flat point that `project` maps to screen point `s` (the inverse homography), or nil
    /// if `s` is beyond the plane's horizon.
    func unproject(_ s: CGPoint) -> CGPoint? {
        let rx = (s.x - center.x - shift.x) / fit, ry = (s.y - center.y - shift.y) / fit
        // Plane axes after rotation (see `raw`): x → a, y → b.
        let ax = cy, ay = -sy * sp, az = -sy * cp
        let bx: CGFloat = 0, by = cp, bz = -sp
        let d = distance
        // r = P.xy · d / (d − P.z) with P = x·a + y·b, which is linear in (x, y).
        let a11 = d * ax + rx * az, a12 = d * bx + rx * bz
        let a21 = d * ay + ry * az, a22 = d * by + ry * bz
        let det = a11 * a22 - a12 * a21
        guard abs(det) > 1e-9 else { return nil }
        let x = (rx * d * a22 - a12 * ry * d) / det
        let y = (a11 * ry * d - a21 * rx * d) / det
        guard x * az + y * bz < d * 0.98 else { return nil }   // must be in front of the camera
        return CGPoint(x: center.x + x, y: center.y + y)
    }

    /// Warps `image`, a region of the plane, into perspective. `flat` is the region in flat
    /// canvas coordinates; the image itself is in the space after the affine `zoom` (so a
    /// zoomed scene is sampled at full resolution). The output covers all of the warped
    /// region (unlike CIPerspectiveTransformWithExtent, which crops to the reference quad).
    func warp(_ image: CIImage, flat: CGRect, zoom: CGAffineTransform = .identity) -> CIImage {
        let q = Self.corners(flat).map { project($0).applying(zoom) }
        return image.cropped(to: flat.applying(zoom)).applyingFilter("CIPerspectiveTransform", parameters: [
            "inputTopLeft": CIVector(cgPoint: q[0]),
            "inputTopRight": CIVector(cgPoint: q[1]),
            "inputBottomRight": CIVector(cgPoint: q[2]),
            "inputBottomLeft": CIVector(cgPoint: q[3]),
        ])
    }

    /// Top-left, top-right, bottom-right, bottom-left (Core Image space, y up).
    static func corners(_ r: CGRect) -> [CGPoint] {
        [CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY),
         CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.minX, y: r.minY)]
    }
}
