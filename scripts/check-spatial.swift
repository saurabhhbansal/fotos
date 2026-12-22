import Foundation

// Compile with App/Viewer/SpatialFill.swift. Runs without a simulator: a red disc in front of a green wall.
@main
enum CheckSpatial {
    static func main() {
        let w = 320, h = 240, n = w * h
        func inside(_ i: Int, _ r: Double) -> Bool { hypot(Double(i % w) - 160, Double(i / w) - 120) < r }
        var rgba = [UInt8](repeating: 255, count: n * 4)
        var depth = SpatialPlane(w: w, h: h), mask = SpatialPlane(w: w, h: h)
        for i in 0..<n {
            let disc = inside(i, 50)
            rgba[i * 4] = disc ? 230 : 20; rgba[i * 4 + 1] = disc ? 10 : UInt8(120 + i % w / 8); rgba[i * 4 + 2] = 40
            depth.v[i] = disc ? 9 : 2 + Float(i / w) / 240
            mask.v[i] = disc ? 1 : 0
        }
        precondition(depth.normalize())
        precondition(depth.v.min() == 0 && depth.v.max() == 1)

        for subject in [mask, nil] {   // cut out by Vision, or found by depth alone
            let l = SpatialLayers.make(rgba: rgba, depth: depth, subject: subject)
            let c = 120 * w + 160
            precondition(l.alpha.v[c] > 0.99 && l.alpha.v[0] == 0)
            for i in 0..<n {
                // nothing of the subject is left in the background: neither its colour (halo) nor its depth (second edge)
                precondition(l.back[i * 4] < 40 && l.back[i * 4 + 1] > 100, "subject in the background")
                precondition(l.backDepth.v[i] < 0.3, "subject's depth in the background")
                // the subject keeps its own depth to the very edge
                if l.alpha.v[i] > 0.02 { precondition(l.frontDepth.v[i] > 0.9, "background's depth on the subject") }
                // far from the subject the background is the photo
                if !inside(i, 62) { for k in 0..<3 { precondition(l.back[i * 4 + k] == rgba[i * 4 + k]) } }
            }
            precondition(l.pivot > 0.5 && l.pivot <= 0.8)
        }

        // no subject: one bent layer, the photo untouched
        var slope = SpatialPlane(w: w, h: h)
        for i in 0..<n { slope.v[i] = Float(i / w) }
        precondition(slope.normalize())
        let flat = SpatialLayers.make(rgba: rgba, depth: slope, subject: SpatialPlane(w: w, h: h))
        precondition(flat.alpha.v.allSatisfy { $0 == 0 } && flat.back == rgba)
        // everything subject: nothing to continue from
        _ = SpatialLayers.make(rgba: rgba, depth: slope, subject: SpatialPlane(w: w, h: h, fill: 1))

        var even = SpatialPlane(w: 8, h: 8, fill: 3)
        precondition(!even.normalize())
        var broken = SpatialPlane(w: 2, h: 2, v: [.nan, 0, 1, .infinity])
        precondition(broken.normalize() && broken.v.allSatisfy { $0 >= 0 && $0 <= 1 })
        precondition(SpatialPlane(w: 2, h: 1, v: [0, 1]).resized(4, 1).v == [0, 0.25, 0.75, 1])
        let halves: [(UInt16, Float)] = [(0, 0), (0x3C00, 1), (0xC000, -2), (0x3555, 0.33325195), (0x7BFF, 65504), (0x0001, 0x1p-24)]
        for (bits, value) in halves { precondition(SpatialPlane.half(bits) == value) }
        precondition(SpatialPlane.half(0x7C00) == .infinity && SpatialPlane.half(0x7E00).isNaN)
        print("Passed spatial layer checks")
    }
}
