import Foundation
import Accelerate

/// Groups faces into people, like Photos' People album, in three steps:
/// 1. a new face joins the person whose faces it resembles most (if it clearly does),
/// 2. faces that fit no one are grouped among themselves (strongest matching pairs first);
///    groups with enough photos become new, unnamed people,
/// 3. unnamed people that turn out to be the same as another person are merged into them.
/// What the person using the app did by hand (assign, merge, "Not this person") is never undone.
enum PeopleClusterer {
    /// Cosine similarity of SFace vectors. OpenCV's own same-person threshold is 0.363; ours are stricter
    /// because a wrong merge is worse than a person split in two (which is fixed with one merge).
    static let join: Float = 0.55
    static let edge: Float = 0.55
    static let mergeCentroids: Float = 0.62

    struct Result: Sendable { var joined = 0; var created = 0; var merged = 0 }
    private static let serial = NSLock()

    /// `library`: the photos still in the library (not deleted, not hidden). Faces of other photos are left as they
    /// are but neither start nor grow a person. nil: all faces take part.
    /// What the last run saw (diagnostics): faces, pool, group sizes as faces/photos.
    nonisolated(unsafe) static var lastNote = ""

    @discardableResult
    static func run(_ store: FaceStore = .shared, library: Set<String>? = nil, regroup: Bool = false) -> Result {
        // one run at a time (the import from Drime and the analysis may both cluster): two runs over the same
        // unassigned faces would create the same person twice
        serial.lock(); defer { serial.unlock() }
        var result = Result()
        let snapshot = store.allFaces()
        let people = store.allPeople()
        // Re-evaluate only uncurated groups, and only on explicit request. Reuse the
        // stored vectors. Keep names, key photos, favorites, hidden groups and corrections.
        let protected = Set(people.filter {
            !$0.name.isEmpty || $0.hidden || $0.favorite || $0.coverAsset != nil || $0.birthDate != nil
        }.map(\.id)).union(snapshot.filter(\.manual).compactMap(\.person))
        var occupied: [String: Set<String>] = [:]
        var records: [FaceRecord] = []
        var released = Set<String>()
        for var f in snapshot {
            let valid = f.face.usable && f.face.embedding?.count == 128 && (library?.contains(f.asset) ?? true)
            if regroup, valid, let p = f.person, !protected.contains(p), !f.manual {
                released.insert(f.id)
                f.person = nil
            }
            if let p = f.person { occupied[p, default: []].insert(f.asset) }
            if valid { records.append(f) }
        }
        let all = records.sorted { $0.id < $1.id }
        guard !all.isEmpty else { return result }

        // 1. join existing people
        // A single stray exemplar must not pull in its friends on every indexing pass.
        let hidden = Set(people.filter(\.hidden).map(\.id))
        var byPerson: [String: [[Float]]] = [:]
        for f in all {
            if let p = f.person, !hidden.contains(p), let v = f.face.embedding {
                byPerson[p, default: []].append(v)
            }
        }
        let centres = byPerson.mapValues { vectors -> [Float] in
            var sum = [Float](repeating: 0, count: 128)
            for v in vectors { vDSP.add(sum, v, result: &sum) }
            return normalized(sum)
        }
        var proposals: [(FaceRecord, String, Float)] = []
        var changed: [FaceRecord] = []
        var pool: [FaceRecord] = []
        for f in all where f.person == nil && !f.manual {
            let v = f.face.embedding!
            var best: (id: String, score: Float) = ("", -1)
            var second: Float = -1
            for (p, centre) in centres where !f.rejected.contains(p) {
                let score = dot(v, centre)
                if score > best.score { second = best.score; best = (p, score) }
                else { second = max(second, score) }
            }
            if best.score >= join, best.score - second >= 0.05,
               supported(v, by: byPerson[best.id] ?? []) {
                proposals.append((f, best.id, best.score))
            } else { pool.append(f) }
        }
        for (f, p, _) in proposals.sorted(by: { $0.2 > $1.2 }) {
            guard occupied[p, default: []].insert(f.asset).inserted else { pool.append(f); continue }
            var g = f; g.person = p; changed.append(g); result.joined += 1
        }
        pool.sort { $0.id < $1.id }

        // 2. group the rest
        var note = "faces \(all.count), pool \(pool.count)"
        if pool.count >= FaceStore.minPhotos {
            let labels = constrainedGroups(pool)
            var groups: [Int: [Int]] = [:]
            for (i, l) in labels.enumerated() { groups[l, default: []].append(i) }
            note += ", groups " + groups.values.map { m in "\(m.count)/\(Set(m.map { pool[$0].asset }).count)" }.joined(separator: " ")
            for members in groups.values {
                let assets = Set(members.map { pool[$0].asset })
                guard assets.count >= FaceStore.minPhotos else { continue }
                let p = store.createPerson()
                result.created += 1
                for i in members where !pool[i].rejected.contains(p.id) {
                    var g = pool[i]; g.person = p.id; changed.append(g)
                }
            }
        }
        if !released.isEmpty {
            released.subtract(changed.map(\.id))
            changed += pool.filter { released.contains($0.id) }
        }
        store.updateAutomatic(changed, original: snapshot)
        lastNote = note

        // 3. merge unnamed duplicates
        result.merged = mergeDuplicates(store, library: library)
        return result
    }

    /// Unnamed people whose average face is very close to another person's are the same person.
    static func mergeDuplicates(_ store: FaceStore, library: Set<String>? = nil) -> Int {
        var vectors: [String: [Float]] = [:], counts: [String: Int] = [:]
        for f in store.allFaces() where f.face.usable && f.face.embedding?.count == 128 && (library?.contains(f.asset) ?? true) {
            guard let p = f.person, let e = f.face.embedding else { continue }
            var v = vectors[p] ?? [Float](repeating: 0, count: e.count)
            vDSP.add(v, e, result: &v)
            vectors[p] = v; counts[p, default: 0] += 1
        }
        let people = store.allPeople().filter { !$0.hidden && vectors[$0.id] != nil }.sorted { $0.id < $1.id }
        var centroid: [String: [Float]] = [:]
        for p in people { centroid[p.id] = normalized(vectors[p.id]!) }
        // biggest (and named) first: they absorb the others
        let order = people.sorted { (!$0.name.isEmpty ? 1 : 0, counts[$0.id] ?? 0) > (!$1.name.isEmpty ? 1 : 0, counts[$1.id] ?? 0) }
        var gone = Set<String>()
        for (i, a) in order.enumerated() where !gone.contains(a.id) {
            var into: [String] = []
            for b in order[(i + 1)...] where !gone.contains(b.id) && b.name.isEmpty && !b.hidden && !b.favorite && b.coverAsset == nil && b.birthDate == nil {
                if dot(centroid[a.id]!, centroid[b.id]!) >= mergeCentroids { into.append(b.id) }
            }
            if !into.isEmpty { gone.formUnion(mergeKeepingAutomatic(store, into: a.id, into)) }
        }
        return gone.count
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

    /// Row-major a.count × b.count matrix of dot products (Accelerate).
    static func similarities(_ a: [[Float]], _ b: [[Float]]) -> [Float] {
        guard let d = a.first?.count, d > 0, !b.isEmpty else { return [] }
        let A = a.flatMap { $0 }
        var BT = [Float](repeating: 0, count: d * b.count)     // d × b.count
        for (j, v) in b.enumerated() { for k in 0..<d { BT[k * b.count + j] = v[k] } }
        var C = [Float](repeating: 0, count: a.count * b.count)
        vDSP_mmul(A, 1, BT, 1, &C, 1, vDSP_Length(a.count), vDSP_Length(b.count), vDSP_Length(d))
        return C
    }

    /// A single lookalike in an established group cannot vouch for a new face.
    /// Require support from a second group member as well as the centroid.
    static func supported<S: Collection>(_ v: [Float], by group: S) -> Bool where S.Element == [Float] {
        guard group.count >= 3 else { return true }
        var hits = 0
        for member in group where dot(v, member) >= 0.45 {
            hits += 1
            if hits >= 2 { return true }
        }
        return false
    }

    /// Use bounded batches for the similarity matrix and at most eight edges per face.
    /// Every union checks both whole groups, so a chain cannot defeat the photo exclusion.
    static func constrainedGroups(_ pool: [FaceRecord]) -> [Int] {
        struct Link { let a: Int; let b: Int; let score: Float }
        let vectors = pool.map { $0.face.embedding! }
        let n = pool.count
        var links: [Link] = []
        let block = max(1, min(256, 2_000_000 / max(n, 1)))
        for start in stride(from: 0, to: n, by: block) {
            let end = min(start + block, n)
            let scores = similarities(Array(vectors[start..<end]), vectors)
            for i in start..<end {
                var best: [Link] = []
                for j in 0..<n {
                    let score = scores[(i - start) * n + j]
                    guard score >= edge, best.count < 8 || score > best[7].score,
                          pool[i].asset != pool[j].asset else { continue }
                    let pos = best.firstIndex { $0.score < score } ?? best.count
                    best.insert(Link(a: min(i,j), b: max(i,j), score: score), at: pos)
                    if best.count > 8 { best.removeLast() }
                }
                links += best
            }
        }
        links.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return ($0.a, $0.b) < ($1.a, $1.b)
        }
        var labels = Array(0..<n)
        var members = labels.map { [$0] }
        var assets = pool.map { Set([$0.asset]) }
        var sums = vectors, centres = vectors
        var previous = (-1, -1)
        for link in links {
            if previous == (link.a, link.b) { continue }
            previous = (link.a, link.b)
            var a = labels[link.a], b = labels[link.b]
            guard a != b else { continue }
            if members[a].count < members[b].count { swap(&a, &b) }
            let threshold: Float = members[b].count > 1 ? 0.63 : edge
            guard dot(centres[a], centres[b]) >= threshold, assets[a].isDisjoint(with: assets[b]) else { continue }
            if members[b].count == 1 && !supported(centres[b], by: members[a].lazy.map({ vectors[$0] })) { continue }
            for i in members[b] { labels[i] = a }
            let incoming = members[b], incomingAssets = assets[b]
            members[a] += incoming; members[b] = []
            assets[a].formUnion(incomingAssets); assets[b] = []
            let addition = sums[b]
            vDSP.add(sums[a], addition, result: &sums[a])
            centres[a] = normalized(sums[a])
        }
        return labels
    }

    static func normalized(_ v: [Float]) -> [Float] {
        let len = sqrt(dot(v, v))
        return len > 0 ? v.map { $0 / len } : v
    }

    static func dot(_ a: [Float], _ b: [Float]) -> Float { vDSP.dot(a, b) }
}

/// "Is this …?" suggestions: faces given to no one that resemble a person.
enum PeopleSuggestions {
    struct Hit: Sendable { let face: FaceRecord; let similarity: Float }

    /// `library`: only faces in these photos (still in the library, not hidden); nil: all.
    static func similar(to person: String, limit: Int = 60, store: FaceStore = .shared, library: Set<String>? = nil) -> [Hit] {
        let all = store.allFaces().filter { $0.face.usable && (library?.contains($0.asset) ?? true) }
        let mine = all.filter { $0.person == person }.compactMap(\.face.embedding)
        guard !mine.isEmpty else { return [] }
        var sum = [Float](repeating: 0, count: mine[0].count)
        for e in mine { vDSP.add(sum, e, result: &sum) }
        let centre = PeopleClusterer.normalized(sum)
        let occupied = store.assets(of: person)
        return all.filter { $0.person == nil && !occupied.contains($0.asset) && !$0.rejected.contains(person) }
            .compactMap { f in f.face.embedding.map { Hit(face: f, similarity: PeopleClusterer.dot(centre, $0)) } }
            .filter { $0.similarity >= 0.30 }
            .sorted { $0.similarity > $1.similarity }
            .prefix(limit).map { $0 }
    }
}
