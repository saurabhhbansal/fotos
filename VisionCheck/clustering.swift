// Clustering, corrections, storage and contact matching on made-up vectors: no Vision, no model, runs anywhere
// (also on Linux with a stand-in for Accelerate, see docs/people-quality.md).
import Foundation

func clusteringChecks() {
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
    store.reset()

    // One wrong face in a person must not bring in its friends.
    let stranger: [Float] = [0, 1] + Array(repeating: 0, count: 126)
    func alone(_ v: [Float], model: String? = nil) -> DetectedFace {
        DetectedFace(x: 0.3, y: 0.3, w: 0.2, h: 0.2, quality: 0.9, embedding: v, tried: true, model: model, triedWith: model)
    }
    let host = store.createPerson("Host")
    for i in 0..<6 { add("host-\(i)", to: host) }
    store.put(asset: "odd", [alone(stranger)])
    store.update(store.faces(of: "odd").map { f in var g = f; g.person = host.id; return g })
    for i in 0..<2 { store.put(asset: "friend-\(i)", [alone(stranger)]) }
    PeopleClusterer.run(store)
    check("one wrong face does not bring in its friends", (0..<2).allSatisfy { store.face("friend-\($0)#0")?.person == nil })
    // … and regrouping lets go of it, unless somebody put it there
    PeopleClusterer.run(store, regroup: true)
    check("regrouping lets a stranger leave a named person", store.face("odd#0")?.person != host.id
          && (0..<6).allSatisfy { store.face("host-\($0)#0")?.person == host.id })
    store.assign("odd#0", to: host.id)
    PeopleClusterer.run(store, regroup: true)
    check("a face put there by hand stays", store.face("odd#0")?.person == host.id)
    store.reset()

    // Groups keep their ID when they are formed anew (pins point to it).
    let unnamed = store.createPerson()
    for i in 0..<4 { add("same-\(i)", to: unnamed) }
    PeopleClusterer.run(store, regroup: true)
    check("a group formed anew keeps its ID", store.assets(of: unnamed.id).count == 4 && store.allPeople().count == 1)

    // Vectors of different models are never compared; people keep their faces until those have new vectors.
    let long: [Float] = [1] + Array(repeating: 0, count: 511)
    for i in 0..<3 { store.put(asset: "new-\(i)", [alone(long, model: FaceModel.ghostface.id)]) }
    let r3 = PeopleClusterer.run(store, model: .ghostface)
    check("no new people while known faces wait for the new model", r3.created == 0 && store.assets(of: unnamed.id).count == 4)
    check("faces of the older model are due", store.needsEmbedding("same-0", model: .ghostface) && !store.needsEmbedding("new-0", model: .ghostface))
    check("a better vector is never replaced by a weaker model's", !store.needsEmbedding("new-0", model: .sface))
    for i in 0..<4 { store.put(asset: "same-\(i)", [alone(long, model: FaceModel.ghostface.id)]) }
    check("a new vector keeps the person", store.assets(of: unnamed.id).count == 4)
    PeopleClusterer.run(store, model: .ghostface)
    check("then new faces join", store.assets(of: unnamed.id).count == 7)
    store.reset()

    // Analyzed again: IDs stay with the place, and a face with a person is kept when it is not found.
    store.put(asset: "group", [face, secondFace])
    let keeper = store.createPerson("Keeper")
    store.assign("group#1", to: keeper.id)
    var third = face; third.x = 0.05; third.w = 0.1; third.h = 0.1
    store.put(asset: "group", [third, face])
    check("a face put to a person survives a pass that misses it", store.face("group#1")?.person == keeper.id
          && store.face("group#1")?.manual == true && store.faces(of: "group").count == 3)
    check("faces keep their IDs", store.face("group#0")?.face.x == face.x && Set(store.faces(of: "group").map(\.id)).count == 3)
    store.reset()

    // Storage: rows of earlier versions read as they are, new vectors survive in 8 bits.
    let old = #"{"id":"a#0","asset":"a","face":{"x":0.1,"y":0.2,"w":0.3,"h":0.4,"quality":0.9,"embedding":[0.6,0.8],"tried":true},"person":"p","manual":true,"rejected":["q"]}"#
    let row = try? JSONDecoder().decode(FaceRecord.self, from: Data(old.utf8))
    check("a row of an earlier version is read", row?.face.embedding == [0.6, 0.8] && row?.face.model == nil && row?.manual == true && row?.rejected == ["q"])
    let person = try? JSONDecoder().decode(PersonRecord.self, from: Data(#"{"id":"p","name":"N","hidden":false,"favorite":true,"created":0}"#.utf8))
    check("a person of an earlier version is read", person?.name == "N" && person?.favorite == true && person?.autoContact == nil)
    let wide = PeopleClusterer.normalized((0..<512).map { _ in Float.random(in: -1...1, using: &rng) })
    let again = (try? JSONEncoder().encode(alone(wide, model: "ghostface1"))).flatMap { try? JSONDecoder().decode(DetectedFace.self, from: $0) }
    check("a stored vector stays the same", again?.model == "ghostface1" && PeopleClusterer.dot(again?.embedding ?? wide.map { -$0 }, wide) > 0.999)

    // Contacts
    var fromContact = PersonRecord(id: "p", name: "One")
    fromContact.autoContact = "c1"; fromContact.notContacts = ["c2"]; fromContact.birthDate = "2000-01-01"
    let copy = fromContact.forCopy(remote: nil)
    check("nothing from the contacts goes into the copy in Drime", copy.name.isEmpty && copy.autoContact == nil && copy.notContacts == nil && copy.birthDate == nil)
    let typed = PersonRecord(id: "p", name: "Uno")
    check("a name typed elsewhere stays in the copy", fromContact.forCopy(remote: typed).name == "Uno")
    fromContact.adoptName(of: typed)
    check("a name typed elsewhere beats an automatic one", fromContact.name == "Uno" && fromContact.autoContact == nil)
    var mine = PersonRecord(id: "p", name: "Mine")
    mine.adoptName(of: typed)
    check("a name typed here is kept", mine.name == "Mine" && mine.forCopy(remote: typed).name == "Mine")
    func unit(_ i: Int, _ share: Float = 1, _ j: Int = 100) -> [Float] {
        var v = [Float](repeating: 0, count: 128); v[i] = share; v[j] += (1 - share * share).squareRoot(); return v
    }
    func look(_ i: Int) -> [PeopleClusterer.Look] { [PeopleClusterer.Look(sum: unit(i).map { $0 * 5 }, count: 5, confirmed: false)] }
    let cards = [ContactMatcher.Card(id: "c1", name: "One", birthDate: nil, vector: unit(1, 0.9)),
                 ContactMatcher.Card(id: "c2", name: "Two", birthDate: nil, vector: unit(2, 0.42)),
                 ContactMatcher.Card(id: "c3", name: "Three", birthDate: nil, vector: unit(3, 0.1))]
    let looks = ["p1": look(1), "p1b": look(1), "p2": look(2), "p3": look(3)]
    let t = FaceModel.sface.tuning
    let m = ContactMatcher.match(cards, looks, tuning: t)
    check("a clear contact photo names one person, a second one is asked", m.filter { $0.certain }.map(\.person) == ["p1"]
          && m.contains { $0.person == "p1b" && !$0.certain })
    check("a likely contact is asked, an unlikely one is not", m.contains { $0.person == "p2" && !$0.certain } && !m.contains { $0.person == "p3" })
    check("a refused contact is not proposed again", !ContactMatcher.match(cards, looks, refused: ["p1": ["c1"]], tuning: t).contains { $0.person == "p1" })
    store.reset()
    let auto = store.createPerson()
    store.updatePerson(auto.id) { $0.name = "One"; $0.autoContact = "c1" }
    store.updatePerson(auto.id) { $0.favorite = true }
    check("an automatic name stays marked", store.person(auto.id)?.autoContact == "c1")
    store.updatePerson(auto.id) { $0.name = "Uno" }
    check("a name given by hand is no longer automatic", store.person(auto.id)?.autoContact == nil && store.person(auto.id)?.name == "Uno")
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
}

/// What AI assistants may do with people (PeopleEdits), and taking it back
func peopleEditsChecks() {
    let store = FaceStore.shared
    store.reset()
    func unit(_ i: Int) -> [Float] { var v = [Float](repeating: 0, count: 128); v[i] = 1; return v }
    func face(_ i: Int, _ x: Float = 0.1) -> DetectedFace { DetectedFace(x: x, y: 0.3, w: 0.2, h: 0.2, quality: 0.9, embedding: unit(i)) }
    func who(_ id: String) -> String? { store.face(id)?.person }
    typealias E = PeopleEdits
    store.put(asset: "a", [face(1)]); store.put(asset: "b", [face(1)]); store.put(asset: "none", [])
    store.put(asset: "two", [face(2, 0.1), face(1, 0.6)])           // the second one is the same as in a and b
    store.put(asset: "twins", [face(1, 0.1), face(1, 0.6)])         // nobody can tell which
    let bob = store.createPerson("Bob")
    store.put(asset: "bob", [face(3)]); store.assign("bob#0", to: bob.id)

    let made = E.add(["a", "b", "two", "twins", "none", "bob"], to: "person-ai-1", new: "", listed: [bob.id], in: store, model: .sface)
    check("a new person takes the face that fits in each photo", made.applied == 3 && who("a#0") == "person-ai-1" && who("two#1") == "person-ai-1" && who("two#0") == nil)
    check("unclear, without a face and other people's: refused with the reason", made.refused == [E.unclear: 1, E.noFace: 1, E.someoneElse: 1] && who("bob#0") == bob.id)
    check("they count as put there by hand", store.face("a#0")?.manual == true)
    check("again: nothing new", E.add(["a"], to: "person-ai-1", listed: [bob.id], in: store, model: .sface).already == 1)

    let out = E.remove(["b"], from: "person-ai-1", in: store)
    check("not this person", out.applied == 1 && who("b#0") == nil)
    check("and an assistant cannot put it back against that", E.add(["b"], to: "person-ai-1", listed: [bob.id], in: store, model: .sface).refused == [E.ownerSaidNo: 1])
    let moved = E.add(["bob"], to: "person-ai-1", from: bob.id, listed: [bob.id], in: store, model: .sface)
    check("a face goes from one person to another when that is said", moved.applied == 1 && who("bob#0") == "person-ai-1")
    check("undo: back to Bob", moved.undo.map { E.restore($0, in: store) } == 1 && who("bob#0") == bob.id)
    check("undo: in the group again, without the no", out.undo.map { E.restore($0, in: store) } == 1 && who("b#0") == "person-ai-1" && store.face("b#0")?.rejected == [])

    let merged = E.merge([bob.id], into: "person-ai-1", in: store)
    check("merged, with the name", store.person(bob.id) == nil && who("bob#0") == "person-ai-1" && store.person("person-ai-1")?.name == "Bob")
    store.reject(asset: "bob", person: "person-ai-1")
    check("undo a merge: both people again", (merged.undo.map { E.restore($0, in: store) } ?? 0) > 0 && store.person(bob.id)?.name == "Bob" && store.person("person-ai-1")?.name == "")
    check("a face changed since stays as it is", who("bob#0") == nil)
    let hidden = E.hide(bob.id, in: store)
    check("hidden, and shown again", store.person(bob.id)?.hidden == true && hidden.undo.map { E.restore($0, in: store) } == 1 && store.person(bob.id)?.hidden == false)
    check("undo of making a person removes them again", (made.undo.map { E.restore($0, in: store) } ?? 0) == 4 && store.person("person-ai-1") == nil && who("a#0") == nil)
    let kept = (try? JSONEncoder().encode(merged.undo)).flatMap { try? JSONDecoder().decode(E.Undo.self, from: $0) }
    check("what undo needs survives saving", kept != nil && kept == merged.undo)
    store.reset()
}

/// Apple's groups (iOS 27) taken over, and what beta 7 left behind: faces without Apple's name, a second group of the same
/// person, boxes counted from the bottom.
func appleGroupChecks() {
    let store = FaceStore.shared
    store.reset()
    typealias G = ApplePeople.Grouped
    func raw(_ x: Double, _ y: Double) -> CGRect { CGRect(x: x, y: y, width: 0.2, height: 0.2) }
    func face(_ id: String?, _ r: CGRect) -> DetectedFace { DetectedFace(x: Float(r.minX), y: Float(r.minY), w: 0.2, h: 0.2, quality: 1, apple: id) }
    let seen = FaceStore.Seen(token: "t", edge: 1000)
    let named = (try? JSONEncoder().encode(face("A1", raw(0.1, 0.7)))).flatMap { try? JSONDecoder().decode(DetectedFace.self, from: $0) }
    check("Apple's name of a face is kept", named?.apple == "A1")

    // "a" and "b": names lost with a restart; "c" came later and became somebody else
    for a in ["a", "b", "c"] { store.put([(a, seen, [face(nil, raw(0.1, 0.7))])]) }
    let first = store.createPerson(), second = store.createPerson("Ann")
    store.update(store.allFaces().map { f in var f = f; f.person = f.asset == "c" ? second.id : first.id; return f })
    // the boxes were counted from the bottom, and are turned before the names are looked for
    store.settleBoxes(upsideDown: true)
    check("boxes turned once", abs((store.face("a#0")?.face.y ?? 0) - 0.1) < 0.001 && store.face("a#0")?.face.fromTop == true)
    store.settleBoxes(upsideDown: true)
    check("and not back again", abs((store.face("a#0")?.face.y ?? 0) - 0.1) < 0.001)
    let found = ["a", "b", "c"].map { G(id: "A-" + $0, group: "g", asset: $0, box: raw(0.1, 0.7)) }
    store.take(found)
    check("the faces get their names again", store.face("a#0")?.face.apple == "A-a" && store.face("c#0")?.face.apple == "A-c")
    check("one person again, with the name", Set(store.allFaces().compactMap(\.person)) == [second.id] && store.person(first.id) == nil && store.person(second.id)?.name == "Ann")

    // the own look: which photo shows the face, and nothing about whose it is
    check("everybody's faces are due", store.toLookAt(visible: ["a", "b", "c"]).count == 3)
    var good = face(nil, raw(0.11, 0.11)); good.captureQuality = 0.8; good.embedding = [1, 0]; good.model = "sface"
    _ = store.saw("a", [good]); _ = store.saw("b", [])
    check("seen, or no face there", store.face("a#0")?.face.captureQuality == 0.8 && store.face("b#0")?.face.captureQuality == nil && store.face("a#0")?.face.apple == "A-a")
    check("the picture shows a face", store.coverFace(second.id)?.asset == "a")
    check("looked at once", store.toLookAt(visible: ["a", "b", "c"]) == ["c"])
    store.take(found + [G(id: "A-d", group: "g", asset: "d", box: raw(0.1, 0.7))])
    check("nobody moves by looking", Set(store.allFaces().compactMap(\.person)) == [second.id])
    store.reset()
}

/// What an assistant is told about a group that holds two people (PeopleFit).
func peopleFitChecks() {
    let store = FaceStore.shared
    store.reset()
    // around `i`, each a little different: about 0.74 alike among themselves, nothing in common with others
    func face(_ i: Int, _ n: Int, _ x: Float = 0.1) -> DetectedFace {
        var v = [Float](repeating: 0, count: 128); v[i] = 0.86; v[40 + n % 80] = 0.51
        return DetectedFace(x: x, y: 0.3, w: 0.2, h: 0.2, quality: 0.9, embedding: PeopleClusterer.normalized(v))
    }
    let ada = store.createPerson("Ada"), bob = store.createPerson("Bob"), dora = store.createPerson(), ghost = store.createPerson("Ghost")
    func put(_ a: String, _ f: DetectedFace, _ p: String?) { store.put(asset: a, [f]); if let p { var r = store.face(a + "#0")!; r.person = p; store.update([r]) } }
    for n in 0..<10 { put("ada\(n)", face(1, n), ada.id) }
    for n in 0..<4 { put("wrong\(n)", face(2, 20 + n), ada.id) }        // Bob's, in Ada's group
    for n in 0..<6 { put("bob\(n)", face(2, 30 + n), bob.id) }
    for n in 0..<3 { put("dora\(n)", face(1, 40 + n), dora.id) }        // Ada again, in a group of her own
    put("stray", face(1, 50), bob.id)                                    // Ada's, in Bob's group
    put("nobody", face(1, 51), nil); put("no", face(1, 52), ada.id); put("secret", face(1, 53), nil); put("ghost", face(1, 54), ghost.id)
    store.reject(asset: "no", person: ada.id)
    let blind = DetectedFace(x: 0.1, y: 0.3, w: 0.2, h: 0.2, quality: 0.9, embedding: nil)
    put("blind", blind, ada.id)
    let library = Set(store.allFaces().map(\.asset)).subtracting(["secret"])
    let all = PeopleFit.review(store, library: library, people: [ada.id, bob.id, dora.id], hidden: [ghost.id], model: .sface)
    let a = all[ada.id] ?? .init(), b = all[bob.id] ?? .init()
    check("two people in one group are two looks", a.looks.map(\.photos) == [10, 4], "\(a.looks.map(\.photos))")
    check("the second look does not fit, and says who it is", a.looks.count == 2 && a.looks[0].fit == 1 && a.looks[1].fit < 0.1 && a.looks[1].near == bob.id && a.looks[0].near == dora.id)
    check("examples come from the look", a.looks.last.map { $0.examples.count == 4 && $0.examples.allSatisfy { $0.hasPrefix("wrong") } } == true)
    check("the photos that do not fit come first", a.inside.count == 15 && a.inside.prefix(4).allSatisfy { $0.asset.hasPrefix("wrong") && $0.look == 1 && $0.near == bob.id })
    check("a face that cannot be compared is last, without a number", a.inside.last.map { $0.asset == "blind" && $0.fit == nil && $0.look == nil } == true)
    check("missing: hers with somebody else and with nobody", a.missing.map(\.asset).sorted() == ["dora0", "dora1", "dora2", "nobody", "stray"] && a.missing.first { $0.asset == "stray" }?.near == bob.id
          && a.missing.first { $0.asset == "nobody" }?.near == nil, "\(a.missing.map(\.asset))")
    check("Bob is missing those in Ada's group", b.missing.map(\.asset).sorted() == ["wrong0", "wrong1", "wrong2", "wrong3"] && b.missing.allSatisfy { $0.near == ada.id && ($0.nearFit ?? 1) < 0.1 },
          "\(b.missing.map(\.asset))")
    check("who may be the same person", a.alike.map(\.person) == [dora.id] && b.alike.isEmpty, "\(a.alike.count)")
    let text = "\(all)"
    check("hidden people and photos are nowhere", !text.contains("ghost") && !text.contains(ghost.id) && !text.contains("secret"))
    check("it changes nothing", store.assets(of: ada.id).count == 15 && store.face("no#0")?.rejected == [ada.id] && store.face("nobody#0")?.person == nil)
    check("no faces, no trouble", PeopleFit.review(store, library: [], people: [ada.id], hidden: [], model: .sface).isEmpty
          && PeopleFit.review(store, library: ["blind"], people: [ada.id], hidden: [], model: .sface)[ada.id]?.inside.count == 1)
    store.reset()
}
