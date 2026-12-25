// People checks: the clustering (clustering.swift), then each face model on real photos (when given).
import Foundation
import CoreGraphics
import ImageIO
import CoreML
import Vision

func loadImage(_ path: String) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

func peopleChecks(models: [(FaceModel, String?)], faces dir: String?) throws {
    clusteringChecks()
    peopleEditsChecks()
    appleGroupChecks()
    peopleFitChecks()
    for (kind, path) in models {
        guard let path, let dir else { print("SKIP \(kind.id) (no model given)"); continue }
        print("face model \(kind.id)")
        try faceModelChecks(kind, model: path, faces: dir)
    }
}

func faceModelChecks(_ kind: FaceModel, model: String, faces dir: String) throws {
    let compiled = try MLModel.compileModel(at: URL(fileURLWithPath: model))
    let embedder = try FaceEmbedder(compiled: compiled, model: kind)
    let files = (try FileManager.default.contentsOfDirectory(atPath: dir)).filter { $0.hasSuffix(".jpg") || $0.hasSuffix(".png") }.sorted()
    var vectors: [String: [Float]] = [:]
    for f in files {
        guard let img = loadImage("\(dir)/\(f)") else { continue }
        let found = try VisionAnalyzer.analyze(img, embedder: embedder, clip: nil).faces
        let best = found.filter { $0.embedding != nil }.max { $0.w < $1.w }
        print("faces in \(f): \(found.count), with identity: \(found.filter { $0.embedding != nil }.count)",
              found.map { "q=\($0.quality) w=\($0.w)" })
        if let e = best?.embedding { vectors[f] = e }
        check("vector of \(f) says which model made it", best.map { $0.comparable(kind) } ?? false,
              "strength \(best?.strength ?? 0), \(best?.pixels ?? 0) px")
    }
    // the faces-only pass (photos analysed before, only the face vectors due) finds the same faces and vectors
    if let first = files.first, let img = loadImage("\(dir)/\(first)"), let a = vectors[first] {
        let only = try VisionAnalyzer.faces(img, embedder: embedder)
        let full = try VisionAnalyzer.analyze(img, embedder: embedder, clip: nil).faces
        check("faces-only pass finds the same faces", only.count == full.count, "\(only.count) vs \(full.count)")
        if let b = only.filter({ $0.embedding != nil }).max(by: { $0.w < $1.w })?.embedding {
            let s = FaceEmbedder.cosine(a, b)
            check("faces-only pass gives the same identity", s >= 0.99, "cos \(s)")
        } else { check("faces-only pass gives an identity vector", false) }
    }
    // same picture shifted and scaled: still the same person
    if let first = files.first, let img = loadImage("\(dir)/\(first)"), let a = vectors[first] {
        let crop = img.cropping(to: CGRect(x: img.width / 12, y: img.height / 14, width: img.width * 10 / 12, height: img.height * 12 / 14))!
        let found = try VisionAnalyzer.analyze(crop, embedder: embedder, clip: nil).faces
        if let b = found.filter({ $0.embedding != nil }).max(by: { $0.w < $1.w })?.embedding {
            let s = FaceEmbedder.cosine(a, b)
            check("same face after crop is the same person", s >= kind.tuning.join, "cos \(s)")
        } else { check("face found again after crop", false) }
    }
    let keys = vectors.keys.sorted()
    check("identity vectors for the test faces", keys.count >= 2, "\(keys.count)")
    if keys.count >= 2 {
        let s = FaceEmbedder.cosine(vectors[keys[0]]!, vectors[keys[1]]!)
        check("different people are apart", s < kind.tuning.join, "cos \(s)")
    }
}
