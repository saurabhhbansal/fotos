import Foundation
import SQLite3

/// One face in one photo, and who it belongs to.
struct FaceRecord: Codable, Sendable, Equatable {
    var id: String               // "<assetID>#<n>"
    var asset: String
    var face: DetectedFace
    var person: String?
    /// Put there (or confirmed) by the person using the app: clustering never moves it.
    var manual = false
    /// People this face is not (from "Not this person").
    var rejected: [String] = []
}

/// A person, as the People album shows them.
struct PersonRecord: Codable, Sendable, Equatable {
    var id: String
    var name = ""
    var hidden = false
    var favorite = false
    var birthDate: String?
    /// Face shown as the person's picture (chosen with "Make Key Photo"), else the best one.
    var coverAsset: String?
    var created = Date()
    /// The contact whose photo named this person automatically; nil once somebody confirmed or changed the name.
    var autoContact: String?
    /// Contacts this person is not ("Is this …?" answered with No, or an automatic name undone).
    var notContacts: [String]?
    /// Other people this one is not ("Not them" while reviewing); not asked again.
    var notPeople: [String]?
}

extension PersonRecord {
    /// This person as the copy in Drime shows them. What came from the contacts and nobody confirmed – the name, the
    /// birthday, which contact it is – stays on this iPhone; a name typed on another device (`remote`) is not lost.
    func forCopy(remote: PersonRecord?) -> PersonRecord {
        var p = self
        if p.autoContact != nil { p.name = remote?.name ?? ""; p.birthDate = remote?.birthDate }
        p.autoContact = nil; p.notContacts = nil
        return p
    }

    /// Takes over the name another device gave this person: only when there is none here, or just an automatic one.
    mutating func adoptName(of remote: PersonRecord) {
        guard name.isEmpty || autoContact != nil, !remote.name.isEmpty else { return }
        name = remote.name
        birthDate = birthDate ?? remote.birthDate
        autoContact = nil
    }
}

/// Faces and people (SQLite next to the analysis, all in memory). Thread-safe.
final class FaceStore: @unchecked Sendable {
    static let shared = FaceStore(file: usesApple ? "faces-apple.sqlite" : "faces.sqlite")
    /// iOS 27 finds and groups faces itself. Its people start from nothing, in a file of their own; the older file stays
    /// as it was and is not read. (The owner asked for that: Apple's result as it is.)
    static let usesApple = ApplePeople.available
    /// The groups of people follow a merge (set once at the start of the app; this file also compiles without the app)
    nonisolated(unsafe) static var onMerge: (([String], String) -> Void)?
    /// Shown in People from this many photos on (named people always). Apple's groups are all shown.
    static let minPhotos = usesApple ? 1 : 3

    /// Held by whoever changes something, from the memory to the disk: one change after the other, so none gets into another
    /// one's transaction and both always say the same. Taken before `lock`, never while holding it.
    private let writing = NSRecursiveLock()
    /// The memory. Whoever only reads never waits for the disk.
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var faces: [String: FaceRecord] = [:]
    private var byAsset: [String: [String]] = [:]
    private var people: [String: PersonRecord] = [:]
    private var byPerson: [String: Set<String>]?      // person → asset IDs
    private(set) var revision = 0

    private init(file: String) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drime", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent(file).path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db); db = nil; return     // also a failed open leaves something to close
        }
        #if os(iOS)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: path)
        #endif
        sqlite3_exec(db, """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS face (id TEXT PRIMARY KEY, asset TEXT NOT NULL, value BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS person (id TEXT PRIMARY KEY, value BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS seen (id TEXT PRIMARY KEY, value BLOB NOT NULL);
            """, nil, nil, nil)
        let dec = JSONDecoder()
        for (_, v) in rows("SELECT id, value FROM face") {
            if let f = try? dec.decode(FaceRecord.self, from: v) { faces[f.id] = f; byAsset[f.asset, default: []].append(f.id) }
        }
        for (id, v) in rows("SELECT id, value FROM seen") { seen[id] = try? dec.decode(Seen.self, from: v) }
        for (_, v) in rows("SELECT id, value FROM person") {
            if let p = try? dec.decode(PersonRecord.self, from: v) { people[p.id] = p }
        }
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    // MARK: Apple's groups

    /// A photo Apple's analyzer has looked at: which version of it, and how big the picture was
    struct Seen: Codable, Sendable { var token: String; var edge: Int }
    private var seen: [String: Seen] = [:]
    func seen(_ asset: String) -> Seen? { lock.withLock { seen[asset] } }
    var seenAssets: Set<String> { lock.withLock { Set(seen.keys) } }
    var faceAssets: Set<String> { lock.withLock { Set(byAsset.keys) } }

    /// The faces Apple found in these photos (none is an answer, too)
    func put(_ found: [(asset: String, seen: Seen, faces: [DetectedFace])]) {
        for f in found {
            writing.withLock {
                put(asset: f.asset, f.faces, onlyCorrectionsStay: true)
                lock.withLock { seen[f.asset] = f.seen }
                if let d = try? JSONEncoder().encode(f.seen) { write("INSERT OR REPLACE INTO seen VALUES (?, ?)", f.asset, d) }
            }
        }
    }

    /// Photos to look at again (`faces`: false; who is in them stays known), or that were deleted or hidden.
    func forget(_ assets: [String], faces too: Bool) {
        guard !assets.isEmpty else { return }
        writing.withLock {
            lock.withLock {
                for a in assets {
                    seen[a] = nil
                    if too { for id in byAsset.removeValue(forKey: a) ?? [] { faces[id] = nil } }
                }
                byPerson = nil; revision += 1
            }
            transaction {
                for a in assets {
                    delete("DELETE FROM seen WHERE id = ?", a)
                    if too { delete("DELETE FROM face WHERE asset = ?", a) }
                }
            }
        }
    }

    /// Apple's groups (its face → its group) become the people here. Returns new people and faces that changed.
    @discardableResult
    func take(_ found: [ApplePeople.Grouped]) -> (people: Int, faces: Int) {
        nameFaces(found)
        let all = allFaces(), groups = Dictionary(found.map { ($0.id, $0.group) }, uniquingKeysWith: { a, _ in a })
        var new: [PersonRecord] = []
        let list = all.compactMap { f -> AppleGroups.Face? in
            guard let a = f.face.apple, let g = groups[a] else { return nil }
            return .init(id: f.id, group: g, person: f.person, manual: f.manual, rejected: f.rejected)
        }
        let plan = AppleGroups.assign(list) {
            let p = PersonRecord(id: "person-" + UUID().uuidString.lowercased())
            new.append(p)
            return p.id
        }
        let names = Dictionary(allPeople().filter { !$0.name.isEmpty }.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let (who, rename) = AppleGroups.keepNames(names, list, plan)
        writing.withLock {
            lock.withLock { for p in new { people[p.id] = p } }
            transaction { for p in new { write(person: p) } }
        }
        updateAutomatic(all.compactMap { f in
            guard let p = who[f.id] else { return nil }
            var f = f; f.person = p; return f
        }, original: all)
        var mergedPairs: [(String, String)] = []
        writing.withLock {
            var moved: [FaceRecord] = []
            var removed: [String] = []
            lock.withLock {
                for (old, named) in rename {
                    guard let op = people[old], op.name.isEmpty, people[named] != nil else { continue }
                    let matching = faces.values.filter { $0.person == old }
                    guard !matching.contains(where: \.manual) else { continue }
                    var changedOld = false
                    for var f in matching where !f.rejected.contains(named) {
                        f.person = named
                        faces[f.id] = f
                        moved.append(f)
                        changedOld = true
                    }
                    if changedOld {
                        mergedPairs.append((old, named))
                        if !faces.values.contains(where: { $0.person == old }) {
                            people[old] = nil
                            removed.append(old)
                        }
                    }
                }
                if !moved.isEmpty || !removed.isEmpty { byPerson = nil; revision += 1 }
            }
            if !moved.isEmpty || !removed.isEmpty {
                transaction {
                    for f in moved { write(face: f) }
                    for id in removed { delete("DELETE FROM person WHERE id = ?", id) }
                }
            }
        }
        if self === Self.shared { for (old, named) in mergedPairs { Self.onMerge?([old], named) } }
        removeEmptyUnnamedPeople()
        return (new.count, who.count)
    }

    /// Up to beta 7 Apple's name of a face was not written down: after a restart its photo no longer counted for its person,
    /// and new photos of them became a second one. The face at the same place in the same photo is that face.
    private func nameFaces(_ found: [ApplePeople.Grouped]) {
        let lost = allFaces().filter { $0.face.apple == nil }
        guard !lost.isEmpty else { return }
        var free = Dictionary(grouping: found, by: \.asset)
        let known = Set(allFaces().compactMap(\.face.apple))
        update(lost.compactMap { f in
            let box = f.face.box
            let near = (free[f.asset] ?? []).filter { !known.contains($0.id) }
                .map { ($0, max(FaceBoxes.overlap($0.box, box), f.face.fromTop == true ? FaceBoxes.overlap(FaceBoxes.flipped($0.box), box) : 0)) }
                .max { $0.1 < $1.1 }
            guard let near, near.1 > 0.8 else { return nil }
            free[f.asset]?.removeAll { $0.id == near.0.id }
            var f = f; f.face.apple = near.0.id; return f
        })
    }

    /// Apple's boxes are counted from the top from here on.
    func settleBoxes(upsideDown: Bool) {
        writing.withLock {
            var changed: [FaceRecord] = []
            lock.withLock {
                for (id, var f) in faces where f.face.fromTop != true {
                    if upsideDown { f.face.y = 1 - f.face.y - f.face.h }
                    f.face.fromTop = true
                    faces[id] = f
                    changed.append(f)
                }
                if !changed.isEmpty { revision += 1 }
            }
            if !changed.isEmpty { transaction { for r in changed { write(face: r) } } }
        }
    }

    /// Photos in which this app has yet to look at somebody's face: a few faces of everybody, the biggest ones first.
    /// Everybody's first photo before anybody's second; who is on many photos first.
    func toLookAt(visible: Set<String>, first: String? = nil, each: Int = 4) -> [String] {
        var mine: [String: [FaceRecord]] = [:]
        for f in allFaces() where visible.contains(f.asset) { if let p = f.person { mine[p, default: []].append(f) } }
        var turns: [(turn: Int, size: Int, asset: String)] = []
        for (p, list) in mine {
            let done = list.filter { $0.face.triedWith != nil }, good = done.filter { $0.face.captureQuality != nil }.count
            guard good < each, done.count < 3 * each else { continue }
            let next = list.filter { $0.face.triedWith == nil }.sorted { ($0.face.w, $0.id) > ($1.face.w, $1.id) }.prefix(each - good)
            for (i, f) in next.enumerated() { turns.append((p == first ? -1 : good + i, list.count, f.asset)) }
        }
        var had = Set<String>()
        return turns.sorted { $0.turn != $1.turn ? $0.turn < $1.turn : $0.size != $1.size ? $0.size > $1.size : $0.asset < $1.asset }
            .map(\.asset).filter { had.insert($0).inserted }
    }

    /// What this app's own look at a photo says about Apple's faces: how good each one is, and a vector to compare it by.
    /// Whose they are does not change. Returns the people whose picture may be another one now.
    func saw(_ asset: String, _ found: [DetectedFace], model: FaceModel = .current) -> Set<String> {
        var affected = Set<String>()
        writing.withLock {
            var left = found
            var changed: [FaceRecord] = []
            lock.withLock {
                let current = (byAsset[asset] ?? []).compactMap { faces[$0] }.sorted { $0.face.w > $1.face.w }
                for var f in current {
                    f.face.tried = true; f.face.triedWith = model.id
                    let near = left.indices.map { ($0, FaceBoxes.overlap(left[$0].box, f.face.box)) }.max { $0.1 < $1.1 }
                    if let near, near.1 >= 0.25 {
                        let s = left.remove(at: near.0)
                        f.face.quality = s.quality; f.face.captureQuality = s.captureQuality ?? 0.5
                        f.face.embedding = s.embedding; f.face.model = s.model; f.face.strength = s.strength; f.face.pixels = s.pixels
                    } else {
                        f.face.captureQuality = nil
                    }
                    faces[f.id] = f
                    changed.append(f)
                    if let p = f.person { affected.insert(p) }
                }
                if !changed.isEmpty { revision += 1 }
            }
            if !changed.isEmpty { transaction { for r in changed { write(face: r) } } }
        }
        return affected
    }

    // MARK: Faces

    func faces(of asset: String) -> [FaceRecord] { lock.withLock { (byAsset[asset] ?? []).compactMap { faces[$0] } } }
    func face(_ id: String) -> FaceRecord? { lock.withLock { faces[id] } }
    func allFaces() -> [FaceRecord] { lock.withLock { Array(faces.values) } }
    var faceCount: Int { lock.withLock { faces.count } }

    /// Faces found in a photo by the analysis (replaces earlier ones). Who a face was – given by hand or grouped
    /// automatically – stays with the face at the same place, and the face keeps its ID, so analyzing again (a newer
    /// analyzer, a better model or picture) never empties a named person. A face with a person or a correction that
    /// is not found this time is kept as it was.
    func put(asset: String, _ found: [DetectedFace], onlyCorrectionsStay: Bool = false) {
        writing.lock(); defer { writing.unlock() }
        let new = lock.withLock { () -> [FaceRecord] in
            let old = (byAsset[asset] ?? []).compactMap { faces[$0] }
            // best overlaps first, one to one
            var pairs: [(old: Int, new: Int, overlap: Float)] = []
            for (i, o) in old.enumerated() {
                for (j, f) in found.enumerated() {
                    let s = Self.overlap(o.face, f)
                    if s >= 0.4 { pairs.append((i, j, s)) }
                }
            }
            pairs.sort { $0.overlap != $1.overlap ? $0.overlap > $1.overlap : ($0.old, $0.new) < ($1.old, $1.new) }
            var oldOf: [Int: Int] = [:], used = Set<Int>()
            for p in pairs where oldOf[p.new] == nil && !used.contains(p.old) { oldOf[p.new] = p.old; used.insert(p.old) }

            var new: [FaceRecord] = old.indices.filter { !used.contains($0) }.map { old[$0] }
                .filter { $0.manual || !$0.rejected.isEmpty || ($0.person != nil && !onlyCorrectionsStay) }
            var ids = Set(new.map(\.id)).union(used.map { old[$0].id })
            for (j, f) in found.enumerated() {
                var r: FaceRecord
                if let i = oldOf[j] {
                    r = old[i]
                    r.face = f
                    // a vector the model could not make this time (landmarks missed) is not thrown away
                    if f.embedding == nil, let e = old[i].face.embedding {
                        r.face.embedding = e; r.face.model = old[i].face.model; r.face.strength = old[i].face.strength
                        r.face.pixels = old[i].face.pixels
                    }
                } else {
                    var n = j
                    while ids.contains("\(asset)#\(n)") { n += 1 }
                    r = FaceRecord(id: "\(asset)#\(n)", asset: asset, face: f)
                    ids.insert(r.id)
                }
                new.append(r)
            }
            for o in old { faces[o.id] = nil }
            byAsset[asset] = new.map(\.id)
            for r in new { faces[r.id] = r }
            byPerson = nil; revision += 1
            return new
        }
        transaction {
            delete("DELETE FROM face WHERE asset = ?", asset)
            for r in new { write(face: r) }
        }
    }

    /// Only fill missing analysis. A local correction is authoritative even before the
    /// face model loads. Check and replace together so an intervening edit wins.
    func adopt(asset: String, _ records: [FaceRecord]) -> Bool {
        guard !records.isEmpty else { return false }
        return writing.withLock {
            let accepted = lock.withLock {
                let old = (byAsset[asset] ?? []).compactMap { faces[$0] }
                guard old.allSatisfy({ $0.face.embedding == nil && !$0.manual && $0.rejected.isEmpty }) else { return false }
                for o in old { faces[o.id] = nil }
                byAsset[asset] = records.map(\.id)
                for r in records { faces[r.id] = r }
                byPerson = nil; revision += 1
                return true
            }
            guard accepted else { return false }
            transaction {
                delete("DELETE FROM face WHERE asset = ?", asset)
                for r in records { write(face: r) }
            }
            return true
        }
    }

    /// Faces were aligned wrongly before (the model saw an eye, not a face), so their vectors and the automatic
    /// grouping are worthless: drop both and let the analysis run again for photos with faces. Kept: faces put
    /// to a person by hand, "Not this person", and every named person.
    func resetAutomaticGrouping() {
        let changed = allFaces().map { r -> FaceRecord in
            var r = r
            r.face.embedding = nil; r.face.tried = nil; r.face.model = nil; r.face.triedWith = nil
            if !r.manual { r.person = nil }
            return r
        }
        update(changed)
        let used = Set(changed.compactMap(\.person))
        removePeople(allPeople().filter { $0.name.isEmpty && !used.contains($0.id) }.map(\.id))
    }

    /// Analyzed before the face model (or this better one) was there: the faces need their identity vectors. (Faces
    /// the model already looked at without result are not tried again on every run.)
    func needsEmbedding(_ asset: String, model: FaceModel = .current) -> Bool {
        lock.withLock { (byAsset[asset] ?? []).contains { faces[$0]?.face.outdated(for: model) ?? false } }
    }

    /// This model looked at the photo: what it could not read is not asked again until a better model comes.
    func markTried(_ asset: String, model: FaceModel = .current) {
        writing.withLock {
            let left = lock.withLock {
                let list = (byAsset[asset] ?? []).compactMap { faces[$0] }.filter { $0.face.outdated(for: model) }.map { r -> FaceRecord in
                    var r = r; r.face.tried = true; r.face.triedWith = model.id; return r
                }
                for r in list { faces[r.id] = r }
                return list
            }
            guard !left.isEmpty else { return }
            transaction { for r in left { write(face: r) } }
        }
    }

    /// The faces of a photo that belong to somebody or carry a correction.
    func placed(in asset: String) -> [DetectedFace] {
        faces(of: asset).filter { $0.person != nil || $0.manual || !$0.rejected.isEmpty }.map(\.face)
    }

    /// Photos with a face that still needs its identity vector (`needsEmbedding`), in one pass.
    func assetsNeedingEmbedding(model: FaceModel = .current) -> Set<String> {
        lock.withLock { Set(faces.values.filter { $0.face.outdated(for: model) }.map(\.asset)) }
    }

    /// Photos of people somebody named, favorited or corrected (their faces get new vectors first).
    func assetsOfKnownPeople() -> Set<String> {
        lock.withLock {
            let known = Set(people.values.filter { !$0.name.isEmpty || $0.favorite }.map(\.id))
            return Set(faces.values.filter { f in f.manual || (f.person.map(known.contains) ?? false) }.map(\.asset))
        }
    }

    /// Unnamed people without a single face (left over from an old grouping, or taken over from another device's
    /// copy made before the faces were analysed again) – nothing to show, they only inflate the count.
    /// Only people older than `age`, so one just created by hand is not removed before its face is assigned.
    @discardableResult
    func removeEmptyUnnamedPeople(olderThan age: TimeInterval = 3600) -> Int {
        let used = lock.withLock { Set(faces.values.compactMap(\.person)).union(faces.values.flatMap(\.rejected)) }
        let cutoff = Date().addingTimeInterval(-age)
        let empty = allPeople().filter { $0.name.isEmpty && !$0.favorite && !$0.hidden && $0.coverAsset == nil && $0.birthDate == nil && !used.contains($0.id) && $0.created < cutoff }.map(\.id)
        if !empty.isEmpty { removePeople(empty) }
        return empty.count
    }

    /// Intersection over union of two face boxes (1 = the same place).
    static func overlap(_ a: DetectedFace, _ b: DetectedFace) -> Float {
        let ix = max(0, min(a.x + a.w, b.x + b.w) - max(a.x, b.x))
        let iy = max(0, min(a.y + a.h, b.y + b.h) - max(a.y, b.y))
        let inter = ix * iy
        let union = a.w * a.h + b.w * b.h - inter
        return union > 0 ? inter / union : 0
    }

    /// Refresh in place only on an unambiguous, one-to-one spatial match.
    /// Detection order can change. Never replace the asset's face list or its corrections.
    @discardableResult
    func refreshDetections(asset: String, found: [DetectedFace]) -> Int {
        let original = faces(of: asset)
        var changed: [FaceRecord] = []
        for var record in original where !record.manual {
            let matches = found.filter { Self.overlap(record.face, $0) >= 0.65 }
            guard matches.count == 1, let match = matches.first, match.usable,
                  original.filter({ Self.overlap($0.face, match) >= 0.65 }).count == 1 else { continue }
            guard FaceModel.rank(match.model) <= FaceModel.rank(record.face.model) else { continue }   // never a weaker model's
            record.face = match
            changed.append(record)
        }
        updateAutomatic(changed, original: original)
        return changed.count
    }

    /// Ignore a stale decision about a face that was changed by hand or detected again meanwhile.
    func updateAutomatic(_ changed: [FaceRecord], original: [FaceRecord]) {
        guard !changed.isEmpty else { return }
        let before = Dictionary(uniqueKeysWithValues: original.map { ($0.id, $0) })
        writing.withLock {
            let current = lock.withLock {
                let list = changed.filter { !$0.manual && faces[$0.id] != nil && faces[$0.id] == before[$0.id] }
                guard !list.isEmpty else { return list }
                for r in list { faces[r.id] = r }
                byPerson = nil
                revision += 1
                return list
            }
            guard !current.isEmpty else { return }
            transaction { for r in current { write(face: r) } }
        }
    }

    func update(_ changed: [FaceRecord]) {
        guard !changed.isEmpty else { return }
        writing.withLock {
            lock.withLock { for r in changed { faces[r.id] = r }; byPerson = nil; revision += 1 }
            transaction { for r in changed { write(face: r) } }
        }
    }

    // MARK: People

    func person(_ id: String) -> PersonRecord? { lock.withLock { people[id] } }
    func allPeople() -> [PersonRecord] { lock.withLock { Array(people.values) } }

    /// Asset IDs with a face of this person.
    func assets(of person: String) -> Set<String> {
        lock.withLock {
            if byPerson == nil {
                var m: [String: Set<String>] = [:]
                for f in faces.values { if let p = f.person { m[p, default: []].insert(f.asset) } }
                byPerson = m
            }
            return byPerson?[person] ?? []
        }
    }

    /// Photos of a person that are still in the library. `visible`: the library's (not hidden) photos;
    /// nil counts every photo with a face of theirs.
    func count(of person: String, visible: Set<String>? = nil) -> Int {
        let all = assets(of: person)
        guard let visible else { return all.count }
        return all.count <= visible.count ? all.filter(visible.contains).count : visible.intersection(all).count
    }

    /// Number of photos of every person in one pass over the faces, counting only `visible` photos when given.
    func photoCounts(visible: Set<String>? = nil) -> [String: Int] {
        lock.withLock {
            var m: [String: Set<String>] = [:]
            for f in faces.values {
                guard let p = f.person, visible?.contains(f.asset) ?? true else { continue }
                m[p, default: []].insert(f.asset)
            }
            return m.mapValues(\.count)
        }
    }

    /// People with enough photos to be shown (and everyone named). Deleted and hidden photos do not count
    /// when `visible` is given.
    func shown(withHidden: Bool, visible: Set<String>? = nil, from least: Int = minPhotos) -> [PersonRecord] {
        shown(withHidden: withHidden, counts: photoCounts(visible: visible), from: least)
    }

    /// Same, with the photo counts already at hand (`photoCounts`).
    func shown(withHidden: Bool, counts: [String: Int], from least: Int = minPhotos) -> [PersonRecord] {
        allPeople().filter { (withHidden || !$0.hidden) && (!$0.name.isEmpty || (counts[$0.id] ?? 0) >= least) }
    }

    /// People in a photo (shown ones only, named first). `counts`: photos per person (`photoCounts`); nil counts
    /// every photo.
    func people(in asset: String, counts: [String: Int]? = nil) -> [PersonRecord] {
        let ids = Set(faces(of: asset).compactMap(\.person))
        return ids.compactMap { person($0) }
            .filter { !$0.name.isEmpty || (counts?[$0.id] ?? assets(of: $0.id).count) >= Self.minPhotos }
            .sorted { $0.name.isEmpty != $1.name.isEmpty ? !$0.name.isEmpty : $0.id < $1.id }
    }

    @discardableResult
    func createPerson(_ name: String = "") -> PersonRecord {
        let p = PersonRecord(id: "person-" + UUID().uuidString.lowercased(), name: name)
        save(p)
        return p
    }

    /// People that became part of somebody else, and people whose name was taken away: an older copy from Drime must not bring
    /// them back.
    private static let mergedKey = "analysis.mergedPeople", unnamedKey = "analysis.unnamedPeople"
    private func note(_ key: String, _ ids: [String], _ on: Bool) {
        guard self === Self.shared, !ids.isEmpty else { return }
        var all = UserDefaults.standard.stringArray(forKey: key) ?? []
        guard on || ids.contains(where: all.contains) else { return }
        all.removeAll { ids.contains($0) }
        if on { all += ids }
        UserDefaults.standard.set(Array(all.suffix(3_000)), forKey: key)
    }
    func isMergedAway(_ id: String) -> Bool { person(id) == nil && (UserDefaults.standard.stringArray(forKey: Self.mergedKey) ?? []).contains(id) }
    func isUnnamed(_ id: String) -> Bool { (UserDefaults.standard.stringArray(forKey: Self.unnamedKey) ?? []).contains(id) }

    func save(_ p: PersonRecord) {
        writing.withLock {
            lock.withLock { people[p.id] = p; revision += 1 }
            write(person: p)
        }
    }

    func updatePerson(_ id: String, _ change: (inout PersonRecord) -> Void) {
        writing.lock(); defer { writing.unlock() }   // (two changes at once: neither undoes the other)
        guard var p = person(id) else { return }
        let old = p
        change(&p)
        // a name given by hand is no longer the automatic one
        if p.name != old.name, p.autoContact == old.autoContact { p.autoContact = nil }
        if p.name.isEmpty != old.name.isEmpty { note(Self.unnamedKey, [id], p.name.isEmpty) }
        save(p)
    }

    func removePeople(_ ids: [String]) {
        writing.withLock {
            lock.withLock { for id in ids { people[id] = nil }; revision += 1 }
            transaction { for id in ids { delete("DELETE FROM person WHERE id = ?", id) } }
        }
    }

    /// `others` become `target` (their faces too). A name is kept if the target has none.
    func merge(into target: String, _ others: [String]) {
        let others = others.filter { $0 != target }
        guard !others.isEmpty else { return }
        if self === Self.shared { Self.onMerge?(others, target) }
        var renamed = false
        writing.withLock {
            var moved: [FaceRecord] = []
            var updatedTarget: PersonRecord?
            lock.withLock {
                for (id, var f) in faces where f.person.map(others.contains) ?? false {
                    f.person = target; f.manual = true
                    faces[id] = f
                    moved.append(f)
                }
                if var t = people[target], t.name.isEmpty,
                   let named = others.compactMap({ people[$0] }).first(where: { !$0.name.isEmpty }) {
                    t.name = named.name; t.birthDate = t.birthDate ?? named.birthDate
                    if let c = named.autoContact { t.autoContact = c }
                    people[target] = t
                    updatedTarget = t
                    renamed = true
                }
                for id in others { people[id] = nil }
                byPerson = nil; revision += 1
            }
            transaction {
                for f in moved { write(face: f) }
                if let updatedTarget { write(person: updatedTarget) }
                for id in others { delete("DELETE FROM person WHERE id = ?", id) }
            }
        }
        if renamed { note(Self.unnamedKey, [target], false) }
        note(Self.mergedKey, others, true)
    }

    /// Like a merge by hand, but faces stay movable and candidate people are checked atomically under writing.withLock.
    func mergeKeepingAutomatic(into target: String, _ others: [String]) -> Set<String> {
        let candidates = others.filter { $0 != target }
        guard !candidates.isEmpty else { return [] }
        var removed = Set<String>()
        writing.withLock {
            var moved: [FaceRecord] = []
            lock.withLock {
                guard people[target] != nil else { return }
                var eligible = Set(candidates.filter { id in
                    guard let p = people[id] else { return false }
                    return p.name.isEmpty && !p.favorite && !p.hidden && p.coverAsset == nil && p.birthDate == nil
                })
                guard !eligible.isEmpty else { return }
                var assetsByPerson: [String: Set<String>] = [:]
                for f in faces.values {
                    eligible.subtract(f.rejected)
                    if let p = f.person {
                        assetsByPerson[p, default: []].insert(f.asset)
                        if f.manual || f.rejected.contains(target) { eligible.remove(p) }
                    }
                }
                var used = assetsByPerson[target] ?? []
                for id in candidates where eligible.contains(id) {
                    let assets = assetsByPerson[id] ?? []
                    if assets.isDisjoint(with: used) { used.formUnion(assets) }
                    else { eligible.remove(id) }
                }
                guard !eligible.isEmpty else { return }
                for (id, var f) in faces where f.person.map(eligible.contains) ?? false {
                    f.person = target
                    faces[id] = f
                    moved.append(f)
                }
                for id in eligible { people[id] = nil }
                removed = eligible
                byPerson = nil; revision += 1
            }
            if !removed.isEmpty {
                transaction {
                    for f in moved { write(face: f) }
                    for id in removed { delete("DELETE FROM person WHERE id = ?", id) }
                }
            }
        }
        return removed
    }

    /// The face is someone else: it leaves the person and never goes back there by itself.
    func reject(asset: String, person: String) {
        let changed = faces(of: asset).filter { $0.person == person }.map { f -> FaceRecord in
            var f = f; f.person = nil; f.manual = false
            if !f.rejected.contains(person) { f.rejected.append(person) }
            return f
        }
        update(changed)
    }

    /// This one face is not that person.
    func refuse(_ faceID: String, person: String) {
        guard var f = face(faceID), !f.rejected.contains(person) else { return }
        if f.person == person { f.person = nil; f.manual = false }
        f.rejected.append(person)
        update([f])
    }

    func assign(_ faceID: String, to person: String) {
        guard var f = face(faceID) else { return }
        f.person = person; f.manual = true; f.rejected.removeAll { $0 == person }
        update([f])
    }

    /// The face to show for a person: the chosen key photo, else the biggest, most frontal one
    /// (from the photos in `visible`, when given).
    func coverFace(_ person: String, visible: Set<String>? = nil) -> FaceRecord? {
        let p = self.person(person)
        let mine = allFaces().filter { $0.person == person && (visible?.contains($0.asset) ?? true) }
        if let c = p?.coverAsset, let f = mine.first(where: { $0.asset == c }) { return f }
        return mine.max { $0.face.coverScore < $1.face.coverScore }
    }

    func reset() {
        writing.withLock {
            lock.withLock { faces = [:]; byAsset = [:]; people = [:]; seen = [:]; byPerson = nil; revision += 1 }
            exec("DELETE FROM face; DELETE FROM person; DELETE FROM seen;")
        }
    }

    /// `reset`, and nothing of it is left in the file
    func erase() { reset(); writing.withLock { exec("VACUUM"); exec("PRAGMA wal_checkpoint(TRUNCATE)") } }

    /// People from before iOS 27, in the file Apple's grouping doesn't read. Only when the owner deletes everything about people.
    static func eraseOlder() {
        let old = "faces.sqlite", dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        guard usesApple, FileManager.default.fileExists(atPath: dir.appendingPathComponent("Drime/" + old).path) else { return }
        FaceStore(file: old).erase()
    }

    // MARK: SQLite

    private func exec(_ sql: String) { StoreDisk.exec(db, sql) }
    /// Caller holds `writing`.
    private func transaction(_ work: () -> Void) { StoreDisk.transaction(db, work) }

    private func rows(_ sql: String) -> [(String, Data)] {
        guard let db else { return [] }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        var out: [(String, Data)] = []
        while sqlite3_step(st) == SQLITE_ROW {
            let k = sqlite3_column_text(st, 0).map { String(cString: $0) } ?? ""
            guard let p = sqlite3_column_blob(st, 1) else { continue }
            out.append((k, Data(bytes: p, count: Int(sqlite3_column_bytes(st, 1)))))
        }
        return out
    }

    private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    private func write(_ sql: String, _ key: String, _ data: Data) {
        guard let db else { return }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, key, -1, transient)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(st, 2, $0.baseAddress, Int32(data.count), transient) }
        sqlite3_step(st)
    }

    private func write(face r: FaceRecord) {
        guard let db, let data = try? JSONEncoder().encode(r) else { return }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO face VALUES (?, ?, ?)", -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, r.id, -1, transient)
        sqlite3_bind_text(st, 2, r.asset, -1, transient)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(st, 3, $0.baseAddress, Int32(data.count), transient) }
        sqlite3_step(st)
    }

    private func write(person p: PersonRecord) {
        guard let db, let data = try? JSONEncoder().encode(p) else { return }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO person VALUES (?, ?)", -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, p.id, -1, transient)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(st, 2, $0.baseAddress, Int32(data.count), transient) }
        sqlite3_step(st)
    }

    private func delete(_ sql: String, _ key: String) {
        guard let db else { return }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, key, -1, transient)
        sqlite3_step(st)
    }
}

/// How the stores of the analysis write (this file and `VisionStore`).
enum StoreDisk {
    /// Told what SQLite refused (set once at the start of the app; this file also compiles without the app)
    nonisolated(unsafe) static var onProblem: ((String) -> Void)?

    @discardableResult
    static func exec(_ db: OpaquePointer?, _ sql: String) -> Bool {
        guard let db else { return false }
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        if code != SQLITE_OK { onProblem?("store: \(sql.prefix(12)) failed – \(code)") }
        return code == SQLITE_OK
    }

    /// All of it or nothing, and never left open: everything written after that would be lost with it.
    static func transaction(_ db: OpaquePointer?, _ work: () -> Void) {
        let begun = exec(db, "BEGIN")
        work()
        if begun, !exec(db, "COMMIT") { exec(db, "ROLLBACK") }
    }
}
