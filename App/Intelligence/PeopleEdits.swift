import Foundation

/// Putting people's photos together on someone's behalf (AI assistants). Counts as done by hand, so the automatic grouping
/// leaves it alone, and every change can be taken back.
enum PeopleEdits {
    struct Outcome {
        /// Photos (or people) changed; those that were like that already
        var applied = 0, already = 0
        /// Why not → how many
        var refused: [String: Int] = [:]
        var undo: Undo?
        mutating func refuse(_ why: String, _ n: Int = 1) { if n > 0 { refused[why, default: 0] += n } }
    }

    /// How it was before. A face or a person changed again since stays as it is.
    struct Undo: Codable, Equatable {
        struct Face: Codable, Equatable { var id: String; var person: String?; var manual: Bool; var rejected: [String]; var now: String? }
        struct Person: Codable, Equatable { var before: PersonRecord?; var after: PersonRecord? }
        var faces: [Face] = []
        var people: [Person] = []
        var isEmpty: Bool { faces.isEmpty && people.isEmpty }
    }

    static let noFace = "No face was recognised in these items."
    static let someoneElse = "The faces there belong to other people. Say from whom (from_person)."
    static let unclear = "Several unknown faces in the item, and it is not clear which one is meant."
    static let ownerSaidNo = "The owner said this is somebody else."

    /// Faces of nobody an assistant knows: given to no one, or in a small group that has no name (`listed`: the people shown).
    static func isUnknown(_ f: FaceRecord, _ store: FaceStore, listed: Set<String>) -> Bool {
        guard let p = f.person else { return true }
        return !listed.contains(p) && store.person(p)?.hidden != true
    }

    /// The face of `person` in each photo is theirs. With several unknown faces in one photo the one that clearly looks like
    /// them is taken, else none. `new`: the person is made, with this name, if there is a face for them.
    static func add(_ assets: [String], to person: String, from other: String? = nil, new name: String? = nil, listed: Set<String>,
                    in store: FaceStore = .shared, model: FaceModel = .current) -> Outcome {
        var out = Outcome(), chosen: [FaceRecord] = [], open: [[FaceRecord]] = []
        for a in assets {
            let faces = store.faces(of: a)
            guard !faces.isEmpty else { out.refuse(noFace); continue }
            if faces.contains(where: { $0.person == person }) { out.already += 1; continue }
            let free = faces.filter { f in other.map { f.person == $0 } ?? isUnknown(f, store, listed: listed) }
            guard !free.isEmpty else { out.refuse(someoneElse); continue }
            let may = free.filter { !$0.rejected.contains(person) }
            if may.isEmpty { out.refuse(ownerSaidNo) } else if may.count == 1, free.count == 1 { chosen.append(may[0]) } else { open.append(may) }
        }
        if !open.isEmpty {
            let known = (store.allFaces().filter { $0.person == person } + chosen).filter { $0.face.comparable(model) }.sorted { $0.id < $1.id }
            let looks = known.isEmpty ? [] : PeopleClusterer.looks(of: [person: known], model: model)[person] ?? []
            for faces in open {
                let fits = faces.map { f -> (FaceRecord, Float) in
                    guard f.face.comparable(model), let v = f.face.embedding else { return (f, -1) }
                    return (f, looks.map { FaceGrouping.average($0.sum, $0.count, v, 1) }.max() ?? -1)
                }.sorted { $0.1 > $1.1 }
                if fits[0].1 >= model.tuning.join, fits.count == 1 || fits[0].1 - fits[1].1 >= model.tuning.lead { chosen.append(fits[0].0) } else { out.refuse(unclear) }
            }
        }
        guard !chosen.isEmpty else { return out }
        var undo = Undo()
        if store.person(person) == nil, let name {
            let p = PersonRecord(id: person, name: name)
            store.save(p)
            undo.people.append(.init(before: nil, after: p))
        }
        store.update(chosen.map { f in
            undo.faces.append(.init(id: f.id, person: f.person, manual: f.manual, rejected: f.rejected, now: person))
            var f = f; f.person = person; f.manual = true
            return f
        })
        out.applied = chosen.count
        out.undo = undo
        return out
    }

    /// "Not this person" for these photos.
    static func remove(_ assets: [String], from person: String, in store: FaceStore = .shared) -> Outcome {
        var out = Outcome(), undo = Undo()
        for a in assets {
            let mine = store.faces(of: a).filter { $0.person == person }
            guard !mine.isEmpty else { out.already += 1; continue }
            undo.faces += mine.map { .init(id: $0.id, person: person, manual: $0.manual, rejected: $0.rejected, now: nil) }
            store.reject(asset: a, person: person)
            out.applied += 1
        }
        out.undo = undo.isEmpty ? nil : undo
        return out
    }

    /// `others` are the same person as `person`.
    static func merge(_ others: [String], into person: String, in store: FaceStore = .shared) -> Outcome {
        var out = Outcome(), undo = Undo()
        let gone = others.compactMap { $0 == person ? nil : store.person($0) }
        guard !gone.isEmpty, let before = store.person(person) else { return out }
        let ids = Set(gone.map(\.id))
        undo.faces = store.allFaces().filter { $0.person.map(ids.contains) ?? false }
            .map { .init(id: $0.id, person: $0.person, manual: $0.manual, rejected: $0.rejected, now: person) }
        store.merge(into: person, gone.map(\.id))
        undo.people = gone.map { .init(before: $0, after: nil) }
        if let after = store.person(person), after != before { undo.people.append(.init(before: before, after: after)) }
        out.applied = gone.count
        out.undo = undo
        return out
    }

    /// Out of People, as with "Hide Person".
    static func hide(_ person: String, in store: FaceStore = .shared) -> Outcome {
        var out = Outcome()
        guard let before = store.person(person) else { return out }
        if before.hidden { out.already = 1; return out }
        store.updatePerson(person) { $0.hidden = true }
        out.applied = 1
        out.undo = Undo(people: [.init(before: before, after: store.person(person))])
        return out
    }

    /// Returns how many faces and people are as before again.
    static func restore(_ u: Undo, in store: FaceStore = .shared) -> Int {
        var n = 0
        // first the people who are missing: a face needs somebody to go back to
        for p in u.people {
            guard let before = p.before else { continue }
            let now = store.person(before.id)
            if let after = p.after {
                guard var x = now, x.name == after.name, x.hidden == after.hidden else { continue }
                x.name = before.name; x.hidden = before.hidden; x.birthDate = before.birthDate; x.autoContact = before.autoContact
                if x != now { store.save(x); n += 1 }
            } else if now == nil { store.save(before); n += 1 }
        }
        let back = u.faces.compactMap { was -> FaceRecord? in
            guard var f = store.face(was.id), f.person == was.now, was.person.map({ store.person($0) != nil }) ?? true else { return nil }
            f.person = was.person; f.manual = was.manual; f.rejected = was.rejected
            return f
        }
        store.update(back)
        n += back.count
        // someone made for this, now without a photo
        for p in u.people where p.before == nil {
            if let after = p.after, store.person(after.id)?.name == after.name, store.assets(of: after.id).isEmpty { store.removePeople([after.id]); n += 1 }
        }
        return n
    }
}
