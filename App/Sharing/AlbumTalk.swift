import Foundation

/// Likes and comments of the albums shared through Drime. They are Drime's own comments, so people see and write them in Drime's app
/// and on its website too (`DrimeComments`). Kept on the device to show at once and offline.
@MainActor @Observable
final class AlbumTalk {
    static let shared = AlbumTalk()

    /// folder → photo → its comments, likes among them
    private var said: [Int64: [Int64: [TalkComment]]] = [:]
    /// being changed right now
    private(set) var busy = Set<Int64>()
    /// folder → photo → the newest activity read
    @ObservationIgnored private var seen: [Int64: [Int64: Int64]] = [:]
    @ObservationIgnored private var asked: [Int64: Date] = [:]
    /// Photo → when what is shown of it was asked for, or written. An answer to an earlier question is older.
    @ObservationIgnored private var settled: [Int64: Date] = [:]
    @ObservationIgnored private var running: [Int64: Task<Void, Never>] = [:]
    @ObservationIgnored private var account: Int64?
    private var api: DrimeAPI { DrimeAPI.shared }

    private struct Saved: Codable { var account: Int64; var said: [Int64: [Int64: [TalkComment]]]; var seen: [Int64: [Int64: Int64]] }
    /// It can be read from Drime again.
    private static var store: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drime", isDirectory: true).appendingPathComponent("album-talk.json")
    }

    private init() {
        guard let d = try? Data(contentsOf: Self.store), let s = try? JSONDecoder().decode(Saved.self, from: d) else { return }
        account = s.account; said = s.said; seen = s.seen
    }

    private func save() {
        guard let account, !SharedAlbums.shared.isSample, let d = try? JSONEncoder().encode(Saved(account: account, said: said, seen: seen)) else { return }
        try? FileManager.default.createDirectory(at: Self.store.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: Self.store, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func forget() {
        for t in running.values { t.cancel() }
        running = [:]; said = [:]; seen = [:]; asked = [:]; settled = [:]; busy = []; account = nil
        try? FileManager.default.removeItem(at: Self.store)
    }

    static var me: Int64? { SharedAlbums.shared.isSample ? 1 : DrimeAccountStore.account?.id }

    // MARK: What the screens ask

    private func all(_ entry: Int64, _ folder: Int64) -> [TalkComment] {
        (said[folder]?[entry] ?? []).filter { !AlbumGuard.shared.hides($0) }
    }
    func comments(_ entry: Int64, in folder: Int64) -> [TalkComment] { all(entry, folder).filter { !$0.isLike } }
    func likes(_ entries: [Int64], in folder: Int64) -> Int { TalkRules.likes(entries.flatMap { all($0, folder) }).count }
    func liked(_ entries: [Int64], in folder: Int64) -> Bool {
        guard let me = Self.me else { return false }
        return entries.contains { all($0, folder).contains { $0.isLike && $0.user == me } }
    }
    /// Only of photos that are to be seen
    func updates(_ a: SharedAlbums.Album) -> [TalkRules.Update] { TalkRules.updates(a.rows.flatMap { all($0.file.id, a.folderID) }) }

    // MARK: Reading

    /// At most once a minute unless asked for
    func refresh(_ id: String, force: Bool = false) async {
        guard !SharedAlbums.shared.isSample, api.isConnected, let a = SharedAlbums.shared.album(id), let me = Self.me else { return }
        if account != me { forget(); account = me }
        if let t = running[a.folderID] { await t.value; return }
        guard force || Date().timeIntervalSince(asked[a.folderID] ?? .distantPast) > 60 else { return }
        let t = Task { await load(a) }
        running[a.folderID] = t
        await t.value
        if running[a.folderID] == t { running[a.folderID] = nil }
    }

    private func load(_ a: SharedAlbums.Album) async {
        let folder = a.folderID, api = self.api, rows = a.rows.map(\.file.id), begun = Date()
        let acts: [(id: Int64, entry: Int64)]?
        do { acts = try await api.commentActivity(in: folder) } catch {
            if error is URLError || Task.isCancelled { return }   // offline: what is known stays
            acts = nil                                            // a member may not be allowed to ask that
        }
        let wanted = TalkRules.wanted(rows: rows, said: acts, seen: seen[folder] ?? [:]), newest = acts.map(TalkRules.newest) ?? [:]
        var got: [Int64: [TalkComment]] = [:]
        for start in stride(from: 0, to: wanted.count, by: 4) {
            guard !Task.isCancelled else { return }
            await withTaskGroup(of: (Int64, [TalkComment]?).self) { group in
                for e in wanted[start..<min(start + 4, wanted.count)] { group.addTask { (e, try? await api.comments(of: e)) } }
                for await (e, l) in group { if let l { got[e] = l } }
            }
        }
        guard !Task.isCancelled, account != nil else { return }
        // photos that left the album take theirs along
        let there = Set(rows)
        var now = (said[folder] ?? [:]).filter { there.contains($0.key) }, read = (seen[folder] ?? [:]).filter { there.contains($0.key) }
        // (a comment that was sent while the others were still read is missing in the older answer)
        for (e, l) in got where !busy.contains(e) && !isSettled(e, since: begun) { now[e] = l; read[e] = newest[e]; settled[e] = begun }
        if now != said[folder] ?? [:] { said[folder] = now }
        seen[folder] = read; asked[folder] = Date()
        save()
    }

    /// One photo, when its comments are opened
    func reload(_ entry: Int64, in folder: Int64) async throws {
        guard !SharedAlbums.shared.isSample else { return }
        let begun = Date(), l = try await api.comments(of: entry)
        guard !isSettled(entry, since: begun) else { return }
        account = account ?? Self.me
        said[folder, default: [:]][entry] = l; settled[entry] = begun
        save()
    }
    private func isSettled(_ entry: Int64, since: Date) -> Bool { settled[entry].map { $0 > since } ?? false }

    // MARK: Writing

    /// Several photos shared together have one thumb: it goes to the first of them, so their owner is told once.
    func like(_ on: Bool, _ entries: [Int64], in folder: Int64) async throws {
        guard let first = entries.first, let me = Self.me, liked(entries, in: folder) != on, busy.isDisjoint(with: entries) else { return }
        busy.formUnion(entries)
        defer { busy.subtract(entries) }
        if on {
            // shown at once
            put(TalkComment.like, on: first, folder, me)
            try await change([first], folder) { try await self.api.addComment(TalkComment.like, to: first) }
        } else {
            var gone: [Int64] = [], touched: [Int64] = []
            for e in entries {
                let mine = (said[folder]?[e] ?? []).filter { $0.isLike && $0.user == me }.map(\.id)
                guard !mine.isEmpty else { continue }
                gone += mine; touched.append(e)
                said[folder]?[e]?.removeAll { mine.contains($0.id) }
            }
            try await change(touched, folder) { for id in gone where id > 0 { try await self.api.deleteComment(id) } }
        }
    }

    func write(_ text: String, on entry: Int64, in folder: Int64) async throws {
        let t = TalkComment.clean(text)
        guard !t.isEmpty, let me = Self.me else { return }
        guard !SharedAlbums.shared.isSample else { put(t, on: entry, folder, me); save(); return }
        busy.insert(entry)
        defer { busy.remove(entry) }
        try await api.addComment(t, to: entry)
        // it is in Drime: if only reading it back fails, it is shown as written
        do { try await reload(entry, in: folder) } catch { put(t, on: entry, folder, me); settled[entry] = Date(); save() }
    }

    func delete(_ c: TalkComment, in folder: Int64) async throws {
        busy.insert(c.entry)
        defer { busy.remove(c.entry) }
        said[folder]?[c.entry]?.removeAll { $0.id == c.id }
        try await change([c.entry], folder) { if c.id > 0 { try await self.api.deleteComment(c.id) } }
    }

    private func put(_ text: String, on entry: Int64, _ folder: Int64, _ me: Int64) {
        let name = DrimeAccountStore.account.map { $0.displayName ?? $0.email } ?? "You"
        // (a number of its own until Drime's is read)
        let id = -Int64(Date().timeIntervalSince1970 * 1000)
        said[folder, default: [:]][entry, default: []].append(TalkComment(id: id, entry: entry, user: me, name: name, text: text, at: Date()))
    }

    /// Whether it worked or not, afterwards it shows what Drime has.
    private func change(_ entries: [Int64], _ folder: Int64, _ work: () async throws -> Void) async throws {
        guard !SharedAlbums.shared.isSample else { return }
        let before = said[folder]
        do { try await work() } catch {
            for e in entries { do { try await reload(e, in: folder) } catch { said[folder]?[e] = before?[e] } }
            throw error
        }
        for e in entries { try? await reload(e, in: folder) }
    }

    #if DEBUG && targetEnvironment(simulator)
    func sample(folder: Int64, _ l: [TalkComment]) { said[folder] = Dictionary(grouping: l, by: \.entry) }
    #endif
}
