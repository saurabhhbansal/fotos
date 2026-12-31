import Foundation
import Photos

/// An album made in Fotos for Android. It lives in the shared file only, not in Photos: it can hold photos that are not on this iPhone.
struct NotesAlbum: Equatable, Sendable {
    let id: String
    let title: String
    let created: Date?
    let newestFirst: Bool
    let cover: String?
    let excluded: Bool
    /// item IDs, oldest first
    let members: [String]
}

/// Favorites, captions and albums of Fotos for Android (`LibraryNotes`, docs/devices-format.md, section 7), and this iPhone's favorites and
/// captions for it. Without an Android phone there is no such file in Drime: then nothing is made and nothing is sent.
///
/// Favorites and captions stay where they are (Photos, `ItemExtra`). `agreed` is what both sides had when they last met: whoever moved away
/// from it changed something (`PhotoWords`). Hidden photos are left out until they are shown again.
@MainActor
final class AndroidNotes {
    static let shared = AndroidNotes()
    nonisolated static let prefix = "notesalbum-"
    nonisolated static func owns(_ album: String) -> Bool { album.hasPrefix(prefix) }

    /// `Application Support/Drime/android-notes.json`
    private struct Kept: Codable, Sendable {
        var notes: LibraryNotes.Node
        var agreed: [String: Agreed]?
        /// Put into an album before they were in Drime (album → item IDs): it knows photos by their files there
        var waiting: [String: Set<String>]?
    }
    struct Agreed: Codable, Equatable, Sendable {
        /// The items it was about. If one of them is gone, nobody changed anything: they meet anew.
        var items: [String]
        var words: PhotoWords
    }
    private var notes = LibraryNotes()
    private var agreed: [String: Agreed] = [:]
    private var waiting: [String: Set<String>] = [:]

    private(set) var albums: [NotesAlbum] = []
    private var map = FileMap()

    private init() {}

    // MARK: Kept on the iPhone

    nonisolated private static let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Drime/android-notes.json")
    private var loaded = false
    private var loading: Task<Bool, Never>?
    private var saving: Task<Void, Never>?
    /// Counts sign-outs: an answer for the account before must not come in any more
    private var epoch = 0

    /// false: there is a file, but iOS doesn't hand it out now (before the first unlock). Then nothing is changed, or it would be lost.
    private func load() async -> Bool {
        if loaded { return true }
        if let loading { return await loading.value }
        let t = Task { () -> Bool in
            let at = epoch
            let (kept, ok) = await Task.detached(priority: .utility) { () -> (Kept?, Bool) in
                guard FileManager.default.fileExists(atPath: Self.file.path) else { return (nil, true) }
                guard let d = try? Data(contentsOf: Self.file) else { return (nil, false) }
                if let k = try? JSONDecoder().decode(Kept.self, from: d) { return (k, true) }
                try? FileManager.default.moveItem(at: Self.file, to: Self.file.deletingPathExtension().appendingPathExtension("\(Int(Date().timeIntervalSince1970)).bad"))
                return (nil, true)
            }.value
            guard ok, at == epoch else { return false }
            if let kept, let n = LibraryNotes(tree: kept.notes) {
                notes = n; agreed = kept.agreed ?? [:]; waiting = kept.waiting ?? [:]
            }
            loaded = true
            return true
        }
        loading = t
        let ok = await t.value
        loading = nil
        return ok
    }

    private func save() {
        guard loaded else { return }
        let notes = self.notes, agreed = self.agreed, waiting = self.waiting, before = saving
        saving = Task.detached(priority: .utility) {
            await before?.value
            guard let all = try? JSONEncoder().encode(Kept(notes: notes.tree, agreed: agreed, waiting: waiting)) else { return }
            try? all.write(to: Self.file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /// Disconnect: it belongs to the account. What the photos say stays with them.
    func forget() {
        epoch += 1
        pending?.cancel(); looking?.cancel()
        notes = LibraryNotes(); agreed = [:]; waiting = [:]; albums = []; map = FileMap()
        loaded = true; lastRead = .distantPast
        takeExcluded()
        let before = saving
        saving = Task.detached { await before?.value; try? FileManager.default.removeItem(at: Self.file) }
        AlbumActions.changed()
    }

    // MARK: When

    private var running: Task<Void, Never>?
    private var pending: Task<Void, Never>?
    private var looking: Task<Void, Never>?
    private var lastRead = Date.distantPast

    /// The app is in front again: what was changed on the other phone (at most every ten minutes)
    func refresh() {
        guard DrimeAPI.shared.isConnected, Date().timeIntervalSince(lastRead) > 600 else { return }
        Task { await sync() }
    }

    /// Reads the file, takes over what is news here, and writes it if this iPhone has news for the others.
    func sync() async {
        while let r = running { await r.value }
        let t = Task { await exchange(); running = nil }
        running = t
        await t.value
    }

    /// Changed on this iPhone: sent soon, several changes at once. Not possible now: with the next listing or return to the app.
    private func syncSoon() {
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await sync()
        }
    }

    /// The library was read anew, or a caption written: which photos the albums have, and whether a favorite or caption is news for the others.
    /// (What is news here is only taken over in `sync`: nothing may go round in circles.)
    func libraryChanged() {
        looking?.cancel()
        looking = Task {
            guard await load(), !notes.isEmpty else { return }
            await resolve()
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, running == nil, PhotoIndex.shared.ready, DrimeAPI.shared.isConnected else { return }
            let found = await meet()
            guard !Task.isCancelled else { return }
            if found.contains(where: { $0.tells }) || joins(found) { syncSoon() }
        }
    }

    private struct Copy { let id: Int64; let notes: LibraryNotes }

    private func exchange() async {
        guard DrimeAPI.shared.isConnected, await load() else { return }
        let api = DrimeAPI.shared, at = epoch
        do {
            guard let root = try await DrimeLayout.shared.findRoot() else { return }
            let files = try await api.children(of: root).filter { !$0.isFolder && LibraryNotes.matches($0.name) }
                .sorted { ($0.clientLastModified ?? 0, $0.id) > ($1.clientLastModified ?? 0, $1.id) }
            guard at == epoch else { return }
            lastRead = Date()
            guard !files.isEmpty else { return }   // no Android phone
            var copies: [Copy] = []
            for f in files.prefix(20) {
                var d: Data?
                do { d = try await api.data(f.hash) } catch DrimeError.http(404, _) {}   // listed, but its content is gone
                if let data = d, let n = await Task.detached(operation: { LibraryNotes.read(data) }).value { copies.append(Copy(id: f.id, notes: n)) }
            }
            guard at == epoch else { return }
            var news = false
            for c in copies { if notes.add(c.notes) { news = true } }
            if news { save(); takeExcluded() }
            await resolve()
            try await agree()
            guard at == epoch, !notes.isEmpty, notes.writable, copies.allSatisfy(\.notes.writable) else { return }
            var there = copies.first?.notes ?? LibraryNotes()
            if copies.count != 1 || there.add(notes) { try await write(in: root, replacing: copies.map(\.id)) }
        } catch { Log.note("notes of Android: not synced – \(error.localizedDescription)") }
    }

    /// Uploads the file anew. The copies it was made from go to the Drime trash only once Drime proves it holds the new one, never one that
    /// could not be read or was written meanwhile.
    private func write(in root: DrimeEntry, replacing old: [Int64]) async throws {
        let dir = FileManager.default.temporaryDirectory, id = UUID().uuidString
        let file = dir.appendingPathComponent("notes-\(id).json"), body = dir.appendingPathComponent("notes-body-\(id)")
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: body) }
        try notes.data().write(to: file, options: .atomic)
        let (sha, size) = try BackupEngine.sha256(of: file), api = DrimeAPI.shared
        let u = DrimeAPI.Upload(file: file, name: LibraryNotes.name, size: size, mime: "application/json", parentID: root.id, sha256: sha,
                                lastModified: Int64(Date().timeIntervalSince1970 * 1000), workspace: root.workspaceId ?? 0)
        var r = try api.directUploadRequest(u, body: body)
        r.httpBody = try Data(contentsOf: body)
        let (d, resp) = try await api.send(r, retries: 1)
        let entry = try DrimeAPI.uploadResult(d, resp)
        guard try await api.verify(entry.id, sha256: sha) else { throw DrimeError.integrity }
        // under another name older versions for Android don't find it: then they need the copies there were
        guard entry.name == LibraryNotes.name else { return }
        try? await api.trash(old.filter { $0 != entry.id })
    }

    // MARK: Which files are which photo

    struct FileMap: Sendable {
        var item: [Int64: String] = [:]
        var content: [String: String] = [:]
        /// What a file nobody claims holds (a second copy of a photo is not shown on its own)
        var sha: [Int64: String] = [:]
        subscript(_ e: Int64, _ known: String?) -> String? { item[e] ?? (sha[e] ?? known).flatMap { content[$0] } }
    }

    nonisolated private static func files(_ it: CatalogItem, _ records: [String: BackupRecord], _ cloud: [Int64: CloudItem]) -> LibraryNotes.Files? {
        let own: BackupRecord? = switch it.source { case .local(let l), .freed(let l): records[l]; case .cloud: nil }
        guard let main = own?.entryID ?? it.entryID, main > 0 else { return nil }
        var all = Set(it.copyEntries)
        for r in [own].compactMap({ $0 }) + it.twins.compactMap({ records[$0] }) { all.formUnion(r.entries) }
        all.remove(0)
        // (the file is this photo in another form: its content is not what the record knows of the original)
        return .init(main: main, all: all, sha: cloud[main]?.fileHash ?? (own?.alternateOnly == true ? nil : own?.sha256))
    }

    private func resolve() async {
        await PhotoIndex.shared.settled()
        let items = PhotoIndex.shared.items, records = Ledger.shared.records, cloud = Ledger.shared.cloud
        guard !notes.albums.isEmpty || !albums.isEmpty else { return }
        map = await Task.detached(priority: .utility) {
            var m = FileMap()
            for it in items.values {
                guard let f = Self.files(it, records, cloud) else { continue }
                // duplicates in Photos share a file: always the same one of them
                let id = it.asset.id
                for e in f.all { m.item[e] = m.item[e].map { min($0, id) } ?? id }
                if let h = f.sha { m.content[h] = m.content[h].map { min($0, id) } ?? id }
            }
            for (e, c) in cloud where m.item[e] == nil { if let h = c.fileHash { m.sha[e] = h.lowercased() } }
            return m
        }.value
        show()
    }

    /// The albums as the screens see them
    private func show() {
        let index = PhotoIndex.shared
        let new = notes.albums.map { a -> NotesAlbum in
            var ids = Set(a.photos.compactMap { map[$0, notes.content($0)] })
            ids.formUnion(waiting[a.id] ?? [])
            let found = ids.compactMap { index.item($0) }.filter { !$0.asset.isHidden }.sorted { ($0.taken, $0.asset.id) < ($1.taken, $1.asset.id) }
            let members = found.map(\.asset.id), cover = a.cover.flatMap { map[$0, notes.content($0)] }
            return NotesAlbum(id: Self.prefix + a.id, title: a.name.isEmpty ? "Untitled" : a.name, created: a.created, newestFirst: a.newestFirst,
                              cover: cover.flatMap { members.contains($0) ? $0 : nil } ?? members.last, excluded: a.excluded, members: members)
        }
        guard new != albums else { return }
        albums = new
        if new.contains(where: \.excluded) { PhotoIndex.shared.findLeftOut() }
        AlbumActions.changed()
    }

    /// "Exclude from All Photos" is noted with the album, for all devices.
    private func takeExcluded() {
        let on = Set(notes.albums.filter(\.excluded).map { Self.prefix + $0.id })
        for id in ExcludedAlbums.shared.ids where Self.owns(id) && !on.contains(id) { ExcludedAlbums.shared.set(id, false) }
        for id in on { ExcludedAlbums.shared.set(id, true) }
    }
    /// The photos of these albums that stay out of All Photos
    func members(of excluded: Set<String>) -> Set<String> {
        albums.reduce(into: []) { if excluded.contains($1.id) { $0.formUnion($1.members) } }
    }

    // MARK: Favorites and captions

    private struct Met: Sendable {
        let items: [String], files: LibraryNotes.Files
        let here: PhotoWords, there: PhotoWords, both: PhotoWords
        var tells: Bool { both != there }
        var takes: Bool { both != here }
    }

    /// Every photo of which one side says something the other doesn't, or that both agree about
    private func meet() async -> [Met] {
        await PhotoIndex.shared.settled()
        let items = PhotoIndex.shared.items, records = Ledger.shared.records, cloud = Ledger.shared.cloud
        let captions = Ledger.shared.extras.compactMapValues(\.caption), notes = self.notes, agreed = self.agreed, waiting = Set(self.waiting.values.joined())
        return await Task.detached(priority: .utility) {
            let same = notes.byContent()
            // duplicates in Photos share a file: what one of them says, the photo says
            var groups: [Int64: (files: LibraryNotes.Files, items: [CatalogItem])] = [:]
            for it in items.values {
                guard let f = Self.files(it, records, cloud) else { continue }
                if var g = groups[f.main] { g.files.all.formUnion(f.all); g.items.append(it); groups[f.main] = g } else { groups[f.main] = (f, [it]) }
            }
            var out: [Met] = []
            for (main, g) in groups where !g.items.contains(where: \.asset.isHidden) {
                let ids = g.items.map(\.asset.id).sorted()
                let here = PhotoWords(favorite: g.items.contains(where: \.asset.isFavorite), caption: ids.lazy.compactMap { captions[$0] }.first { !$0.isEmpty })
                let there = PhotoWords(favorite: notes.said("favorite", g.files, same)?.value == .bool(true), caption: notes.said("description", g.files, same)?.value.string)
                let last = agreed["\(main)"].flatMap { a in a.items.allSatisfy { ids.contains($0) } ? a.words : nil }
                if here.isPlain, there.isPlain, agreed["\(main)"] == nil, !ids.contains(where: { waiting.contains($0) }) { continue }
                out.append(Met(items: ids, files: g.files, here: here, there: there, both: .agree(here: here, there: there, base: last ?? PhotoWords())))
            }
            return out
        }.value
    }

    private func joins(_ found: [Met]) -> Bool {
        let ready = Set(found.flatMap(\.items))
        return waiting.values.contains { !$0.isDisjoint(with: ready) }
    }

    /// Both sides say the same afterwards: first what is new here goes into the notes, then what is new there to the photos.
    private func agree() async throws {
        let at = epoch, found = await meet()
        guard at == epoch, !found.isEmpty else { return }
        let now = Date().timeIntervalSince1970, same = notes.byContent()
        var told = 0
        for m in found where m.tells {
            if m.both.favorite != m.there.favorite { notes.say("favorite", .bool(m.both.favorite), m.files, same, now: now) }
            if m.both.caption != m.there.caption { notes.say("description", m.both.caption.map { .string($0) } ?? .null, m.files, same, now: now) }
            told += 1
        }
        for m in found where !m.takes { settle(m) }
        // photos that have come to Drime since they were put into an album
        if !waiting.isEmpty {
            let entry = Dictionary(found.flatMap { m in m.items.map { ($0, m.files.main) } }, uniquingKeysWith: { a, _ in a })
            for (album, ids) in waiting {
                let ready = ids.filter { entry[$0] != nil }
                guard !ready.isEmpty else { continue }
                notes.set(album: album, ready.compactMap { entry[$0] }, inside: true, now: now)
                waiting[album] = ids.count == ready.count ? nil : ids.subtracting(ready)
            }
        }
        save()

        let takes = found.filter(\.takes)
        if !takes.isEmpty {
            for value in [true, false] {
                let ids = takes.filter { $0.both.favorite == value && $0.here.favorite != value }.flatMap(\.items)
                for start in stride(from: 0, to: ids.count, by: 500) {
                    try await Actions.update(Array(ids[start..<min(ids.count, start + 500)]), ["isFavorite": value])
                    guard at == epoch else { return }
                }
            }
            let written = takes.filter { $0.both.caption != $0.here.caption }.flatMap { m in m.items.map { (asset: $0, text: m.both.caption) } }
            Ledger.shared.together { for w in written { Ledger.shared.updateExtra(w.asset) { $0.caption = w.text } } }
            await PhotosCaptions.write(written)
            PhotoIndex.shared.rebuild()
            await PhotoIndex.shared.settled()
            guard at == epoch else { return }
            // only what the photos really say now: else it would look as if somebody had changed it back here
            for m in takes {
                let fav = m.items.contains { PhotoIndex.shared.item($0)?.asset.isFavorite == true }
                if fav == m.both.favorite { settle(m) }
            }
            save()
        }
        if told > 0 || !takes.isEmpty { Log.note("notes of Android: \(takes.count) photos changed here, \(told) told") }
    }
    private func settle(_ m: Met) {
        agreed["\(m.files.main)"] = m.both.isPlain ? nil : Agreed(items: m.items, words: m.both)
    }

    // MARK: Albums

    func album(_ id: String) -> NotesAlbum? { albums.first { $0.id == id } }
    func albums(containing item: String) -> [NotesAlbum] { albums.filter { $0.members.contains(item) } }

    /// In the server's album shape, like the albums of Photos
    func json(_ a: NotesAlbum) -> [String: Any] {
        let index = PhotoIndex.shared
        let members = a.members.compactMap { index.item($0) }.filter { !$0.asset.isHidden }
        var d: [String: Any] = ["id": a.id, "albumName": a.title, "assetCount": members.count, "shared": false, "order": a.newestFirst ? "desc" : "asc"]
        if let cover = members.first(where: { $0.asset.id == a.cover }) ?? members.last {
            ImageCache.shared.setHash(cover.asset.id, cover.token, video: cover.asset.isVideo)
            d["albumThumbnailAssetId"] = cover.asset.id
        }
        let f = LocalServer.utc
        if let c = a.created ?? members.first?.taken { d["createdAt"] = f.string(from: c) + ".000Z" }
        if let e = members.last?.taken { d["endDate"] = f.string(from: e) + ".000Z"; d["updatedAt"] = f.string(from: e) + ".000Z" }
        return d
    }

    private func change(_ id: String, _ work: (_ key: String, _ now: Double) -> Void) throws {
        guard loaded, notes.writable, album(id) != nil else { throw LocalServer.Failure.notFound }
        work(String(id.dropFirst(Self.prefix.count)), Date().timeIntervalSince1970)
        save(); show(); syncSoon()
    }
    func rename(_ id: String, to name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        try change(id) { notes.set(album: $0, "name", .string(name), now: $1) }
    }
    func setOrder(_ id: String, _ order: String) throws { try change(id) { notes.set(album: $0, "order", .string(order), now: $1) } }
    func setCover(_ id: String, _ item: String) throws {
        guard let e = entry(item) else { throw LocalServer.Failure.notFound }
        try change(id) { notes.set(album: $0, "cover", .int(e), now: $1) }
    }
    func exclude(_ id: String, _ on: Bool) {
        // (told by another device: the notes say so already)
        guard let a = notes.albums.first(where: { Self.prefix + $0.id == id }), a.excluded != on else { return }
        try? change(id) { notes.set(album: $0, "excluded", .bool(on), now: $1) }
    }
    /// The album only, on all devices. The photos stay.
    func delete(_ id: String) throws {
        try change(id) { notes.set(album: $0, "deleted", .bool(true), now: $1); waiting[$0] = nil }
        ExcludedAlbums.shared.set(id, false)
    }
    /// Those that are not in Drime yet are in the album here at once, and on the other devices after their backup.
    func add(_ items: [String], to id: String) throws {
        let inside = Set(album(id)?.members ?? [])
        let new = items.filter { !inside.contains($0) && PhotoIndex.shared.item($0) != nil }
        guard !new.isEmpty else { return }
        let entries = new.map { ($0, entry($0)) }
        try change(id) { key, now in
            notes.set(album: key, entries.compactMap(\.1), inside: true, now: now)
            for (i, e) in entries { if let e { map.item[e] = i } else { waiting[key, default: []].insert(i) } }
        }
    }
    func remove(_ items: [String], from id: String) throws {
        let gone = Set(items)
        try change(id) { key, now in
            let entries = notes.albums.first { $0.id == key }?.photos.filter { map[$0, notes.content($0)].map { gone.contains($0) } ?? false } ?? []
            notes.set(album: key, entries, inside: false, now: now)
            if let w = waiting[key]?.subtracting(gone) { waiting[key] = w.isEmpty ? nil : w }
        }
    }
    /// A duplicate, or the one of several that stays, gets the albums of the others.
    func passOn(from others: [String], to item: String) {
        for a in albums where !a.members.contains(item) && others.contains(where: { a.members.contains($0) }) { try? add([item], to: a.id) }
    }

    private func entry(_ item: String) -> Int64? {
        PhotoIndex.shared.item(item).flatMap { Self.files($0, Ledger.shared.records, Ledger.shared.cloud)?.main }
    }
}
