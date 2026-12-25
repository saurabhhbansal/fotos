import CoreGraphics
import Vision
import UIKit

/// Clean Up: the thing under the finger, the thing that was brushed over, and what is probably in the way, as outlines.
/// Everything in 0…1 of the picture given, y runs down. iOS 27 cuts out exactly what is pointed at, also something small in
/// the background; its model may have to be loaded from Apple first. Until then, and before iOS 27, Vision finds people and
/// things that stand out.
enum ThingFinder {
    static func tapped(_ p: CGPoint, in image: CGImage) async -> CleanStroke? {
        #if canImport(MediaIntelligence)
        if #available(iOS 27, *), let mask = await cut(.points([p]), image), let o = await outline(mask, around: p) { return o }
        #endif
        return await VisionWork.run(.userInitiated) {
            things(in: image).filter { holds($0, p) }.min { area($0) < area($1) }.flatMap { outline($0, around: p) }
        }
    }

    /// The whole of what a stroke goes over or around; nil: nothing there, or only a part of something large was brushed.
    static func brushed(_ s: CleanStroke, in image: CGImage) async -> CleanStroke? {
        let k = 256 / CGFloat(max(image.width, image.height)), w = max(1, Int(CGFloat(image.width) * k)), h = max(1, Int(CGFloat(image.height) * k))
        let circled = s.filled == true
        guard let ink = AIMask.gray([s], photo: CGSize(width: w, height: h), rect: CGRect(x: 0, y: 0, width: w, height: h), width: w, height: h).flatMap({ plane($0, w, h) }) else { return nil }
        #if canImport(MediaIntelligence)
        if #available(iOS 27, *) {
            let xs = s.points.map(\.x), ys = s.points.map(\.y)
            let box = CGRect(x: xs.min() ?? 0, y: ys.min() ?? 0, width: (xs.max() ?? 0) - (xs.min() ?? 0), height: (ys.max() ?? 0) - (ys.min() ?? 0))
            if let mask = await cut(circled ? .box(box) : .points(MagicBrush.along(s.points, count: 6)), image),
               let t = plane(mask, w, h), MagicBrush.fit(stroke: ink, thing: t, circled: circled) != nil, let o = await outline(mask, around: nil) { return o }
        }
        #endif
        return await VisionWork.run(.userInitiated) {
            things(in: image).compactMap { m in plane(m, w, h).flatMap { MagicBrush.fit(stroke: ink, thing: $0, circled: circled) }.map { (m, $0) } }
                .max { $0.1 < $1.1 }.flatMap { outline($0.0, around: nil) }
        }
    }

    /// Other people in the background, small things: what Clean Up offers by itself.
    static func distractions(in image: CGImage) async -> [CleanStroke] {
        let (people, small): ([CGRect], [CleanStroke]) = await VisionWork.run(.userInitiated) {
            let who = VNDetectHumanRectanglesRequest(); who.upperBodyOnly = false
            try? VNImageRequestHandler(cgImage: image).perform([who])
            let boxes = (who.results ?? []).filter { $0.confidence > 0.4 }.map { r in
                CGRect(x: r.boundingBox.minX, y: 1 - r.boundingBox.maxY, width: r.boundingBox.width, height: r.boundingBox.height)
            }
            let all = foreground(in: image).compactMap { m -> (outline: CleanStroke, box: CGRect, area: Double)? in
                guard let o = outline(m, around: nil) else { return nil }
                let xs = o.points.map(\.x), ys = o.points.map(\.y)
                return (o, CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!), area(m))
            }
            let pick = MagicBrush.distractions(people: boxes, things: all.map { ($0.box, $0.area) })
            return (pick.people.map { boxes[$0] }, pick.things.map { all[$0].outline })
        }
        var out: [CleanStroke] = []
        for b in people {
            if Task.isCancelled { return [] }
            if let o = await person(b, in: image) { out.append(o) }
        }
        return out + small
    }

    /// One person, looked at closely: in the whole photo Vision tells only the first few apart.
    private static func person(_ box: CGRect, in image: CGImage) async -> CleanStroke? {
        let part = box.insetBy(dx: -max(0.3 * box.width, 0.01), dy: -max(0.12 * box.height, 0.01)).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        let W = CGFloat(image.width), H = CGFloat(image.height)
        guard let near = image.cropping(to: CGRect(x: part.minX * W, y: part.minY * H, width: part.width * W, height: part.height * H).integral), near.width > 15, near.height > 15 else { return nil }
        let inside = CGRect(x: (box.minX - part.minX) / part.width, y: (box.minY - part.minY) / part.height, width: box.width / part.width, height: box.height / part.height)
        #if canImport(MediaIntelligence)
        if #available(iOS 27, *), let mask = await cut(.box(inside), near), let o = await outline(mask, around: nil) { return o.out(of: part) }
        #endif
        let found: CleanStroke? = await VisionWork.run(.userInitiated) { () -> CleanStroke? in
            let w = 96, h = 96
            var ink = [UInt8](repeating: 0, count: w * h)
            for y in 0..<h { for x in 0..<w where inside.contains(CGPoint(x: (Double(x) + 0.5) / Double(w), y: (Double(y) + 0.5) / Double(h))) { ink[y * w + x] = 255 } }
            func hit(_ m: CGImage) -> Int { plane(m, w, h).map { p in zip(p, ink).reduce(0) { $0 + ($1.0 > 127 && $1.1 > 127 ? 1 : 0) } } ?? 0 }
            let best = persons(in: near).map { ($0, hit($0)) }.max { $0.1 < $1.1 }
            guard let best, best.1 > w * h / 20 else { return nil }
            return outline(best.0, around: nil)
        }
        return found?.out(of: part)
    }

    // MARK: Masks

    #if canImport(MediaIntelligence)
    private enum Seed { case points([CGPoint]), box(CGRect) }
    @available(iOS 27, *)
    private static func cut(_ seed: Seed, _ image: CGImage) async -> CGImage? {
        // y runs up in Vision
        func up(_ p: CGPoint) -> NormalizedPoint { NormalizedPoint(x: p.x, y: 1 - p.y) }
        let r: GenerateIterativeSegmentationRequest
        switch seed {
        case .points(let p):
            guard let first = p.first else { return nil }
            r = GenerateIterativeSegmentationRequest(seedPoint: up(first), nil)
            for q in p.dropFirst() { try? r.addIncludedPoint(up(q)) }
        case .box(let b):
            r = GenerateIterativeSegmentationRequest(seedBox: NormalizedRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height), nil)
        }
        guard case .ready = await r.assetStatus else {
            Task.detached(priority: .utility) {
                do { try await r.downloadAssets() } catch { Log.note("select a thing: \(error.localizedDescription)") }
            }
            return nil
        }
        r.qualityLevel = .accurate
        guard let found = try? await r.perform(on: image, orientation: nil) else { return nil }
        return try? found.cgImage
    }
    #endif

    // From here on only on `VisionWork`'s queue.

    /// People first: next to each other they are one thing for the other request.
    private static func things(in image: CGImage) -> [CGImage] { persons(in: image) + foreground(in: image) }
    private static func persons(in image: CGImage) -> [CGImage] {
        let h = VNImageRequestHandler(cgImage: image), r = VNGeneratePersonInstanceMaskRequest()
        guard (try? h.perform([r])) != nil, let o = r.results?.first else { return [] }
        return o.allInstances.compactMap { i in (try? o.generateScaledMaskForImage(forInstances: [i], from: h)).flatMap(picture) }
    }
    private static func foreground(in image: CGImage) -> [CGImage] {
        let h = VNImageRequestHandler(cgImage: image), r = VNGenerateForegroundInstanceMaskRequest()
        guard (try? h.perform([r])) != nil, let o = r.results?.first else { return [] }
        return o.allInstances.compactMap { i in (try? o.generateScaledMaskForImage(forInstances: [i], from: h)).flatMap(picture) }
    }

    private static let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
    /// A mask as a gray picture of at most 512 points
    private static func picture(_ b: CVPixelBuffer) -> CGImage? {
        let i = CIImage(cvPixelBuffer: b), k = min(1, 512 / max(i.extent.width, i.extent.height))
        let s = i.transformed(by: CGAffineTransform(scaleX: k, y: k))
        return context.createCGImage(s, from: s.extent.integral, format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
    }
    private static func plane(_ m: CGImage, _ w: Int, _ h: Int) -> [UInt8]? {
        var px = [UInt8](repeating: 0, count: w * h)
        let ok = px.withUnsafeMutableBytes { b -> Bool in
            guard let c = CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            c.interpolationQuality = .medium
            c.draw(m, in: CGRect(x: 0, y: 0, width: w, height: h)); return true
        }
        return ok ? px : nil
    }
    private static func area(_ m: CGImage) -> Double { plane(m, 128, 128).map { Double($0.count { $0 > 127 }) / Double($0.count) } ?? 0 }
    private static func holds(_ m: CGImage, _ p: CGPoint) -> Bool {
        guard let v = plane(m, 128, 128), area(m) < 0.6 else { return false }
        return v[min(127, max(0, Int(p.y * 128))) * 128 + min(127, max(0, Int(p.x * 128)))] > 127
    }

    private static func outline(_ mask: CGImage, around p: CGPoint?) async -> CleanStroke? {
        await VisionWork.run(.userInitiated) { () -> CleanStroke? in outline(mask, around: p) }
    }
    /// The white area around p in a mask, else its largest one
    private static func outline(_ mask: CGImage, around p: CGPoint?) -> CleanStroke? {
        let find = VNDetectContoursRequest()
        find.detectsDarkOnLight = false; find.contrastAdjustment = 1; find.maximumImageDimension = 512
        guard (try? VNImageRequestHandler(cgImage: mask).perform([find])) != nil, let all = find.results?.first else { return nil }
        func size(_ c: VNContour) -> CGFloat { let b = c.normalizedPath.boundingBox; return b.width * b.height }
        let q = p.map { CGPoint(x: $0.x, y: 1 - $0.y) }
        let around = all.topLevelContours.filter { c in q.map { c.normalizedPath.contains($0) } ?? true }.max { size($0) < size($1) }
        guard let c = around, let line = try? c.polygonApproximation(epsilon: 0.002), line.pointCount > 2 else { return nil }
        let points = line.normalizedPoints.map { CGPoint(x: CGFloat($0.x), y: 1 - CGFloat($0.y)) }
        let inside = abs(zip(points, points.dropFirst() + points.prefix(1)).reduce(0) { $0 + $1.0.x * $1.1.y - $1.1.x * $1.0.y }) / 2
        guard inside > 0.00002, inside < 0.6 else { return nil }
        return CleanStroke(points: points, width: 0.012, filled: true)
    }
}
