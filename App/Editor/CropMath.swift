import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// The geometry behind Crop, without UIKit: tested by scripts/check-editor.swift, used alike by the crop view (as a
// layer transform while the finger moves) and by EditRenderer (for the preview and the saved picture).
//
// Coordinates: pixels of the photo after its 90° turns and mirroring, origin in the centre, y down like the screen.
// 1. Perspective moves a point p to p / (1 + kx·x + ky·y).
// 2. The crop frame sits on that: a centre and half sizes. The photo is turned clockwise by `turn` around the
//    frame's centre; the frame itself stays upright. It may never reach beyond the photo, so there are no empty corners.

struct CropPoint: Equatable {
    var x: Double, y: Double
    init(_ x: Double, _ y: Double) { self.x = x; self.y = y }
    static func + (a: CropPoint, b: CropPoint) -> CropPoint { .init(a.x + b.x, a.y + b.y) }
    static func - (a: CropPoint, b: CropPoint) -> CropPoint { .init(a.x - b.x, a.y - b.y) }
    static func * (a: CropPoint, k: Double) -> CropPoint { .init(a.x * k, a.y * k) }
    func dot(_ o: CropPoint) -> Double { x * o.x + y * o.y }
}

struct CropFrame: Equatable {
    var center = CropPoint(0, 0)
    /// Half width and half height
    var a: Double, b: Double
    /// Clockwise turn of the photo below the frame, in radians
    var turn: Double = 0

    /// The frame's own axes, seen from the photo
    var u: CropPoint { .init(cos(turn), -sin(turn)) }
    var v: CropPoint { .init(sin(turn), cos(turn)) }

    func scaled(_ t: Double) -> CropFrame { CropFrame(center: center, a: a * t, b: b * t, turn: turn) }
    /// The same frame with its edges moved (in its own axes, outwards is positive for right and bottom).
    func moving(left: Double = 0, right: Double = 0, top: Double = 0, bottom: Double = 0) -> CropFrame {
        var f = self
        f.a = max(0, a + (right - left) / 2); f.b = max(0, b + (bottom - top) / 2)
        f.center = center + u * ((left + right) / 2) + v * ((top + bottom) / 2)
        return f
    }
    static func between(_ f: CropFrame, _ g: CropFrame, _ t: Double) -> CropFrame {
        CropFrame(center: f.center + (g.center - f.center) * t, a: f.a + (g.a - f.a) * t, b: f.b + (g.b - f.b) * t, turn: f.turn)
    }
}

/// The photo as an area the frame has to stay in.
struct CropSpace {
    /// How strong ±100 of a perspective slider is
    static let strength = 0.22
    let width: Double, height: Double
    let kx: Double, ky: Double
    /// top left, top right, bottom right, bottom left
    let corners: [CropPoint]
    private let planes: [(n: CropPoint, d: Double)]

    /// `vertical` > 0 narrows the top, `horizontal` > 0 narrows the right side.
    /// `margin`: how far a frame may leave the photo, as part of its sides (Extend and Reframe).
    init(width: Double, height: Double, vertical: Double = 0, horizontal: Double = 0, margin: Double = 0) {
        self.width = width; self.height = height
        let m = max(1, max(width, height) / 2)
        kx = horizontal * Self.strength / m; ky = -vertical * Self.strength / m
        let w = width / 2 * (1 + 2 * margin), h = height / 2 * (1 + 2 * margin), kx = kx, ky = ky
        let c = [CropPoint(-w, -h), .init(w, -h), .init(w, h), .init(-w, h)].map { p in
            p * (1 / (1 + kx * p.x + ky * p.y))
        }
        corners = c
        planes = (0..<4).map { i in
            let e = c[(i + 1) % 4] - c[i], l = max(1e-9, e.dot(e).squareRoot())
            let n = CropPoint(e.y / l, -e.x / l)          // outwards (corners run clockwise on the screen)
            return (n, n.dot(c[i]))
        }
    }

    private func reach(_ n: CropPoint, _ f: CropFrame) -> Double { abs(n.dot(f.u)) * f.a + abs(n.dot(f.v)) * f.b }

    /// How far a frame leaves the photo on each side (top, right, bottom, left); 0 or less = not at all.
    func beyond(_ f: CropFrame) -> [Double] { planes.map { $0.n.dot(f.center) + reach($0.n, f) - $0.d } }
    /// Where perspective moves a point of the photo
    func warp(_ p: CropPoint) -> CropPoint { p * (1 / (1 + kx * p.x + ky * p.y)) }

    func contains(_ f: CropFrame, slack: Double = 0.01) -> Bool {
        planes.allSatisfy { $0.n.dot(f.center) + reach($0.n, f) <= $0.d + slack }
    }

    /// Where the centre of a frame of this size may be (a convex area, empty = the frame is too big).
    private func centers(_ f: CropFrame) -> [CropPoint] {
        var poly = corners
        for p in planes {
            let d = p.d - reach(p.n, f) + 1e-7
            var out: [CropPoint] = []
            for (i, q) in poly.enumerated() {
                let r = poly[(i + 1) % poly.count]
                let a = p.n.dot(q) - d, b = p.n.dot(r) - d
                if a <= 0 { out.append(q) }
                if (a < 0 && b > 0) || (a > 0 && b < 0) { out.append(q + (r - q) * (a / (a - b))) }
            }
            poly = out
            if poly.isEmpty { return [] }
        }
        return poly
    }

    private static func nearest(_ p: CropPoint, in poly: [CropPoint]) -> CropPoint {
        var best = poly[0], dist = Double.infinity
        for (i, q) in poly.enumerated() {
            let e = poly[(i + 1) % poly.count] - q, l = e.dot(e)
            let t = l > 0 ? min(1, max(0, (p - q).dot(e) / l)) : 0
            let c = q + e * t, d = (p - c).dot(p - c)
            if d < dist { dist = d; best = c }
        }
        return best
    }

    /// The frame nearest to the wanted one that lies on the photo: moved first, made smaller only if it has to be.
    func fit(_ f: CropFrame) -> CropFrame {
        if contains(f, slack: 1e-6) { return f }
        var t = 1.0, poly = centers(f)
        if poly.isEmpty {
            var lo = 0.0, hi = 1.0
            for _ in 0..<40 {
                let mid = (lo + hi) / 2
                if centers(f.scaled(mid)).isEmpty { hi = mid } else { lo = mid }
            }
            t = lo; poly = centers(f.scaled(t))
        }
        guard !poly.isEmpty else { return CropFrame(center: .init(0, 0), a: 1, b: 1, turn: f.turn) }
        var out = f.scaled(t)
        out.center = Self.nearest(f.center, in: poly)
        return out
    }

    /// From an allowed frame towards a wanted one, as far as the photo reaches.
    func limit(from f: CropFrame, to g: CropFrame) -> CropFrame {
        if contains(g, slack: 1e-6) { return g }
        var lo = 0.0, hi = 1.0
        for _ in 0..<30 {
            let mid = (lo + hi) / 2
            if contains(.between(f, g, mid), slack: 1e-6) { lo = mid } else { hi = mid }
        }
        return .between(f, g, lo)
    }

    enum Edge { case none, near, far }     // near = left / top, far = right / bottom

    /// A corner or an edge follows the finger: each direction stops at the photo's edge on its own, so the finger can
    /// slide along it. With a fixed ratio (width / height) both sides change together, the opposite corner stays.
    func resize(_ f: CropFrame, x: Edge, y: Edge, by d: CropPoint, ratio: Double?, least: Double) -> CropFrame {
        func moved(_ f: CropFrame, _ dx: Double, _ dy: Double) -> CropFrame {
            f.moving(left: x == .near ? dx : 0, right: x == .far ? dx : 0, top: y == .near ? dy : 0, bottom: y == .far ? dy : 0)
        }
        // growth of the full width/height; never below the least size
        let small = min(least, 2 * min(f.a, f.b))
        let gx = max(small - 2 * f.a, x == .far ? d.x : x == .near ? -d.x : 0)
        let gy = max(small - 2 * f.b, y == .far ? d.y : y == .near ? -d.y : 0)
        let sx: Double = x == .near ? -1 : 1, sy: Double = y == .near ? -1 : 1
        guard let r = ratio, r > 0 else {
            let first = limit(from: f, to: moved(f, sx * gx, 0))
            return limit(from: first, to: moved(first, 0, sy * gy))
        }
        var w = 2 * f.a + gx
        if x == .none { w = (2 * f.b + gy) * r }
        else if y != .none, abs(gy * r) > abs(gx) { w = (2 * f.b + gy) * r }     // the finger's main direction decides
        w = max(w, max(small, small * r))
        let h = w / r
        var g = f.moving(left: x == .near ? 2 * f.a - w : 0, right: x == .far ? w - 2 * f.a : 0,
                         top: y == .near ? 2 * f.b - h : 0, bottom: y == .far ? h - 2 * f.b : 0)
        g.a = w / 2; g.b = h / 2               // an edge alone: the other direction grows from the middle
        return limit(from: f, to: g)
    }

    /// Largest frame with a ratio (width / height) around the middle of the current one.
    func largest(ratio: Double, near f: CropFrame) -> CropFrame {
        var a = width / 2, b = a / ratio
        if b > height / 2 { b = height / 2; a = b * ratio }
        return fit(CropFrame(center: f.center, a: a, b: b, turn: f.turn))
    }
}

/// x' = a·x + c·y + tx, y' = b·x + d·y + ty (laid out like CGAffineTransform, which Linux does not have)
struct Affine: Equatable {
    var a = 1.0, b = 0.0, c = 0.0, d = 1.0, tx = 0.0, ty = 0.0
    static func move(_ x: Double, _ y: Double) -> Affine { Affine(tx: x, ty: y) }
    static func scale(_ x: Double, _ y: Double) -> Affine { Affine(a: x, d: y) }
    /// Clockwise with y down
    static func turn(_ r: Double) -> Affine { Affine(a: cos(r), b: sin(r), c: -sin(r), d: cos(r)) }
    /// This one first, then `o`
    func then(_ o: Affine) -> Affine {
        Affine(a: a * o.a + b * o.c, b: a * o.b + b * o.d, c: c * o.a + d * o.c, d: c * o.b + d * o.d,
               tx: tx * o.a + ty * o.c + o.tx, ty: tx * o.b + ty * o.d + o.ty)
    }
    var inverse: Affine {
        let k = a * d - b * c
        guard k != 0 else { return Affine() }
        return Affine(a: d / k, b: -b / k, c: -c / k, d: a / k, tx: (c * ty - d * tx) / k, ty: (b * tx - a * ty) / k)
    }
    func apply(_ p: CropPoint) -> CropPoint { .init(a * p.x + c * p.y + tx, b * p.x + d * p.y + ty) }
}

/// Crop, turn and mirror of an edit as numbers for a photo of `size` pixels (before any turn).
extension AICanvas {
    /// In whole pixels, for a photo of this size
    func size(_ photo: CGSize) -> CGSize {
        let f = state.cropFrame(photo)
        return CGSize(width: max(1, (2 * f.a).rounded()), height: max(1, (2 * f.b).rounded()))
    }
}

extension EditState {
    static func oriented(_ size: CGSize, _ angle: Int) -> CGSize {
        angle / 90 % 2 == 0 ? size : CGSize(width: size.height, height: size.width)
    }
    func cropSpace(_ size: CGSize, margin: Double = 0) -> CropSpace {
        let o = Self.oriented(size, angle)
        return CropSpace(width: Double(o.width), height: Double(o.height), vertical: perspV, horizontal: perspH, margin: margin)
    }
    /// The size of the photo everything else counts from: that of the last canvas, if there is one.
    func canvasSize(_ photo: CGSize) -> CGSize {
        (patches ?? []).compactMap(\.canvas).reduce(photo) { size, c in c.size(size) }
    }
    func cropFrame(_ size: CGSize) -> CropFrame {
        let o = Self.oriented(size, angle), r = displayCrop
        return CropFrame(center: .init(Double((r.midX - 0.5) * o.width), Double((r.midY - 0.5) * o.height)),
                         a: Double(r.width * o.width / 2), b: Double(r.height * o.height / 2), turn: straighten * .pi / 180)
    }
    mutating func setCropFrame(_ f: CropFrame, _ size: CGSize) {
        let o = Self.oriented(size, angle)
        let w = 2 * f.a / Double(o.width), h = 2 * f.b / Double(o.height)
        displayCrop = CGRect(x: f.center.x / Double(o.width) + 0.5 - w / 2, y: f.center.y / Double(o.height) + 0.5 - h / 2, width: w, height: h)
        // exactly the whole photo again, so that the edit counts as undone
        if displayCrop.isApprox(Self.unit) { crop = Self.unit }
    }

    /// 90° to the left on the screen, also for a mirrored photo; perspective turns along.
    mutating func rotateLeft() {
        angle = (angle + (mirrored ? 90 : 270)) % 360
        (perspH, perspV) = (-perspV, perspH)
        if perspH == 0 { perspH = 0 }     // no −0
    }
    /// Mirrors what is on the screen, the tilt included.
    mutating func flip() {
        mirrored.toggle()
        straighten = straighten == 0 ? 0 : -straighten
        perspH = perspH == 0 ? 0 : -perspH
    }
    mutating func resetGeometry() {
        crop = Self.unit; angle = 0; mirrored = false; straighten = 0; perspV = 0; perspH = 0; geometryVersion = 2
    }

    /// Edits saved up to 2.0.11 turned the already cropped picture and enlarged it to hide the corners. That is the
    /// same picture as a smaller frame around the same centre. Perspective worked differently: such an edit keeps the
    /// old calculation (`geometryVersion` nil) until its crop is touched, `force` then takes over the values.
    mutating func upgradeGeometry(_ size: CGSize, force: Bool = false) {
        guard geometryVersion == nil else { return }
        let warped = perspV != 0 || perspH != 0
        guard force || !warped, size.width > 0, size.height > 0 else { return }
        var f = cropFrame(size)
        if straighten != 0 {
            let t = abs(f.turn), r = max(f.a / f.b, f.b / f.a)
            f = f.scaled(1 / (cos(t) + sin(t) * r))
        }
        geometryVersion = 2
        setCropFrame(warped ? cropSpace(size).fit(f) : f, size)
    }

    /// Pixel of the photo (origin top left) → pixel of the result, perspective left out. Keeps markup in its place.
    static func placement(crop: CGRect, angle: Int, mirrored: Bool, straighten: Double, _ size: CGSize) -> Affine {
        var s = EditState()
        s.crop = crop; s.angle = angle; s.mirrored = mirrored; s.straighten = straighten
        let f = s.cropFrame(size)
        var t = Affine.move(-Double(size.width) / 2, -Double(size.height) / 2)
        for _ in 0..<(angle / 90 % 4) { t = t.then(Affine(a: 0, b: 1, c: -1, d: 0)) }     // 90° clockwise
        if mirrored { t = t.then(.scale(-1, 1)) }
        return t.then(.move(-f.center.x, -f.center.y)).then(.turn(f.turn)).then(.move(f.a, f.b))
    }

    /// Points of the picture as it is shown (0…1 of the cropped, turned photo) → the unedited photo (0…1), and back.
    /// Perspective left out. `scale`: a length as part of the shown width → as part of the photo's width.
    func shown(_ size: CGSize) -> (toPhoto: (CGPoint) -> CGPoint, fromPhoto: (CGPoint) -> CGPoint, scale: Double) {
        let f = cropFrame(size), t = Self.placement(crop: crop, angle: angle, mirrored: mirrored, straighten: straighten, size), back = t.inverse
        let w = Double(size.width), h = Double(size.height), a = 2 * f.a, b = 2 * f.b
        return ({ let q = back.apply(CropPoint(Double($0.x) * a, Double($0.y) * b)); return CGPoint(x: q.x / w, y: q.y / h) },
                { let q = t.apply(CropPoint(Double($0.x) * w, Double($0.y) * h)); return CGPoint(x: q.x / a, y: q.y / b) },
                a / w)
    }
}
