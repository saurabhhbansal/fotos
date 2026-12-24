import Foundation
import os
import CoreGraphics
import ImageIO
import CoreImage
import CoreML
import Vision

extension FaceModel {
    /// The model whose vectors are compared on this device: the best one in the app that works.
    static var current: FaceModel { FaceEmbedder.shared?.model ?? .sface }
}

/// Face identity on the iPhone: Vision finds the face and its landmarks, the face is aligned to the standard
/// five-point template (eyes, nose, mouth corners) and the face model (`FaceModel`) turns it into a vector.
/// Faces of the same person have vectors pointing the same way (cosine similarity).
final class FaceEmbedder: @unchecked Sendable {
    /// `static let`: created once, thread-safely, on first use. Only the files are looked up here; the model itself
    /// is loaded on the first face (off the main thread – on a CPU-only simulator that takes half a minute).
    static let shared: FaceEmbedder? = {
        #if os(iOS)
        let found = FaceModel.all.compactMap { m in
            Bundle.main.url(forResource: m.resource, withExtension: "mlmodelc").map { (model: m, url: $0) }
        }
        return found.isEmpty ? nil : FaceEmbedder(lazy: found)
        #else
        return nil
        #endif
    }()

    /// What the model says about a face.
    struct Identity { let vector: [Float]; let strength: Float; let model: String }

    /// Models in the app, best first. One that fails to load is dropped and the next one used.
    private var choices: [(model: FaceModel, url: URL)]
    private var loaded: MLModel?
    /// Loaded for the processor only (`Processors`)
    private var onCPU = false
    private var loadFailed = false
    private let lock = NSLock()
    /// Own lock: asking whether the model works must not wait for a face being embedded (or the model loading).
    private let flagLock = NSLock()
    static let ci = CIContext(options: [.cacheIntermediates: false])
    static let log = Logger(subsystem: "org.homeroll.drime", category: "faces")

    /// Loads the model now (the macOS check wants to know at once whether it works).
    init(compiled url: URL, model: FaceModel = .sface) throws {
        choices = [(model, url)]
        loaded = try Self.load(url)
    }

    private init(lazy found: [(model: FaceModel, url: URL)]) { choices = found }

    private static func load(_ url: URL, cpu: Bool = false) throws -> MLModel {
        try MLModel(contentsOf: url, configuration: Processors.models(cpu: cpu))
    }

    /// False once no model could be loaded: faces are then not analyzed again for it.
    var works: Bool { flagLock.withLock { !loadFailed } }
    /// The model in use (or about to be, before the first face).
    var model: FaceModel { flagLock.withLock { choices[0].model } }

    /// Caller holds `lock`.
    private func ready() -> MLModel? {
        let cpu = Processors.onlyCPU
        if onCPU != cpu { loaded = nil; onCPU = cpu }
        while loaded == nil, works {
            let (m, url) = flagLock.withLock { choices[0] }
            do { loaded = try Self.load(url, cpu: cpu) } catch {
                Self.log.error("face model \(m.id, privacy: .public) failed to load: \(error.localizedDescription, privacy: .public)")
                flagLock.withLock { if choices.count > 1 { choices.removeFirst() } else { loadFailed = true } }
            }
        }
        return loaded
    }

    /// ArcFace/SFace template for a 112×112 crop (pixels, origin top left).
    static let template: [CGPoint] = [CGPoint(x: 38.2946, y: 51.6963), CGPoint(x: 73.5318, y: 51.5014),
                                      CGPoint(x: 56.0252, y: 71.7366), CGPoint(x: 41.5493, y: 92.3655),
                                      CGPoint(x: 70.7299, y: 92.2041)]

    /// The five points of a face in pixel coordinates of the picture, origin bottom left (Vision and Core Image):
    /// image-left eye, image-right eye, nose tip, image-left and image-right mouth corner.
    static func points(_ f: VNFaceObservation, width: Int, height: Int) -> [CGPoint]? {
        let W = CGFloat(width), H = CGFloat(height), bb = f.boundingBox
        // Landmark points are normalized to the face's bounding box (origin bottom left): map them into the picture
        // ourselves (VNImagePointForFaceLandmarkPoint's formula) – pointsInImage gave rotated, far too small
        // layouts on iOS, so the model saw a single eye instead of a face.
        func img(_ p: CGPoint) -> CGPoint { CGPoint(x: (bb.minX + p.x * bb.width) * W, y: (bb.minY + p.y * bb.height) * H) }
        func centre(_ r: VNFaceLandmarkRegion2D?) -> CGPoint? {
            guard let r, r.pointCount > 0 else { return nil }
            let p = r.normalizedPoints.map(img)
            return CGPoint(x: p.map(\.x).reduce(0, +) / CGFloat(p.count), y: p.map(\.y).reduce(0, +) / CGFloat(p.count))
        }
        // Where the five points sit in a typical frontal face box (from the top): the framing used when the
        // landmarks disagree with the box – the same face always gets the same crop, whatever the picture size
        let fx: [CGFloat] = [0.31, 0.69, 0.50, 0.35, 0.65], fy: [CGFloat] = [0.40, 0.40, 0.60, 0.80, 0.80]
        let template = (0..<5).map { CGPoint(x: (bb.minX + fx[$0] * bb.width) * W, y: (bb.maxY - fy[$0] * bb.height) * H) }
        if let l = f.landmarks,
           let e1 = centre(l.leftPupil) ?? centre(l.leftEye), let e2 = centre(l.rightPupil) ?? centre(l.rightEye),
           let lips = l.outerLips, lips.pointCount >= 2 {
            let mouth = lips.normalizedPoints.map(img)
            if let m1 = mouth.min(by: { $0.x < $1.x }), let m2 = mouth.max(by: { $0.x < $1.x }),
               let n = l.noseCrest.flatMap({ r in r.normalizedPoints.map(img).min(by: { $0.y < $1.y }) }) ?? centre(l.nose) {
                let eyes = [e1, e2].sorted { $0.x < $1.x }
                let pts = [eyes[0], eyes[1], n, m1, m2]
                let box = CGRect(x: bb.minX * W, y: bb.minY * H, width: bb.width * W, height: bb.height * H)
                // a tilted head: judge the points with the tilt of the eyes taken back, so its landmarks count too
                // (the straight framing below would hand the model a tilted face)
                let tilt = atan2(eyes[1].y - eyes[0].y, eyes[1].x - eyes[0].x)
                let level = abs(tilt) < 1 ? pts.map { turn($0, by: -tilt, around: CGPoint(x: box.midX, y: box.midY)) } : pts
                // landmarks refine the framing only when every point is close to where the box expects it
                let close = zip(level, template).allSatisfy { hypot($0.x - $1.x, $0.y - $1.y) < box.width * 0.18 }
                if close, plausible(level, box: box) { return pts }
            }
        }
        return template
    }

    private static func turn(_ p: CGPoint, by angle: CGFloat, around c: CGPoint) -> CGPoint {
        let dx = p.x - c.x, dy = p.y - c.y
        return CGPoint(x: c.x + dx * cos(angle) - dy * sin(angle), y: c.y + dx * sin(angle) + dy * cos(angle))
    }

    /// Eyes a sensible distance apart, above the nose and the mouth, everything near the face box.
    static func plausible(_ p: [CGPoint], box: CGRect) -> Bool {
        let eyeDist = hypot(p[1].x - p[0].x, p[1].y - p[0].y)
        guard eyeDist > box.width * 0.2, eyeDist < box.width * 0.8 else { return false }
        let eyeY = (p[0].y + p[1].y) / 2, mouthY = (p[3].y + p[4].y) / 2
        guard eyeY > p[2].y, p[2].y > mouthY else { return false }   // y grows upwards
        let near = box.insetBy(dx: -box.width * 0.3, dy: -box.height * 0.3)
        return p.allSatisfy { near.contains($0) }
    }

    /// Least-squares similarity transform (scale, rotation, shift) taking `src` onto `dst`.
    static func similarity(_ src: [CGPoint], _ dst: [CGPoint]) -> CGAffineTransform {
        let n = CGFloat(src.count)
        let ms = CGPoint(x: src.map(\.x).reduce(0, +) / n, y: src.map(\.y).reduce(0, +) / n)
        let md = CGPoint(x: dst.map(\.x).reduce(0, +) / n, y: dst.map(\.y).reduce(0, +) / n)
        var dot: CGFloat = 0, cross: CGFloat = 0, norm: CGFloat = 0
        for (s, d) in zip(src, dst) {
            let sx = s.x - ms.x, sy = s.y - ms.y, dx = d.x - md.x, dy = d.y - md.y
            dot += sx * dx + sy * dy; cross += sx * dy - sy * dx; norm += sx * sx + sy * sy
        }
        guard norm > 0 else { return .identity }
        let a = dot / norm, b = cross / norm
        return CGAffineTransform(a: a, b: b, c: -b, d: a, tx: md.x - (a * ms.x - b * ms.y), ty: md.y - (b * ms.x + a * ms.y))
    }

    /// The face cut out and aligned like the model was trained on (112×112).
    static func aligned(_ image: CIImage, points: [CGPoint]) -> CGImage? {
        // template is top-left based; Core Image works bottom-left
        let dst = template.map { CGPoint(x: $0.x, y: 112 - $0.y) }
        let t = similarity(points, dst)
        // a big face shrinks a lot: average its pixels instead of picking some (jagged crops look like other people)
        let out = image.transformed(by: t, highQualityDownsample: true).cropped(to: CGRect(x: 0, y: 0, width: 112, height: 112))
        return ci.createCGImage(out, from: CGRect(x: 0, y: 0, width: 112, height: 112),
                                format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    func embed(_ face: CGImage) -> Identity? {
        let out: (MLFeatureProvider, String)? = lock.withLock {
            guard let net = ready() else { return nil }
            guard let constraint = net.modelDescription.inputDescriptionsByName["face"]?.imageConstraint else {
                Self.log.error("face model has no image input named face: \(net.modelDescription.inputDescriptionsByName.keys.joined(separator: ","), privacy: .public)")
                return nil
            }
            do {
                let input = try MLFeatureValue(cgImage: face, constraint: constraint, options: nil)
                return (try net.prediction(from: MLDictionaryFeatureProvider(dictionary: ["face": input])), model.id)
            } catch {
                Self.log.error("face embedding failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        guard let out, let arr = out.0.featureValue(for: "embedding")?.multiArrayValue, arr.count >= 64 else { return nil }
        var v = (0..<arr.count).map { arr[$0].floatValue }
        let len = sqrt(v.reduce(0) { $0 + $1 * $1 })
        guard len > 0, len.isFinite else { return nil }
        for i in v.indices { v[i] /= len }
        return Identity(vector: v, strength: len, model: out.1)
    }

    /// A face to look at: Vision's observation (with landmarks when it found some), how sure the detector was,
    /// and how far the head is turned.
    struct Candidate {
        let face: VNFaceObservation
        let confidence: Float
        let yaw: Float
        /// The quality noted before, for a face that is only looked at again.
        var quality: Float?
    }

    /// Faces of one picture (upright CGImage) with their identity vectors.
    static func faces(_ candidates: [Candidate], in image: CGImage, embedder: FaceEmbedder?) -> [DetectedFace] {
        let W = image.width, H = image.height
        let ciImage = CIImage(cgImage: image)
        var out: [DetectedFace] = []
        for c in candidates {
            let b = c.face.boundingBox
            // frontal faces cluster best; strong profiles are kept (counted) but not used for identity
            // Vision reports yaw in 45° steps: 0 and ±45° are fine for identity, ±90° (profile) is not;
            // roll is undone by the alignment
            let yaw = abs(c.yaw)
            let frontal: Float = yaw > 1.2 ? 0.3 : (yaw > 0.5 ? 0.85 : 1)
            let quality = c.quality ?? (c.confidence * frontal * 1000).rounded() / 1000
            var f = DetectedFace(x: Float(b.minX), y: Float(1 - b.maxY), w: Float(b.width), h: Float(b.height),
                                 quality: quality, pixels: Float(b.width) * Float(W))
            if let embedder, f.wantsEmbedding {
                if let p = points(c.face, width: W, height: H), let crop = aligned(ciImage, points: p) {
                    if let id = embedder.embed(crop) {
                        f.embedding = id.vector; f.strength = id.strength; f.model = id.model
                    }
                    #if DEBUG && targetEnvironment(simulator)
                    debugDump(crop)   // the smoke test prints these: what the model really sees
                    #endif
                }
                if embedder.works { f.tried = true; f.triedWith = embedder.model.id }
            }
            out.append(f)
        }
        return out
    }

    #if DEBUG && targetEnvironment(simulator)
    nonisolated(unsafe) private static var dumped = 0
    private static func debugDump(_ img: CGImage) {
        guard dumped < 8 else { return }
        dumped += 1
        try? FileManager.default.createDirectory(atPath: "/tmp/hr-shots", withIntermediateDirectories: true)
        let url = URL(fileURLWithPath: "/tmp/hr-shots/face-crop-\(dumped).png")
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
    }
    #endif

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        var s: Float = 0
        for i in 0..<min(a.count, b.count) { s += a[i] * b[i] }
        return s
    }
}
