// Portrait light, blur, texture and grain drawn by two versions of the app: swiftc … -o /tmp/a; /tmp/a <file>; then /tmp/a <file a> <file b>
import CoreImage
import Foundation

@main struct Compare {
    static func main() {
        let a = CommandLine.arguments
        if a.count == 3 { return check(a[1], a[2]) }
        let r = EditRenderer(), e = CGRect(x: 0, y: 0, width: 900, height: 1200)
        func oval(_ b: CGRect, _ inside: CGFloat, _ outside: CGFloat) -> CIImage {
            let d = max(b.width, b.height) / 2
            let g = CIFilter(name: "CIRadialGradient", parameters: ["inputCenter": CIVector(x: 0, y: 0), "inputRadius0": d * 0.9, "inputRadius1": d,
                "inputColor0": CIColor(red: inside, green: inside, blue: inside), "inputColor1": CIColor(red: outside, green: outside, blue: outside)])!.outputImage!
            return g.transformed(by: CGAffineTransform(translationX: b.midX, y: b.midY).scaledBy(x: b.width / 2 / d, y: b.height / 2 / d))
        }
        // a colourful room with a pattern, a person in it, their depth and outline in a smaller size
        var photo = CIFilter(name: "CILinearGradient", parameters: ["inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 900, y: 1200),
            "inputColor0": CIColor(red: 0.9, green: 0.45, blue: 0.2), "inputColor1": CIColor(red: 0.1, green: 0.4, blue: 0.7)])!.outputImage!.cropped(to: e)
        let board = CIFilter(name: "CICheckerboardGenerator", parameters: ["inputWidth": 23, "inputColor0": CIColor(red: 0.8, green: 0.8, blue: 0.7), "inputColor1": CIColor(red: 0.2, green: 0.25, blue: 0.2)])!.outputImage!.cropped(to: e)
        photo = photo.applyingFilter("CIDissolveTransition", parameters: ["inputTargetImage": board, "inputTime": 0.4]).cropped(to: e)
        let face = CGRect(x: 0.36, y: 0.52, width: 0.3, height: 0.26), small = CGAffineTransform(scaleX: 0.25, y: 0.25), k = CGRect(x: 0, y: 0, width: 225, height: 300)
        let head = CGRect(x: face.minX * 900, y: face.minY * 1200, width: face.width * 900, height: face.height * 1200).insetBy(dx: -30, dy: -50)
        let depth = oval(head, 0.8, 0.25).transformed(by: small).cropped(to: k), matte = oval(head, 1, 0).transformed(by: small).cropped(to: k)
        var cases: [(String, EditState, DepthMaps?)] = []
        for withMatte in [true, false] {
            var maps = DepthMaps(disparity: depth, matte: withMatte ? matte : nil)
            for faces in [true, false] {
                maps.faces = faces ? [DepthMaps.Face(box: face, upright: true)] : []
                let what = "matte \(withMatte) face \(faces)"
                for l in PortraitLight.allCases where l != .natural { for at in [0.2, 0.5, 1] {
                    var s = EditState(); s.light = l; s.lightStrength[l] = at
                    cases.append(("\(l.rawValue) \(at) \(what)", s, maps))
                } }
                for f in [1.4, 4.5, 16] { for p in [nil, CGPoint(x: 0.5, y: 0.35), CGPoint(x: 0.1, y: 0.9)] {
                    var s = EditState(); s.aperture = f; s.focus = p
                    cases.append(("aperture \(f) at \(p.map { "\($0.x)" } ?? "-") \(what)", s, maps))
                } }
            }
        }
        for t in [-1, -0.3, 0.3, 1] { var s = EditState(); s.styleTexture = t; cases.append(("texture \(t)", s, nil)) }
        for g in [0.2, 1] { var s = EditState(); s.styleGrain = g; cases.append(("grain \(g)", s, nil)) }
        var out: [String: Data] = [:]
        for (name, s, maps) in cases {
            let img = r.apply(photo, s, disparity: maps)
            var px = [UInt8](repeating: 0, count: 450 * 600 * 4)
            r.context.render(img.transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5)), toBitmap: &px, rowBytes: 1800, bounds: CGRect(x: 0, y: 0, width: 450, height: 600),
                             format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            out[name] = Data(px)
        }
        let plain = r.apply(photo, EditState())
        var px = [UInt8](repeating: 0, count: 450 * 600 * 4)
        r.context.render(plain.transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5)), toBitmap: &px, rowBytes: 1800, bounds: CGRect(x: 0, y: 0, width: 450, height: 600),
                         format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        out["-"] = Data(px)
        try! PropertyListEncoder().encode(out).write(to: URL(fileURLWithPath: a[1]))
        print("\(out.count) pictures")
    }

    static func check(_ a: String, _ b: String) {
        func read(_ f: String) -> [String: Data] { try! PropertyListDecoder().decode([String: Data].self, from: Data(contentsOf: URL(fileURLWithPath: f))) }
        let old = read(a), new = read(b), plain = old["-"]!
        func far(_ x: Data, _ y: Data) -> (mean: Double, most: Int) {
            var sum = 0, most = 0
            for (p, q) in zip(x, y) { let d = abs(Int(p) - Int(q)); sum += d; most = max(most, d) }
            return (Double(sum) / Double(x.count), most)
        }
        var bad = 0
        for name in old.keys.sorted() {
            guard let now = new[name] else { print("missing: \(name)"); bad += 1; continue }
            let d = far(old[name]!, now), effect = far(plain, old[name]!)
            let ok = d.mean < 0.5 && d.most <= 6
            if !ok { bad += 1 }
            print("\(ok ? "same " : "OTHER") \(name): \(String(format: "%.3f", d.mean)) on average, \(d.most) at most (the effect itself: \(String(format: "%.1f", effect.mean)))")
        }
        print(bad == 0 ? "all \(old.count) look the same" : "\(bad) of \(old.count) differ")
        exit(bad == 0 ? 0 : 1)
    }
}
