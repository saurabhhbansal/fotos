import Foundation

/// One value per pixel, row by row from the top.
struct SpatialPlane {
    var w: Int
    var h: Int
    var v: [Float]
    init(w: Int, h: Int, v: [Float]) { precondition(v.count == w * h); self.w = w; self.h = h; self.v = v }
    init(w: Int, h: Int, fill: Float = 0) { self.init(w: w, h: h, v: [Float](repeating: fill, count: w * h)) }

    func resized(_ nw: Int, _ nh: Int) -> SpatialPlane {
        guard nw != w || nh != h else { return self }
        var o = SpatialPlane(w: nw, h: nh)
        let sx = Float(w) / Float(nw), sy = Float(h) / Float(nh)
        v.withUnsafeBufferPointer { s in
            o.v.withUnsafeMutableBufferPointer { d in
                for y in 0..<nh {
                    let fy = max(0, min(Float(h - 1), (Float(y) + 0.5) * sy - 0.5)), y0 = Int(fy), y1 = min(h - 1, y0 + 1), ty = fy - Float(y0)
                    for x in 0..<nw {
                        let fx = max(0, min(Float(w - 1), (Float(x) + 0.5) * sx - 0.5)), x0 = Int(fx), x1 = min(w - 1, x0 + 1), tx = fx - Float(x0)
                        let a = s[y0 * w + x0] * (1 - tx) + s[y0 * w + x1] * tx
                        let b = s[y1 * w + x0] * (1 - tx) + s[y1 * w + x1] * tx
                        d[y * nw + x] = a * (1 - ty) + b * ty
                    }
                }
            }
        }
        return o
    }

    /// Two box passes each way: close to a Gaussian, cost independent of the radius
    func blurred(_ r: Int) -> SpatialPlane {
        guard r > 0 else { return self }
        var a = self
        for _ in 0..<2 { a = a.box(r, along: true).box(r, along: false) }
        return a
    }
    private func box(_ r: Int, along x: Bool) -> SpatialPlane {
        var o = self
        let n = x ? w : h, lines = x ? h : w, step = x ? 1 : w, next = x ? w : 1, k = 1 / Float(2 * r + 1)
        v.withUnsafeBufferPointer { s in
            o.v.withUnsafeMutableBufferPointer { d in
                for l in 0..<lines {
                    let b = l * next
                    var sum: Float = 0
                    for i in -r...r { sum += s[b + min(n - 1, max(0, i)) * step] }
                    for i in 0..<n {
                        d[b + i * step] = sum * k
                        sum += s[b + min(n - 1, i + r + 1) * step] - s[b + max(0, i - r) * step]
                    }
                }
            }
        }
        return o
    }

    /// 16-bit float → 32-bit (Float16 doesn't exist on Intel simulators)
    static func half(_ h: UInt16) -> Float {
        let sign: Float = h & 0x8000 == 0 ? 1 : -1, e = Int(h >> 10) & 31, m = Float(h & 1023)
        if e == 0 { return sign * m * 0x1p-24 }
        if e == 31 { return m == 0 ? sign * .infinity : .nan }
        return sign * (1 + m / 1024) * Float(sign: .plus, exponent: e - 15, significand: 1)
    }

    /// 0 far … 1 near between the 2nd and 98th percentile. False when the picture has no depth to speak of.
    mutating func normalize() -> Bool {
        var lo = Float.greatestFiniteMagnitude, hi = -Float.greatestFiniteMagnitude
        for x in v where x.isFinite { lo = min(lo, x); hi = max(hi, x) }
        guard hi > lo else { return false }
        var bins = [Int](repeating: 0, count: 1024)
        for x in v where x.isFinite { bins[min(1023, Int((x - lo) / (hi - lo) * 1023))] += 1 }
        func at(_ share: Double) -> Float {
            var left = Int(Double(v.count) * share)
            for (i, n) in bins.enumerated() { left -= n; if left <= 0 { return lo + Float(i) / 1023 * (hi - lo) } }
            return hi
        }
        let a = at(0.02), b = at(0.98)
        guard b - a > 1e-6 else { return false }
        for i in v.indices { v[i] = v[i].isFinite ? max(0, min(1, (v[i] - a) / (b - a))) : 0 }
        return true
    }
}

/// Splits a photo with a depth map into two layers for a spatial scene: what stands in front, and the background as it
/// would look without it. Moving the layers uncovers the background at the subject's edge; if the subject's own
/// colours or depth were still there, a halo or a second edge would show.
struct SpatialLayers {
    /// Background without the subject, RGBA, rows from the top
    var back: [UInt8]
    var backDepth: SpatialPlane
    /// Depth of the subject, carried on beyond its edge (a depth map mixes both sides there)
    var frontDepth: SpatialPlane
    /// 1 = subject
    var alpha: SpatialPlane
    /// Depth that stands still when the camera moves
    var pivot: Float

    /// - Parameters:
    ///   - rgba: the photo, `depth.w` × `depth.h`
    ///   - depth: 0 far … 1 near
    ///   - subject: mask of the subject (Vision); nil: whatever is clearly nearer than the rest
    static func make(rgba: [UInt8], depth d: SpatialPlane, subject: SpatialPlane?) -> SpatialLayers {
        let w = d.w, h = d.h, n = w * h, side = max(w, h)
        precondition(rgba.count == n * 4)
        var mask = subject ?? near(d)
        let share = mask.v.reduce(0, +) / Float(n)
        // nothing or everything in front: one layer that is bent by its depth
        if share < 0.004 || share > 0.92 { mask = SpatialPlane(w: w, h: h) }

        // edge: a little inside, soft, so no background colour sticks to the subject
        var alpha = mask.blurred(max(1, side / 700))
        for i in 0..<n { alpha.v[i] = smooth(0.42, 0.85, alpha.v[i]) }

        // hair and fringes reach a little further than any mask
        let hole = near(mask, within: max(3, side / 70))
        let core = shrunk(mask, by: max(2, side / 130))

        // subject: depth from its inside
        var frontDepth = d
        if core.contains(true) {
            let from = nearest(core, w, h).index
            for i in 0..<n where !core[i] { frontDepth.v[i] = d.v[Int(from[i])] }
            frontDepth = frontDepth.blurred(max(1, side / 220))
        }

        // background: everything outside, continued into the hole
        let outside = hole.map { !$0 }
        var back = rgba
        var backDepth = d
        if hole.contains(true) && outside.contains(true) {
            // colours: near the edge the surroundings are mirrored into the hole (keeps leaves, sand and walls alive),
            // further in they run out into a smooth fill nobody gets to see
            let near = nearest(outside, w, h)
            let smoothFill = pullPush(rgba, depth: d, valid: outside)
            let reach = Float(side) * 0.07
            for y in 0..<h {
                for x in 0..<w {
                    let i = y * w + x
                    guard hole[i] else { continue }
                    let q = Int(near.index[i]), qx = q % w, qy = q / w
                    let dist = near.distance[i]
                    var k = 1 - smooth(0.3 * reach, reach, dist)
                    // mirrored about the edge
                    let mx = 2 * qx - x, my = 2 * qy - y
                    var m = q
                    if mx >= 0, my >= 0, mx < w, my < h, outside[my * w + mx] { m = my * w + mx } else { k *= 0.35 }
                    for c in 0..<3 {
                        let v = Float(rgba[m * 4 + c]) * k + smoothFill.color[i * 3 + c] * (1 - k)
                        back[i * 4 + c] = UInt8(max(0, min(255, v.rounded())))
                    }
                    backDepth.v[i] = smoothFill.depth[i]
                }
            }
            soften(&back, hole, near.distance, w, h)
        }
        backDepth = backDepth.blurred(max(1, side / 400))

        // the camera turns about a point just behind the subject: it moves a little, the background more
        var sum: Float = 0, weight: Float = 0
        for i in 0..<n { sum += frontDepth.v[i] * alpha.v[i]; weight += alpha.v[i] }
        let pivot = weight > Float(n) * 0.004 ? max(0.25, min(0.8, sum / weight * 0.72)) : 0.45
        return SpatialLayers(back: back, backDepth: backDepth, frontDepth: frontDepth, alpha: alpha, pivot: pivot)
    }

    /// Mirrored pixels tear where the closest edge changes: the further from the edge, the softer the fill
    private static func soften(_ px: inout [UInt8], _ hole: [Bool], _ dist: [Float], _ w: Int, _ h: Int) {
        let side = Float(max(w, h)), a = side / 200, b = side / 30
        for c in 0..<3 {
            var p = SpatialPlane(w: w, h: h)
            for i in 0..<w * h { p.v[i] = Float(px[i * 4 + c]) }
            let fine = p.blurred(max(1, Int(side / 170))), coarse = fine.blurred(max(1, Int(side / 50)))
            for i in 0..<w * h where hole[i] {
                let k = smooth(0, a, dist[i]), l = smooth(a, b, dist[i])
                let v = p.v[i] * (1 - k) + fine.v[i] * k
                px[i * 4 + c] = UInt8(max(0, min(255, (v * (1 - l) + coarse.v[i] * l).rounded())))
            }
        }
    }

    static func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = max(0, min(1, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    /// The near part of the scene by the split that separates the depths best (Otsu)
    static func near(_ d: SpatialPlane) -> SpatialPlane {
        var bins = [Double](repeating: 0, count: 256)
        for x in d.v { bins[Int(max(0, min(1, x)) * 255)] += 1 }
        let total = Double(d.v.count), all = bins.enumerated().reduce(0) { $0 + Double($1.offset) * $1.element }
        var w0 = 0.0, s0 = 0.0, best = 0.0, first = 128, last = 128
        for t in 0..<255 {
            w0 += bins[t]; s0 += Double(t) * bins[t]
            let w1 = total - w0
            guard w0 > 0, w1 > 0 else { continue }
            let diff = s0 / w0 - (all - s0) / w1, score = w0 * w1 * diff * diff
            // depths nobody has in between: every split there is as good, the middle keeps clear of both sides
            if score > best * (1 + 1e-9) { best = score; first = t; last = t } else if score > best * (1 - 1e-9) { last = t }
        }
        let c = Float(first + last) / 510
        return SpatialPlane(w: d.w, h: d.h, v: d.v.map { smooth(c - 0.03, c + 0.05, $0) })
    }

    private static func near(_ m: SpatialPlane, within r: Int) -> [Bool] {
        let on = m.v.map { $0 > 0.12 }
        guard on.contains(true) else { return on }
        let d = nearest(on, m.w, m.h).distance
        return d.map { $0 <= Float(r) }
    }
    private static func shrunk(_ m: SpatialPlane, by r: Int) -> [Bool] {
        let off = m.v.map { $0 < 0.6 }
        guard off.contains(true) else { return off.map { !$0 } }
        let d = nearest(off, m.w, m.h).distance
        return d.map { $0 > Float(r) }
    }

    /// For every pixel the closest one that is `on`, and how far it is (two sweeps that hand on the closest found)
    static func nearest(_ on: [Bool], _ w: Int, _ h: Int) -> (index: [Int32], distance: [Float]) {
        var at = [Int32](repeating: -1, count: w * h)
        for i in 0..<w * h where on[i] { at[i] = Int32(i) }
        at.withUnsafeMutableBufferPointer { p in
            func far(_ i: Int32, _ x: Int, _ y: Int) -> Int {
                guard i >= 0 else { return Int.max }
                let dx = Int(i) % w - x, dy = Int(i) / w - y
                return dx * dx + dy * dy
            }
            func take(_ x: Int, _ y: Int, _ nx: Int, _ ny: Int) {
                guard nx >= 0, ny >= 0, nx < w, ny < h else { return }
                let c = p[ny * w + nx]
                if c >= 0, far(c, x, y) < far(p[y * w + x], x, y) { p[y * w + x] = c }
            }
            for y in 0..<h {
                for x in 0..<w { take(x, y, x - 1, y); take(x, y, x, y - 1); take(x, y, x - 1, y - 1); take(x, y, x + 1, y - 1) }
                for x in stride(from: w - 1, through: 0, by: -1) { take(x, y, x + 1, y) }
            }
            for y in stride(from: h - 1, through: 0, by: -1) {
                for x in stride(from: w - 1, through: 0, by: -1) { take(x, y, x + 1, y); take(x, y, x, y + 1); take(x, y, x + 1, y + 1); take(x, y, x - 1, y + 1) }
                for x in 0..<w { take(x, y, x - 1, y) }
            }
        }
        var dist = [Float](repeating: .greatestFiniteMagnitude, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                guard at[i] >= 0 else { continue }
                let dx = Float(Int(at[i]) % w - x), dy = Float(Int(at[i]) / w - y)
                dist[i] = (dx * dx + dy * dy).squareRoot()
            }
        }
        return (at, dist)
    }

    /// Smooth continuation of colours and depth into the hole: averages of the valid pixels from ever coarser levels
    static func pullPush(_ rgba: [UInt8], depth: SpatialPlane, valid: [Bool]) -> (color: [Float], depth: [Float]) {
        struct Level { var w: Int; var h: Int; var v: [Float] }   // r g b depth weight
        let k = 5
        var base = Level(w: depth.w, h: depth.h, v: [Float](repeating: 0, count: depth.w * depth.h * k))
        for i in 0..<depth.w * depth.h where valid[i] {
            for c in 0..<3 { base.v[i * k + c] = Float(rgba[i * 4 + c]) }
            base.v[i * k + 3] = depth.v[i]
            base.v[i * k + 4] = 1
        }
        var levels = [base]
        while let l = levels.last, max(l.w, l.h) > 1 {
            let nw = max(1, (l.w + 1) / 2), nh = max(1, (l.h + 1) / 2)
            var o = Level(w: nw, h: nh, v: [Float](repeating: 0, count: nw * nh * k))
            for y in 0..<nh {
                for x in 0..<nw {
                    var sum: (Float, Float, Float, Float, Float) = (0, 0, 0, 0, 0)
                    for dy in 0..<2 {
                        for dx in 0..<2 {
                            let sx = min(l.w - 1, x * 2 + dx), sy = min(l.h - 1, y * 2 + dy), s = (sy * l.w + sx) * k, a = l.v[s + 4]
                            sum.0 += l.v[s] * a; sum.1 += l.v[s + 1] * a; sum.2 += l.v[s + 2] * a; sum.3 += l.v[s + 3] * a; sum.4 += a
                        }
                    }
                    guard sum.4 > 0 else { continue }
                    let t = (y * nw + x) * k
                    o.v[t] = sum.0 / sum.4; o.v[t + 1] = sum.1 / sum.4; o.v[t + 2] = sum.2 / sum.4; o.v[t + 3] = sum.3 / sum.4
                    o.v[t + 4] = min(1, sum.4)
                }
            }
            levels.append(o)
        }
        for i in stride(from: levels.count - 2, through: 0, by: -1) {
            let up = levels[i + 1], w = levels[i].w, h = levels[i].h
            for y in 0..<h {
                let fy = max(0, min(Float(up.h - 1), (Float(y) + 0.5) / 2 - 0.5)), y0 = Int(fy), y1 = min(up.h - 1, y0 + 1), ty = fy - Float(y0)
                for x in 0..<w {
                    let t = (y * w + x) * k, a = levels[i].v[t + 4]
                    guard a < 1 else { continue }
                    let fx = max(0, min(Float(up.w - 1), (Float(x) + 0.5) / 2 - 0.5)), x0 = Int(fx), x1 = min(up.w - 1, x0 + 1), tx = fx - Float(x0)
                    for c in 0..<4 {
                        let p = up.v[(y0 * up.w + x0) * k + c] * (1 - tx) + up.v[(y0 * up.w + x1) * k + c] * tx
                        let q = up.v[(y1 * up.w + x0) * k + c] * (1 - tx) + up.v[(y1 * up.w + x1) * k + c] * tx
                        levels[i].v[t + c] = levels[i].v[t + c] * a + (p * (1 - ty) + q * ty) * (1 - a)
                    }
                    levels[i].v[t + 4] = 1
                }
            }
        }
        let n = depth.w * depth.h
        var color = [Float](repeating: 0, count: n * 3), dep = [Float](repeating: 0, count: n)
        for i in 0..<n {
            color[i * 3] = levels[0].v[i * k]; color[i * 3 + 1] = levels[0].v[i * k + 1]; color[i * 3 + 2] = levels[0].v[i * k + 2]
            dep[i] = levels[0].v[i * k + 3]
        }
        return (color, dep)
    }
}
