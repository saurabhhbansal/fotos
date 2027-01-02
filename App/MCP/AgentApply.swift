import Foundation

/// What applying a change needs from the library. The app's is `AgentLibraryAdapter`; the check script has a mock.
/// Items the agent may not know about (hidden, deleted, in iCloud Shared Albums) do not exist here.
@MainActor
protocol AgentLibrary: AnyObject {
    func exists(_ item: String) -> Bool
    func isFavorite(_ item: String) -> Bool
    func caption(_ item: String) -> String
    /// Only items in Photos (or freed ones) can be in one of the iPhone's albums.
    func canJoinAlbum(_ item: String) -> Bool
    func albumName(_ album: String) -> String?
    func albumMembers(_ album: String) -> Set<String>
    func album(named: String) -> String?
    func albums(named: String) -> [String]
    func personName(_ person: String) -> String?
    /// True even when the person is hidden, so `create_person` never adds faces to a hidden person
    func personExists(_ person: String) -> Bool

    func setFavorite(_ items: [String], _ value: Bool) async throws
    func setCaptions(_ captions: [String: String]) async throws
    func createAlbum(_ name: String, _ items: [String]) async throws -> String
    func renameAlbum(_ album: String, _ name: String) async throws
    func addToAlbum(_ album: String, _ items: [String]) async throws
    func removeFromAlbum(_ album: String, _ items: [String]) async throws
    func setPersonName(_ person: String, _ name: String) async throws

    /// Takes back an album that was made here (its photos stay). iOS may ask.
    func deleteAlbum(_ album: String) async throws
    /// The face of `person` in these items is theirs. `new`: makes the person, with this name.
    func addToPerson(_ person: String, _ items: [String], from: String?, new: String?) async throws -> AgentPeopleResult
    func removeFromPerson(_ person: String, _ items: [String]) async throws -> AgentPeopleResult
    func mergePeople(_ others: [String], into person: String) async throws -> AgentPeopleResult
    func hidePerson(_ person: String) async throws -> AgentPeopleResult
    /// Returns how much is as before again
    func restorePeople(_ undo: String) async throws -> Int
}

extension AgentLibrary {
    func albums(named: String) -> [String] { album(named: named).map { [$0] } ?? [] }
    func personExists(_ person: String) -> Bool { personName(person) != nil }
}

struct AgentPeopleResult: Sendable, Equatable {
    var applied = 0, already = 0
    /// Why not → how many
    var refused: [String: Int] = [:]
    /// What `restorePeople` needs
    var undo: String?
}

/// Applies the agent's change files. Every change can be applied twice with the same outcome: finished files are
/// known by ID, an interrupted one goes on after its last finished operation, and each operation compares three
/// values – what the agent saw, what is there now, what it wants. If the owner changed the same thing on the phone
/// since, the phone wins and the change is reported as skipped.
///
/// Deletes, album deletion and Free Up Space are never applied here: they become requests for the owner.
@MainActor
final class AgentApplier {
    private(set) var state: AgentState
    private let library: AgentLibrary
    /// Called after every step, so a crash repeats at most one operation (which then finds itself done).
    private let save: (AgentState) -> Void
    /// Tries for an operation the library refuses (Photos busy, phone locked) before it is reported as failed
    static let maxAttempts = 3

    init(state: AgentState, library: AgentLibrary, save: @escaping (AgentState) -> Void) {
        self.state = state; self.library = library; self.save = save
    }

    private func commit() { save(state) }

    func isDone(_ id: String) -> Bool { state.batch(id)?.finished == true || state.seen.contains(id) }

    /// A file that cannot be a change. Without an ID there is nothing to report to; it is just dropped.
    func reject(_ r: AgentChange.Rejected, now: Date = Date()) {
        guard let id = r.id, !isDone(id) else { return }
        finish(id, count: 1, client: nil, note: nil, result: .rejected("change", r.reason), now: now)
    }

    /// The whole change is refused (changes are switched off in the app).
    func refuse(_ c: AgentChange, _ why: String, now: Date = Date()) {
        guard !isDone(c.id) else { return }
        finish(c.id, count: 1, client: c.client, note: c.note, result: .rejected("change", why), now: now)
    }

    private func finish(_ id: String, count: Int, client: String?, note: String?, result: AgentOpResult, now: Date) {
        var b = AgentBatch(id: id, received: now, client: client, note: note, count: count)
        b.results = [result]
        b.generation = state.generation
        state.put(b); commit()
    }

    /// Changes in the order they were uploaded. Returns true when all of them are finished; false: the library
    /// refused something, the rest waits for the next pass (order matters, so nothing overtakes it).
    @discardableResult
    func apply(_ changes: [AgentChange], now: Date = Date()) async -> Bool {
        // Walk backwards so a cancel change that is itself cancelled later does not cancel earlier changes.
        let pending = changes.filter { !isDone($0.id) }
        var cancelled = Set<String>()
        for c in pending.reversed() {
            if cancelled.contains(c.id), state.batch(c.id) == nil { continue }
            for op in c.ops where op?.op == "cancel" {
                if let target = op?.change { cancelled.insert(target) }
            }
        }
        for c in pending {
            if cancelled.contains(c.id), state.batch(c.id) == nil {
                finish(c.id, count: 1, client: c.client, note: c.note, result: AgentOpResult(op: "change", status: .cancelled), now: now)
                continue
            }
            guard await apply(c, now: now) else { return false }
        }
        return true
    }

    private func apply(_ c: AgentChange, now: Date) async -> Bool {
        var b = state.batch(c.id) ?? AgentBatch(id: c.id, received: now, client: c.client, note: c.note, count: c.ops.count)
        while b.results.count < c.ops.count {
            guard let op = c.ops[b.results.count] else {
                b.results.append(.rejected("unknown", "This part of the change could not be read."))
                state.put(b); commit(); continue
            }
            if let why = op.problem {
                b.results.append(.rejected(AgentText.isID(op.op) ? op.op : "unknown", why))
                state.put(b); commit(); continue
            }
            do {
                let (r, undo) = try await run(op, in: &b)
                b.results.append(r)
                if let undo { b.undo.insert(undo, at: 0) }
                b.attempts = nil; b.creating = nil; b.creatingBefore = nil
            } catch {
                b.attempts = (b.attempts ?? 0) + 1
                guard !Task.isCancelled else { return false }
                guard (b.attempts ?? 0) >= Self.maxAttempts else { state.put(b); commit(); return false }
                b.attempts = nil; b.creating = nil; b.creatingBefore = nil
                b.results.append(AgentOpResult(op: op.op, status: .failed, reasons: ["The iPhone could not make this change."]))
            }
            b.generation = state.generation + 1
            state.put(b); commit()
        }
        return true
    }

    // MARK: Operations

    private static let gone = "No longer in the library (or hidden)."
    private static let albumGone = "The album no longer exists."
    private static let personGone = "The person no longer exists."
    private static let phoneWins = "Changed on the iPhone in the meantime; the iPhone's version was kept."

    private func album(_ id: String?) -> String? {
        guard let id else { return nil }
        let real = id.hasPrefix("new-") ? state.albumIDs[id] : id
        return real.flatMap { library.albumName($0) == nil ? nil : $0 }
    }

    /// Unique items that exist, in the given order; the others are counted as skipped.
    private func present(_ ids: [String]?, _ r: inout AgentOpResult) -> [String] {
        var seen = Set<String>()
        let unique = (ids ?? []).filter { seen.insert($0).inserted }
        let there = unique.filter(library.exists)
        r.skip(unique.count - there.count, Self.gone)
        return there
    }

    /// What was done, and the operation that takes it back (nil: nothing to take back, or not simple).
    private func run(_ op: AgentOp, in b: inout AgentBatch) async throws -> (AgentOpResult, AgentOp?) {
        var r = AgentOpResult(op: op.op)
        var undo: AgentOp?
        func already(_ n: Int) { if n > 0 { r.already = (r.already ?? 0) + n } }
        func take(_ x: AgentPeopleResult) {
            r.applied = x.applied; already(x.already)
            for (why, n) in x.refused.sorted(by: { $0.key < $1.key }) { r.reject(n, why) }
            if let u = x.undo { undo = AgentOp("restore_people", undo: u) }
        }

        switch op.op {
        case "set_favorite":
            let want = op.value == true
            let there = present(op.items, &r)
            let todo = there.filter { library.isFavorite($0) != want }
            already(there.count - todo.count)
            if !todo.isEmpty {
                try await library.setFavorite(todo, want)
                r.applied = todo.count
                undo = AgentOp("set_favorite", value: !want, items: todo)
            }

        case "set_captions":
            var todo: [String: String] = [:]
            var back: [AgentCaption] = []
            for c in op.captions ?? [] {
                guard library.exists(c.id) else { r.skip(1, Self.gone); continue }
                let now = todo[c.id] ?? library.caption(c.id)
                if now == c.text { already(1) }
                else if now != c.was { r.skip(1, Self.phoneWins) }
                else {
                    todo[c.id] = c.text; r.applied += 1
                    back.append(AgentCaption(id: c.id, was: c.text, text: now))
                }
            }
            if !todo.isEmpty {
                try await library.setCaptions(todo)
                undo = AgentOp("set_captions", captions: back.reversed())
            }

        case "create_album":
            let key = op.album ?? "", name = AgentText.name(op.name ?? "")
            let there = present(op.items, &r).filter { id in
                if library.canJoinAlbum(id) { return true }
                r.reject(1, "Only in Drime: such items cannot be in an iPhone album."); return false
            }
            if album(key) != nil { already(1); break }
            // interrupted right after the album was made: take that one (only if it holds nothing else)
            let createdAlbum: String? = {
                guard b.creating == key else { return nil }
                if let before = b.creatingBefore {
                    let old = Set(before)
                    return library.albums(named: name).first { !old.contains($0) }
                }
                return library.album(named: name)
            }()
            if let made = createdAlbum, library.albumMembers(made).isSubset(of: there) {
                let missing = there.filter { !library.albumMembers(made).contains($0) }
                if !missing.isEmpty { try await library.addToAlbum(made, missing) }
                state.albumIDs[key] = made
            } else {
                let before = library.albums(named: name)
                b.creating = key
                b.creatingBefore = before
                state.put(b); commit()
                do { state.albumIDs[key] = try await library.createAlbum(name, there) }
                catch {
                    // made, but not all photos are in it: the next try goes on with this one
                    let old = Set(before)
                    if !library.albums(named: name).contains(where: { !old.contains($0) }) {
                        b.creating = nil; b.creatingBefore = nil
                    }
                    throw error
                }
            }
            r.applied = 1
            if let made = state.albumIDs[key] { undo = AgentOp("take_album_back", items: there, album: made, name: name) }

        case "take_album_back":
            guard let a = op.album, let now = library.albumName(a) else { r.skip(1, Self.albumGone); break }
            // photos an assistant added in later changes went in for the same album; the owner's own keep it
            var put = Set(op.items ?? [])
            for b in state.batches {
                for u in b.undo where u.op == "remove_from_album" && u.album == a { put.formUnion(u.items ?? []) }
            }
            guard now == op.name, library.albumMembers(a).isSubset(of: put) else { r.skip(1, Self.phoneWins); break }
            try await library.deleteAlbum(a)
            r.applied = 1

        case "rename_album":
            guard let a = album(op.album), let now = library.albumName(a) else { r.skip(1, Self.albumGone); break }
            let want = AgentText.name(op.name ?? "")
            if now == want { already(1) }
            else if now != op.was { r.skip(1, Self.phoneWins) }
            else {
                try await library.renameAlbum(a, want); r.applied = 1
                undo = AgentOp("rename_album", album: a, was: want, name: now)
            }

        case "add_to_album":
            guard let a = album(op.album) else { r.skip(op.items?.count ?? 1, Self.albumGone); break }
            let inside = library.albumMembers(a)
            let there = present(op.items, &r)
            let missing = there.filter { !inside.contains($0) }
            already(there.count - missing.count)
            let todo = missing.filter(library.canJoinAlbum)
            r.reject(missing.count - todo.count, "Only in Drime: such items cannot be in an iPhone album.")
            if !todo.isEmpty {
                try await library.addToAlbum(a, todo); r.applied = todo.count
                undo = AgentOp("remove_from_album", items: todo, album: a)
            }

        case "remove_from_album":
            guard let a = album(op.album) else { r.skip(op.items?.count ?? 1, Self.albumGone); break }
            let inside = library.albumMembers(a)
            let there = present(op.items, &r)
            let todo = there.filter(inside.contains)
            already(there.count - todo.count)
            if !todo.isEmpty {
                try await library.removeFromAlbum(a, todo); r.applied = todo.count
                undo = AgentOp("add_to_album", items: todo, album: a)
            }

        case "name_person":
            guard let p = op.person, let now = library.personName(p) else { r.skip(1, Self.personGone); break }
            let want = AgentText.name(op.name ?? "")
            if now == want { already(1) }
            else if now != op.was { r.skip(1, Self.phoneWins) }
            else {
                try await library.setPersonName(p, want); r.applied = 1
                undo = AgentOp("name_person", person: p, was: want, name: now)
            }

        case "create_person":
            let there = present(op.items, &r)
            guard let p = op.person, !there.isEmpty else { break }
            if library.personExists(p) && library.personName(p) == nil {
                r.skip(there.count, Self.personGone); break
            }
            take(try await library.addToPerson(p, there, from: nil, new: AgentText.name(op.name ?? "")))

        case "add_to_person":
            guard let p = op.person, library.personName(p) != nil, op.from.map({ library.personName($0) != nil }) ?? true else {
                r.skip(op.items?.count ?? 1, Self.personGone); break
            }
            let there = present(op.items, &r)
            if !there.isEmpty { take(try await library.addToPerson(p, there, from: op.from, new: nil)) }

        case "remove_from_person":
            guard let p = op.person, library.personName(p) != nil else { r.skip(op.items?.count ?? 1, Self.personGone); break }
            let there = present(op.items, &r)
            if !there.isEmpty { take(try await library.removeFromPerson(p, there)) }

        case "merge_people":
            guard let p = op.person, library.personName(p) != nil else { r.skip(op.others?.count ?? 1, Self.personGone); break }
            var l: [String] = []
            for o in op.others ?? [] where o.id != p && !l.contains(o.id) {
                guard let now = library.personName(o.id) else { r.skip(1, Self.personGone); continue }
                if now == o.was { l.append(o.id) } else { r.skip(1, Self.phoneWins) }
            }
            if !l.isEmpty { take(try await library.mergePeople(l, into: p)) }

        case "hide_person":
            guard let p = op.person, let now = library.personName(p) else { r.skip(1, Self.personGone); break }
            if now == op.was { take(try await library.hidePerson(p)) } else { r.skip(1, Self.phoneWins) }

        case "restore_people": r.applied = try await library.restorePeople(op.undo ?? "")

        case "delete_items", "free_up":
            let there = present(op.items, &r)
            guard !there.isEmpty else { break }
            wait(op, there, nil, nil, b)
            r.status = .waiting
            return (r, nil)

        case "delete_album":
            guard let a = album(op.album), let now = library.albumName(a) else { r.skip(1, Self.albumGone); break }
            guard now == op.was else { r.skip(1, Self.phoneWins); break }
            wait(op, [], a, now, b)
            r.status = .waiting
            return (r, nil)

        case "cancel":
            let target = op.change ?? ""
            if withdraw(target) { r.applied = 1 }
            else if state.batch(target)?.status == .cancelled { already(1) }
            else if isDone(target) { r.reject(1, "Already applied; the owner can undo it in the app under AI Assistants → Activity.") }
            else { r.reject(1, "No such change.") }

        default: return (.rejected("unknown", "This version of the app does not know this kind of change."), nil)
        }
        r.settle()
        return (r, undo)
    }

    // MARK: Requests

    private func wait(_ op: AgentOp, _ items: [String], _ album: String?, _ name: String?, _ b: AgentBatch) {
        let q = AgentRequest(change: b.id, index: b.results.count, kind: op.op, items: items, album: album, albumName: name,
                             client: b.client, note: b.note, received: b.received)
        state.requests.removeAll { $0.id == q.id }
        state.requests.append(q)
    }

    /// This phone stops writing the list: whoever asked through the queue could never be told what became of it.
    func withdrawQueued() {
        let theirs = Set(state.requests.map(\.change)).filter { state.batch($0)?.local != true }
        guard !theirs.isEmpty else { return }
        for change in theirs { _ = withdraw(change) }
        commit()
    }

    /// The agent takes its requests back: they leave the owner's list.
    private func withdraw(_ change: String) -> Bool {
        guard var b = state.batch(change), b.waiting else { return false }
        for i in b.results.indices where b.results[i].status == .waiting { b.results[i].status = .cancelled }
        state.requests.removeAll { $0.change == change }
        state.put(b)
        return true
    }

    /// The owner decided. `applied`: how many items it was done to (0 with `declined` = not at all).
    func resolve(_ request: AgentRequest, applied: Int, kept: Int = 0, declined: Bool = false, now: Date = Date()) {
        state.requests.removeAll { $0.id == request.id }
        if var b = state.batch(request.change), b.results.indices.contains(request.index) {
            b.results[request.index].applied = applied
            if declined { b.results[request.index].status = .declined }
            else {
                b.results[request.index].skip(kept, "Kept by the owner, or could not be removed safely.")
                b.results[request.index].settle()
            }
            b.generation = state.generation + 1
            state.put(b)
        }
        commit()
    }

    // MARK: Undo

    /// Takes back an applied batch (favourites, captions, names, albums, people). Whatever was changed again since
    /// stays as it is. Returns how many things were taken back; the batch counts as undone either way.
    @discardableResult
    func undo(_ id: String) async -> Int {
        guard var b = state.batch(id), b.canUndo else { return 0 }
        var n = 0
        var failed: [AgentOp] = []
        for op in b.undo {
            do {
                var scratch = AgentBatch(id: "undo", received: Date(), count: 1)
                n += try await run(op, in: &scratch).0.applied
            } catch { failed.append(op) }
        }
        b.undo = failed
        b.undone = failed.isEmpty ? true : nil
        b.generation = state.generation + 1
        state.put(b); commit()
        return n
    }

    // MARK: Bookkeeping by the sync

    func edit(_ change: (inout AgentState) -> Void) { change(&state); commit() }
}
