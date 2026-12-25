import Foundation
import Accelerate

/// Groups faces into people, after Apple's published design for Photos
/// (machinelearning.apple.com/research/recognizing-people-photos):
/// 1. each person is described by several "looks" (groups of alike faces of theirs), not by one average,
/// 2. new faces are grouped among themselves first, strictly, then each group joins the person it clearly belongs to,
/// 3. groups that fit no one and have enough photos become new, unnamed people,
/// 4. unnamed people that turn out to be someone already known are merged into them.
/// Two faces of one photo are never the same person. What the person using the app did by hand (assign, merge,
/// "Not this person", names) is never undone. Only vectors of one face model are compared.
enum PeopleClusterer {
    struct Result: Sendable { var joined = 0; var created = 0; var merged = 0; var released = 0 }
    private static let serial = NSLock()

    /// What the last run saw (diagnostics): faces, pool, group sizes as faces/photos.
    nonisolated(unsafe) static var lastNote = ""

    /// One way a person looks: alike faces of theirs.
    struct Look: Sendable {
        var sum: [Float]
        var count: Int
        /// Contains a face confirmed by hand.
        var confirmed: Bool
    }

    /// Faces used to describe one person (the best ones; more add nothing but time).
    private static let maxFacesPerPerson = 800

    /// `library`: the photos still in the library (not deleted, not hidden). Faces of other photos are left as they
    /// are but neither start nor grow a person. nil: all faces take part.
    /// `regroup`: groups nobody touched are formed anew, and faces that were put automatically to a named person
    /// they do not resemble at all are let go. Names, favorites, key photos, hidden people and corrections stay.
    @discardableResult
    static func run(_ store: FaceStore = .shared, library: Set<String>? = nil, regroup: Bool = false,
                    model: FaceModel = .current) -> Result {
        // one run at a time (the import from Drime and the analysis may both cluster): two runs over the same
        // unassigned faces would create the same person twice
        serial.lock(); defer { serial.unlock() }
        var result = Result()
        let snapshot = store.allFaces().sorted { $0.id < $1.id }
        let people = store.allPeople()
        let hidden = Set(people.filter(\.hidden).map(\.id))
        let protected = protectedPeople(people, snapshot)
        let t = model.tuning
        func usable(_ f: FaceRecord) -> Bool { f.face.comparable(model) && (library?.contains(f.asset) ?? true) }

        // while faces of known people still wait for this model's vectors, a stranger may well be one of them
        let known = snapshot.filter { $0.person != nil }
        let waiting = known.filter { $0.face.outdated(for: model) }.count
        let settled = waiting * 4 <= known.count

        var before: [String: String] = [:]          // face → person it is taken out of
        var assigned: [String: [FaceRecord]] = [:]  // person → faces with a vector
        var occupied: [String: Set<String>] = [:]   // person → photos
        var pool: [FaceRecord] = []
        for f in snapshot {
            guard let p = f.person else {
                if !f.manual, usable(f) { pool.append(f) }
                continue
            }
            if regroup, settled, usable(f), !f.manual, !protected.contains(p) {
                before[f.id] = p
                pool.append(f)
                continue
            }
            occupied[p, default: []].insert(f.asset)
            if usable(f) { assigned[p, default: []].append(f) }
        }
        guard !pool.isEmpty || !assigned.isEmpty else { return result }

        // 1. how the known people look
        var looks = Self.looks(of: assigned, model: model)
        if regroup, settled {
            for p in assigned.keys.sorted() where protected.contains(p) && !hidden.contains(p) {
                let out = strangers(in: assigned[p]!, tuning: t)
                guard !out.isEmpty else { continue }
                for f in out { before[f.id] = p; pool.append(f) }
                let gone = Set(out.map(\.id))
                assigned[p]!.removeAll { gone.contains($0.id) }
                occupied[p]!.subtract(out.map(\.asset))
                looks[p] = Self.looks(of: [p: assigned[p]!], model: model)[p]
                result.released += out.count
            }
            pool.sort { $0.id < $1.id }
        }

        // 2. new faces among themselves, then each group to the person it clearly belongs to
        var note = "\(model.id): faces \(snapshot.count), pool \(pool.count)"
        var changed: [String: FaceRecord] = [:]
        func give(_ f: FaceRecord, _ p: String?) { var g = f; g.person = p; g.manual = false; changed[f.id] = g }
        for f in pool where before[f.id] != nil { give(f, nil) }     // taken out until someone takes them in
        var photoNumber: [String: Int] = [:]
        for f in pool where photoNumber[f.asset] == nil { photoNumber[f.asset] = photoNumber.count }
        let groups = FaceGrouping.groups(pool.map { $0.face.embedding! }, photos: pool.map { photoNumber[$0.asset]! },
                                         threshold: t.link, pairExtra: pairExtra)
        var joins: [(group: Int, person: String, score: Float)] = []
        for (i, g) in groups.enumerated() {
            let refused = Set(g.members.flatMap { pool[$0].rejected })
            let fits = match(g.sum, g.count, looks) { !hidden.contains($0) && !refused.contains($0) }
            if let best = fits.first, best.score >= t.join, best.score - (fits.dropFirst().first?.score ?? -1) >= t.lead {
                joins.append((i, best.person, best.score))
            }
        }
        var taken = Set<Int>()
        for j in joins.sorted(by: { $0.score != $1.score ? $0.score > $1.score : $0.group < $1.group }) {
            let members = groups[j.group].members
            let free = members.filter { !(occupied[j.person]?.contains(pool[$0].asset) ?? false) }
            // mostly in photos this person is already in: somebody else who looks alike
            guard free.count * 2 > members.count else { continue }
            taken.insert(j.group)
            for m in free {
                give(pool[m], j.person); occupied[j.person, default: []].insert(pool[m].asset)
                if before[pool[m].id] != j.person { result.joined += 1 }
            }
        }

        // 3. the rest: enough photos make a new person. Formed anew, a group stays the person most of it was before
        // (pins and featured settings point to their IDs).
        var claimed = Set<String>()
        let rest = groups.indices.filter { !taken.contains($0) }
            .sorted { groups[$0].count != groups[$1].count ? groups[$0].count > groups[$1].count : $0 < $1 }
        note += ", groups " + rest.prefix(40).filter { groups[$0].count > 1 }.map { "\(groups[$0].count)/\(groups[$0].photos.count)" }.joined(separator: " ")
        if settled {
            for i in rest where groups[i].photos.count >= FaceStore.minPhotos {
                let members = groups[i].members.map { pool[$0] }
                var votes: [String: Int] = [:]
                for f in members { if let p = before[f.id], !protected.contains(p) { votes[p, default: 0] += 1 } }
                let refused = Set(members.flatMap(\.rejected))
                // people in the background of an event are nobody's album
                guard votes.count > 0 || members.contains(where: { $0.face.w >= 0.04 }) else { continue }
                let old = votes.filter { !claimed.contains($0.key) && !refused.contains($0.key) }
                    .max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key
                let id: String
                if let old { id = old } else { id = store.createPerson().id; result.created += 1 }
                claimed.insert(id)
                for f in members { give(f, id) }
            }
        }
        store.updateAutomatic(changed.values.filter { $0.person != before[$0.id] || before[$0.id] == nil }.sorted { $0.id < $1.id },
                              original: snapshot)
        lastNote = note

        // 4. merge unnamed duplicates (again when a merge brought more together)
        for _ in 0..<3 {
            let n = mergeDuplicates(store, library: library, model: model)
            result.merged += n
            if n == 0 { break }
        }
        return result
    }

    /// One pair of faces says less than an average over many.
    static let pairExtra: Float = 0.04

    /// People somebody shaped by hand: never dissolved, never absorbed.
    private static func protectedPeople(_ people: [PersonRecord], _ faces: [FaceRecord]) -> Set<String> {
        Set(people.filter { !$0.name.isEmpty || $0.hidden || $0.favorite || $0.coverAsset != nil || $0.birthDate != nil }.map(\.id))
            .union(faces.filter(\.manual).compactMap(\.person))
    }

    // MARK: Looks

    /// The looks of each person. A look needs a few faces, or one confirmed by hand: a single wrong face must not
    /// bring in its friends.
    static func looks(of assigned: [String: [FaceRecord]], model: FaceModel) -> [String: [Look]] {
        assigned.mapValues { all in
            let faces = all.count <= maxFacesPerPerson ? all : Array(all.sorted {
                if $0.manual != $1.manual { return $0.manual }
                let a = $0.face.coverScore, b = $1.face.coverScore
                return a != b ? a > b : $0.id < $1.id
            }.prefix(maxFacesPerPerson))
            // every face its own "photo": they are known to be one person
            let groups = FaceGrouping.groups(faces.compactMap(\.face.embedding), photos: Array(faces.indices), threshold: model.tuning.link)
            let needed = faces.count < FaceStore.minPhotos ? 1 : max(2, faces.count / 25)
            let looks = groups.map { g in Look(sum: g.sum, count: g.count, confirmed: g.members.contains { faces[$0].manual }) }
            let good = looks.filter { $0.confirmed || $0.count >= needed }
            return good.isEmpty ? looks : good
        }
    }

    /// People resembling a group of faces, best first: the average similarity to the look it resembles most.
    static func match(_ sum: [Float], _ count: Int, _ looks: [String: [Look]],
                      _ allowed: (String) -> Bool = { _ in true }) -> [(person: String, score: Float)] {
        looks.compactMap { p, list -> (person: String, score: Float)? in
            guard allowed(p), let best = list.map({ FaceGrouping.average(sum, count, $0.sum, $0.count) }).max() else { return nil }
            return (p, best)
        }
        .sorted { $0.score != $1.score ? $0.score > $1.score : $0.person < $1.person }
    }

    /// Faces put to a person automatically that look like somebody else. The person is what was confirmed by hand
    /// and the biggest look; other looks stay unless they do not resemble that at all.
    private static func strangers(in all: [FaceRecord], tuning t: FaceModel.Tuning) -> [FaceRecord] {
        guard all.count >= 4, all.count <= 6000 else { return [] }
        let groups = FaceGrouping.groups(all.compactMap(\.face.embedding), photos: Array(all.indices), threshold: t.link)
        guard groups.count > 1, let biggest = groups.max(by: { $0.count != $1.count ? $0.count < $1.count : $0.members[0] > $1.members[0] }),
              biggest.count >= 3 else { return [] }
        let core = groups.filter { g in g.members[0] == biggest.members[0] || g.members.contains { all[$0].manual } }
        return groups.filter { g in
            !core.contains { FaceGrouping.average($0.sum, $0.count, g.sum, g.count) >= t.different }
        }.flatMap { $0.members.map { all[$0] } }.filter { !$0.manual }
    }

    // MARK: Merging people

    /// Unnamed people who look like somebody already known (or like each other) are the same person.
    static func mergeDuplicates(_ store: FaceStore, library: Set<String>? = nil, model: FaceModel = .current) -> Int {
        let hidden = Set(store.allPeople().filter(\.hidden).map(\.id))
        var faces: [String: [FaceRecord]] = [:]
        for f in store.allFaces().sorted(by: { $0.id < $1.id }) {
            guard let p = f.person, !hidden.contains(p), f.face.comparable(model), library?.contains(f.asset) ?? true else { continue }
            faces[p, default: []].append(f)
        }
        let people = store.allPeople().filter { faces[$0.id] != nil }
        guard people.count > 1 else { return 0 }
        let looks = Self.looks(of: faces, model: model)
        let named = Set(people.filter { !$0.name.isEmpty }.map(\.id))
        let t = model.tuning
        var pairs: [(into: String, from: String, score: Float)] = []
        for b in people where b.name.isEmpty && !b.favorite && b.coverAsset == nil && b.birthDate == nil {
            // two named people alike (siblings): not for us to decide
            let fits = samePerson(b.id, looks)
            let known = fits.filter { named.contains($0.person) }
            if known.count > 1, known[0].score >= t.merge, known[0].score - known[1].score < t.lead { continue }
            for f in fits where f.score >= t.merge {
                // named ones absorb unnamed ones, else the one with more faces
                if !named.contains(f.person), (faces[f.person]!.count, b.id) < (faces[b.id]!.count, f.person) { continue }
                pairs.append((f.person, b.id, f.score))
            }
        }
        var gone = Set<String>(), touched = Set<String>()
        for p in pairs.sorted(by: { $0.score != $1.score ? $0.score > $1.score : ($0.into, $0.from) < ($1.into, $1.from) }) {
            // who has changed is compared again in the next round
            guard !gone.contains(p.from), !gone.contains(p.into), !touched.contains(p.from), !touched.contains(p.into) else { continue }
            let done = mergeKeepingAutomatic(store, into: p.into, [p.from])
            if !done.isEmpty { gone.formUnion(done); touched.insert(p.into) }
        }
        return gone.count
    }

    /// Others who may be this person, best first: how alike their most alike looks are.
    static func samePerson(_ id: String, _ looks: [String: [Look]]) -> [(person: String, score: Float)] {
        guard let mine = looks[id] else { return [] }
        return looks.compactMap { p, list -> (person: String, score: Float)? in
            guard p != id else { return nil }
            var best: Float = -1
            for a in mine { for b in list { best = max(best, FaceGrouping.average(a.sum, a.count, b.sum, b.count)) } }
            return (p, best)
        }
        .sorted { $0.score != $1.score ? $0.score > $1.score : $0.person < $1.person }
    }

    /// Like a merge by hand, but the faces stay movable (they were grouped automatically).
    private static func mergeKeepingAutomatic(_ store: FaceStore, into target: String, _ others: [String]) -> Set<String> {
        // Removing a person affects every face, including hidden photos and faces without vectors.
        // Keep the entire group if a move would undo a correction or invalidate a rejection.
        let all = store.allFaces()
        var eligible = Set(others)
        for f in all {
            eligible.subtract(f.rejected)
            if let p = f.person, f.manual || f.rejected.contains(target) { eligible.remove(p) }
        }
        // Include hidden photos and previously accepted siblings in the exclusion.
        var used = store.assets(of: target)
        for id in others where eligible.contains(id) {
            let assets = store.assets(of: id)
            if assets.isDisjoint(with: used) { used.formUnion(assets) }
            else { eligible.remove(id) }
        }
        guard !eligible.isEmpty else { return [] }
        let moved = all.filter { $0.person.map(eligible.contains) ?? false }
            .map { f -> FaceRecord in var f = f; f.person = target; return f }
        store.update(moved)
        store.removePeople(Array(eligible))
        return eligible
    }

    // MARK: Math

    static func normalized(_ v: [Float]) -> [Float] {
        let len = sqrt(dot(v, v))
        return len > 0 ? v.map { $0 / len } : v
    }

    static func dot(_ a: [Float], _ b: [Float]) -> Float { vDSP.dot(a, b) }
}

/// "Is this …?" suggestions: faces given to no one that resemble a person, and people who may be the same.
enum PeopleSuggestions {
    struct Hit: Sendable { let face: FaceRecord; let similarity: Float }

    private static func faces(_ store: FaceStore, _ library: Set<String>?, _ model: FaceModel) -> [FaceRecord] {
        store.allFaces().filter { $0.face.comparable(model) && (library?.contains($0.asset) ?? true) }
    }

    /// `library`: only faces in these photos (still in the library, not hidden); nil: all.
    static func similar(to person: String, limit: Int = 60, store: FaceStore = .shared, library: Set<String>? = nil,
                        model: FaceModel = .current) -> [Hit] {
        let all = faces(store, library, model)
        let mine = all.filter { $0.person == person }.sorted { $0.id < $1.id }
        guard !mine.isEmpty else { return [] }
        let looks = PeopleClusterer.looks(of: [person: mine], model: model)
        let occupied = store.assets(of: person)
        var hits: [Hit] = []
        for f in all where f.person == nil && !occupied.contains(f.asset) && !f.rejected.contains(person) {
            guard let v = f.face.embedding, let best = PeopleClusterer.match(v, 1, looks).first else { continue }
            if best.score >= model.tuning.suggest { hits.append(Hit(face: f, similarity: best.score)) }
        }
        hits.sort { $0.similarity != $1.similarity ? $0.similarity > $1.similarity : $0.face.id < $1.face.id }
        return Array(hits.prefix(limit))
    }

    /// How everyone looks.
    static func looks(_ store: FaceStore, _ library: Set<String>?, _ model: FaceModel) -> [String: [PeopleClusterer.Look]] {
        var byPerson: [String: [FaceRecord]] = [:]
        for f in faces(store, library, model).sorted(by: { $0.id < $1.id }) { if let p = f.person { byPerson[p, default: []].append(f) } }
        return PeopleClusterer.looks(of: byPerson, model: model)
    }

    /// People who may be the same person as this one, most alike first (for "Merge with Person").
    static func alike(_ person: String, store: FaceStore = .shared, library: Set<String>? = nil,
                      model: FaceModel = .current) -> [(person: String, score: Float)] {
        PeopleClusterer.samePerson(person, looks(store, library, model))
    }

    /// Somebody else's group, or a face nobody has, that may be this person
    struct Match: Sendable, Identifiable {
        let face: FaceRecord          // the one to show
        let person: String?           // nil: only this face
        let photos: Int
        let score: Float
        var id: String { person ?? face.id }
    }

    /// Everything worth asking about for "Review More Photos", most alike first.
    static func review(_ person: String, limit: Int = 60, store: FaceStore = .shared, library: Set<String>,
                       model: FaceModel = .current) -> [Match] {
        guard let me = store.person(person) else { return [] }
        let mine = store.assets(of: person).intersection(library)
        var out = similar(to: person, store: store, library: library, model: model).map { Match(face: $0.face, person: nil, photos: 1, score: $0.similarity) }
        for (p, score) in alike(person, store: store, library: library, model: model) where score >= model.tuning.suggest {
            guard let other = store.person(p), !other.hidden, me.notPeople?.contains(p) != true, other.notPeople?.contains(person) != true,
                  other.name.isEmpty || me.name.isEmpty || other.name == me.name else { continue }
            // side by side in photos: two people (once may be a mirror or a collage)
            let theirs = store.assets(of: p).intersection(library), both = theirs.intersection(mine).count
            guard !theirs.isEmpty, both == 0 || (theirs.count > 4 && both * 10 <= theirs.count),
                  let face = store.coverFace(p, visible: library) else { continue }
            out.append(Match(face: face, person: p, photos: theirs.count, score: score))
        }
        return Array(out.sorted { $0.score != $1.score ? $0.score > $1.score : $0.id < $1.id }.prefix(limit))
    }
}
