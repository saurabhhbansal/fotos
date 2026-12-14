// People checks: the face model on real photos (when given), and the clustering on synthetic identity vectors.
import Foundation
import CoreGraphics
import ImageIO
import CoreML
import Vision

func loadImage(_ path: String) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

func peopleChecks(model: String?, faces dir: String?) throws {
    // 1. Clustering: 5 made-up people × 20 photos, plus 8 strangers seen once
    var rng = SystemRandomNumberGenerator()
    func randomUnit() -> [Float] { PeopleClusterer.normalized((0..<128).map { _ in Float.random(in: -1...1, using: &rng) }) }
    func near(_ c: [Float], _ noise: Float) -> [Float] {
        PeopleClusterer.normalized(zip(c, randomUnit()).map { $0 + noise * $1 })
    }
    let store = FaceStore.shared
    store.reset()
    let centres = (0..<5).map { _ in randomUnit() }
    var truth: [String: Int] = [:]
    for (k, c) in centres.enumerated() {
        for i in 0..<20 {
            let asset = "p\(k)-\(i)"
            store.put(asset: asset, [DetectedFace(x: 0.3, y: 0.3, w: 0.2, h: 0.2, quality: 0.9, embedding: near(c, 0.6))])
            truth[asset] = k
        }
    }
    for i in 0..<8 { store.put(asset: "stranger-\(i)", [DetectedFace(x: 0.3, y: 0.3, w: 0.2, h: 0.2, quality: 0.9, embedding: randomUnit())]) }
    let sample = near(centres[0], 0.6)
    print("same-person cosine ≈", PeopleClusterer.dot(sample, near(centres[0], 0.6)), "different ≈", PeopleClusterer.dot(sample, centres[1]))
    let r = PeopleClusterer.run(store)
    let people = store.shown(withHidden: true)
    check("clustering finds 5 people", people.count == 5, "found \(people.count), created \(r.created)")
    var pure = true
    for p in people {
        let ks = Set(store.assets(of: p.id).compactMap { truth[$0] })
        if ks.count != 1 { pure = false }
    }
    check("every person is one identity", pure)
    check("strangers stay unassigned", (0..<8).allSatisfy { store.faces(of: "stranger-\($0)").first?.person == nil })

    // a new photo of person 2 joins them
    store.put(asset: "new-2", [DetectedFace(x: 0.3, y: 0.3, w: 0.2, h: 0.2, quality: 0.9, embedding: near(centres[2], 0.6))])
    let r2 = PeopleClusterer.run(store)
    let p2 = store.faces(of: "p2-0").first?.person
    check("new photo joins the right person", p2 != nil && store.faces(of: "new-2").first?.person == p2, "joined \(r2.joined)")

    // "Not this person" sticks, naming and merging work
    if let p2 {
        store.reject(asset: "new-2", person: p2)
        PeopleClusterer.run(store)
        check("rejected face does not come back", store.faces(of: "new-2").first?.person != p2)
        store.updatePerson(p2) { $0.name = "Test Person" }
        let other = store.faces(of: "p3-0").first!.person!
        store.merge(into: p2, [other])
        check("merge moves the faces", store.faces(of: "p3-5").first?.person == p2 && store.person(other) == nil)
        check("merged person keeps the name", store.person(p2)?.name == "Test Person")
        let hits = PeopleSuggestions.similar(to: p2)
        check("suggestions exclude rejected faces", !hits.contains { $0.face.asset == "new-2" })
    }
    store.reset()

    // Identical centroids force the automatic merge path. Corrections outside the visible
    // library still matter because merging a person changes every one of their faces.
    let vector: [Float] = [1] + Array(repeating: 0, count: 127)
    let face = DetectedFace(x: 0.3, y: 0.3, w: 0.2, h: 0.2, quality: 0.9, embedding: vector)
    func add(_ asset: String, to person: PersonRecord) {
        store.put(asset: asset, [face])
        var record = store.faces(of: asset)[0]
        record.person = person.id
        store.update([record])
    }
    func mergeCase(_ setup: (PersonRecord, PersonRecord) -> Void) -> (target: String, source: String, merged: Int) {
        store.reset()
        let target = store.createPerson("Named"), source = store.createPerson()
        add("base", to: target)
        add("candidate", to: source)
        setup(target, source)
        let result = PeopleClusterer.run(store, library: ["base", "candidate"])
        return (target.id, source.id, result.merged)
    }
    let confirmed = mergeCase { _, source in
        add("offscreen", to: source)
        store.assign("offscreen#0", to: source.id)
    }
    check("automatic merge preserves a manually confirmed unnamed person", confirmed.merged == 0
          && store.person(confirmed.source) != nil && store.face("offscreen#0")?.person == confirmed.source)
    let excluded = mergeCase { _, source in
        add("offscreen", to: source)
        store.reject(asset: "offscreen", person: source.id)
    }
    check("a rejected person ID remains valid", excluded.merged == 0 && store.person(excluded.source) != nil)
    let rejected = mergeCase { target, source in
        add("conflict", to: target)
        store.reject(asset: "conflict", person: target.id)
        add("conflict", to: source)
    }
    check("rejection blocks the entire merge without leaving a dangling person ID",
          rejected.merged == 0 && store.person(rejected.source) != nil
          && store.assets(of: rejected.source) == ["conflict", "candidate"])
    let duplicate = mergeCase { _, _ in }
    check("an uncorrected duplicate still merges", duplicate.merged == 1 && store.person(duplicate.source) == nil
          && store.face("candidate#0")?.person == duplicate.target && store.face("candidate#0")?.manual == false)
    store.reset()

    // Even identical embeddings must not join two detections of the same photo.
    var secondFace = face
    secondFace.x = 0.7
    let originalGroup = store.createPerson()
    for i in 0..<5 {
        let id = "pair-\(i)"
        store.put(asset: id, [face, secondFace])
        store.update(store.faces(of: id).map { f in var g = f; g.person = originalGroup.id; return g })
    }
    PeopleClusterer.run(store, regroup: true)
    check("regroup separates co-occurring faces and blocks re-merging", (0..<5).allSatisfy {
        Set(store.faces(of: "pair-\($0)").compactMap(\.person)).count == 2
    })
    store.reset()
    let anchor = store.createPerson("Anchor")
    add("base", to: anchor)
    store.put(asset: "pair", [face, secondFace])
    PeopleClusterer.run(store)
    check("a person can join a photo only once", store.faces(of: "pair").filter { $0.person == anchor.id }.count == 1)
    store.assign("pair#0", to: anchor.id)
    PeopleClusterer.run(store, regroup: true)
    check("manual assignments survive regrouping", store.face("pair#0")?.person == anchor.id && store.face("pair#0")?.manual == true)
    store.reset()

    var scored = face
    scored.captureQuality = 0.9
    var other = secondFace
    other.captureQuality = 0.2
    store.put(asset: "rescan", [face, secondFace])
    let kept = store.createPerson("Kept")
    store.assign("rescan#1", to: kept.id)
    store.refreshDetections(asset: "rescan", found: [other, scored])
    check("Vision refresh follows position instead of detection order",
          store.face("rescan#0")?.face.captureQuality == 0.9 && store.face("rescan#1")?.person == kept.id)
    check("ambiguous or missing detections keep previous records",
          store.refreshDetections(asset: "rescan", found: [face, scored]) == 0 && store.faces(of: "rescan").count == 2)
    check("capture quality ranks covers without changing identity eligibility", scored.coverScore > other.coverScore && scored.usable == other.usable)
    let unrelated: [Float] = [0, 1] + Array(repeating: 0, count: 126)
    check("one lookalike cannot admit a stranger", !PeopleClusterer.supported(vector, by: [vector, unrelated, unrelated]))
    check("two corroborating matches admit a face", PeopleClusterer.supported(vector, by: [vector, vector, unrelated]))
    store.reset()

    // A local assignment or rejection can exist before the face has an embedding.
    let local = store.createPerson("Local"), remote = store.createPerson("Remote")
    var pending = face
    pending.embedding = nil
    func adopt(_ asset: String) -> Bool {
        store.adopt(asset: asset, [FaceRecord(id: "\(asset)#0", asset: asset, face: face, person: remote.id)])
    }
    store.put(asset: "manual", [pending])
    store.assign("manual#0", to: local.id)
    check("import preserves a local confirmation without a vector",
          !adopt("manual") && store.face("manual#0")?.person == local.id)
    store.put(asset: "rejected", [pending])
    store.assign("rejected#0", to: remote.id)
    store.reject(asset: "rejected", person: remote.id)
    check("import preserves a local rejection without a vector",
          !adopt("rejected") && store.face("rejected#0")?.rejected.contains(remote.id) == true)
    store.put(asset: "missing", [pending])
    check("import still fills missing vectors once",
          adopt("missing") && store.face("missing#0")?.face.embedding == vector && !adopt("missing"))
    store.reset()

    // 2. The face model on real photos
    guard let model, let dir else { print("SKIP face model (no model given)"); return }
    let compiled = try MLModel.compileModel(at: URL(fileURLWithPath: model))
    let embedder = try FaceEmbedder(compiled: compiled)
    let files = (try FileManager.default.contentsOfDirectory(atPath: dir)).filter { $0.hasSuffix(".jpg") || $0.hasSuffix(".png") }.sorted()
    var vectors: [String: [Float]] = [:]
    for f in files {
        guard let img = loadImage("\(dir)/\(f)") else { continue }
        let found = try VisionAnalyzer.analyze(img, embedder: embedder, clip: nil).faces
        let best = found.filter { $0.embedding != nil }.max { $0.w < $1.w }
        print("faces in \(f): \(found.count), with identity: \(found.filter { $0.embedding != nil }.count)",
              found.map { "q=\($0.quality) w=\($0.w)" })
        if let e = best?.embedding { vectors[f] = e }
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
            check("same face after crop is the same person", s >= PeopleClusterer.join, "cos \(s)")
        } else { check("face found again after crop", false) }
    }
    let keys = vectors.keys.sorted()
    check("identity vectors for the test faces", keys.count >= 2, "\(keys.count)")
    if keys.count >= 2 {
        let s = FaceEmbedder.cosine(vectors[keys[0]]!, vectors[keys[1]]!)
        check("different people are apart", s < PeopleClusterer.join, "cos \(s)")
    }
}
