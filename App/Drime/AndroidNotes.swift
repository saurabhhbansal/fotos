import Foundation
import Photos
import UIKit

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
        /// Albums of Photos (localIdentifier) and their entries in the file
        var links: [String: AlbumLink]?
        /// The file was seen in Drime
        var seen: Bool?
    }
    struct Agreed: Codable, Equatable, Sendable {
        /// The items it was about. If one of them is gone, nobody changed anything: they meet anew.
        var items: [String]
        var words: PhotoWords
    }
    private var notes = LibraryNotes()
    private var agreed: [String: Agreed] = [:]
    private var waiting: [String: Set<String>] = [:]
    private var links: [String: AlbumLink] = [:]
    private var seen = false
    /// Counts changes of `notes`, for work on them off the main thread
    private var edits = 0

    private(set) var albums: [NotesAlbum] = []
    private var map = FileMap()
    /// Albums of Photos that Android shows as well (localIdentifier) → what is in them but not in Photos, because it is only in Drime
    private(set) var extras: [String: Set<String>] = [:]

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
                notes = n; agreed = kept.agreed ?? [:]; waiting = kept.waiting ?? [:]; links = kept.links ?? [:]
                seen = kept.seen ?? !n.isEmpty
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
        let notes = self.notes, agreed = self.agreed, waiting = self.waiting, links = self.links, seen = self.seen, before = saving
        saving = Task.detached(priority: .utility) {
            await before?.value
            guard let all = try? JSONEncoder().encode(Kept(notes: notes.tree, agreed: agreed, waiting: waiting, links: links, seen: seen)) else { return }
            try? all.write(to: Self.file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /// Disconnect: it belongs to the account. What the photos say stays with them.
    func forget() {
        epoch += 1
        pending?.cancel(); looking?.cancel()
        notes = LibraryNotes(); agreed = [:]; waiting = [:]; albums = []; map = FileMap(); links = [:]; extras = [:]; seen = false; edits += 1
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
            guard await load(), seen else { return }
            await resolve()
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, running == nil, PhotoIndex.shared.ready, DrimeAPI.shared.isConnected else { return }
            let found = await meet()
            guard !Task.isCancelled else { return }
            if found.contains(where: { $0.tells }) || joins(found) { return syncSoon() }
            let plan = await compare()
            if !Task.isCancelled, plan.news { syncSoon() }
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
            let theirs = copies.map(\.notes), mine = notes, edit = edits
            var (all, news) = await Task.detached(priority: .utility) { () -> (LibraryNotes, Bool) in
                var n = mine, news = false
                for c in theirs { if n.add(c) { news = true } }
                return (n, news)
            }.value
            guard at == epoch else { return }
            if news {
                if edits != edit { all.add(notes) }   // changed here meanwhile
                notes = all; edits += 1
            }
            if news || !seen { seen = true; save(); takeExcluded() }
            await resolve()
            guard at == epoch, notes.writable, theirs.allSatisfy(\.writable) else { return }
            try await agree()
            guard at == epoch else { return }
            try await agreeAlbums()
            guard at == epoch, !notes.isEmpty else { return }
            let now = notes
            let differs = await Task.detached(priority: .utility) { var there = theirs.first ?? LibraryNotes(); return there.add(now) }.value
            guard at == epoch else { return }
            if copies.count != 1 || differs { try await write(in: root, replacing: copies.map(\.id)) }
        } catch { Log.note("notes of Android: not synced – \(error.localizedDescription)") }
    }

    /// Uploads the file anew. The copies it was made from go to the Drime trash only once Drime proves it holds the new one, never one that
    /// could not be read or was written meanwhile.
    private func write(in root: DrimeEntry, replacing old: [Int64]) async throws {
        let dir = FileManager.default.temporaryDirectory, id = UUID().uuidString
        let file = dir.appendingPathComponent("notes-\(id).json"), body = dir.appendingPathComponent("notes-body-\(id)")
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: body) }
        let now = notes, at = epoch, api = DrimeAPI.shared, session = api.accountSession
        try await Task.detached(priority: .utility) { try now.data().write(to: file, options: .atomic) }.value
        guard at == epoch, api.accountSession == session else { return }
        let (sha, size) = try BackupEngine.sha256(of: file)
        let u = DrimeAPI.Upload(file: file, name: LibraryNotes.name, size: size, mime: "application/json", parentID: root.id, sha256: sha,
                                lastModified: Int64(Date().timeIntervalSince1970 * 1000), workspace: root.workspaceId ?? 0)
        let entry: DrimeEntry
        if size >= DrimeAPI.multipartCutoff {
            entry = try await api.multipartUpload(u) { _ in }
        } else {
            let r = try api.directUploadRequest(u, body: body)
            let (d, resp) = try await api.upload(r, body: body, on: api.session)
            entry = try DrimeAPI.uploadResult(d, resp)
        }
        guard at == epoch, api.accountSession == session else { return }
        guard try await api.verify(entry.id, sha256: sha) else { throw DrimeError.integrity }
        guard at == epoch, api.accountSession == session else { return }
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
        guard seen else { return }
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
        let all = notes.albums, linked = Dictionary(links.compactMap { l, k in k.id.map { ($0, l) } }, uniquingKeysWith: { a, _ in a })
        var more: [String: Set<String>] = [:]
        for a in all { if let l = linked[a.id] { more[l] = Set(a.photos.compactMap { map[$0, notes.content($0)] }).filter { index.item($0)?.isLocal == false } } }
        let new = all.filter { linked[$0.id] == nil }.map { a -> NotesAlbum in
            var ids = Set(a.photos.compactMap { map[$0, notes.content($0)] })
            ids.formUnion(waiting[a.id] ?? [])
            let found = ids.compactMap { index.item($0) }.filter { !$0.asset.isHidden }.sorted { ($0.taken, $0.asset.id) < ($1.taken, $1.asset.id) }
            let members = found.map(\.asset.id), cover = a.cover.flatMap { map[$0, notes.content($0)] }
            return NotesAlbum(id: Self.prefix + a.id, title: a.name.isEmpty ? "Untitled" : a.name, created: a.created, newestFirst: a.newestFirst,
                              cover: cover.flatMap { members.contains($0) ? $0 : nil } ?? members.last, excluded: a.excluded, members: members)
        }
        guard new != albums || more != extras else { return }
        albums = new; extras = more
        if new.contains(where: \.excluded) || more.keys.contains(where: { ExcludedAlbums.shared.ids.contains(Albums.id(forLocal: $0)) }) { PhotoIndex.shared.findLeftOut() }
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
        guard !excluded.isEmpty else { return [] }
        let more = extras.reduce(into: Set<String>()) { if excluded.contains(Albums.id(forLocal: $1.key)) { $0.formUnion($1.value) } }
        return albums.reduce(into: more) { if excluded.contains($1.id) { $0.formUnion($1.members) } }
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
        edits += 1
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
        edits += 1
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

    // MARK: Albums of Apple's Photos

    private struct InPhotos: Sendable { let lid: String, title: String, start: Date?, items: Set<String> }
    /// What `agreeAlbums` would do
    private struct Plan: Sendable {
        var full = false
        /// Not linked yet: to which entry (nil: a new one)
        var new: [(album: InPhotos, id: String?)] = []
        var linked: [(album: InPhotos, id: String, moves: AlbumLink.Moves, both: Set<String>, tellName: Bool, takeName: String?)] = []
        /// Deleted here, deleted on another device, and links to a photo library that is not here any more
        var goneHere: Set<String> = [], goneThere: Set<String> = [], lost: Set<String> = []
        /// Something to tell the others
        var news: Bool { !new.isEmpty || !goneHere.isEmpty || linked.contains { $0.moves.tells || $0.tellName } }
    }

    /// The albums in Photos beside those in the file. Several items can be one photo there (`FileMap`): the first stands for all of them.
    private func compare() async -> Plan {
        // with some photos only, nobody can tell what is missing
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized, PhotoIndex.shared.ready, notes.writable else { return Plan() }
        let items = PhotoIndex.shared.items, byLocal = PhotoIndex.shared.byLocal, records = Ledger.shared.records, cloud = Ledger.shared.cloud
        let map = self.map, links = self.links, notes = self.notes
        return await Task.detached(priority: .utility) {
            var plan = Plan(); plan.full = true
            var stands: [String: String] = [:], known = Set<String>()
            for it in items.values {
                guard let f = Self.files(it, records, cloud), let s = map.item[f.main] else { continue }
                stands[it.asset.id] = s
            }
            for it in items.values { if it.asset.isHidden { continue }; if case .cloud = it.source { continue }; if let s = stands[it.asset.id] { known.insert(s) } }
            for it in items.values where it.asset.isHidden { if let s = stands[it.asset.id] { known.remove(s) } }
            var freed: [String: Set<String>] = [:]
            for r in records.values where r.freed { for a in r.snapshot?.albums ?? [] { if let s = stands[r.assetID] { freed[a, default: []].insert(s) } } }

            var there: [InPhotos] = []
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil).enumerateObjects { c, _, _ in
                var ids = freed[c.localIdentifier] ?? []
                PHAsset.fetchAssets(in: c, options: PhotoIndex.fetchOptions(hidden: false)).enumerateObjects { a, _, _ in
                    if let s = byLocal[a.localIdentifier].flatMap({ stands[$0] }) { ids.insert(s) }
                }
                there.append(InPhotos(lid: c.localIdentifier, title: c.localizedTitle ?? "", start: c.startDate, items: ids.intersection(known)))
            }
            let present = Set(there.map(\.lid)), ours = Set(links.filter { $0.value.id != nil }.keys)
            plan.goneHere = AlbumLink.deleted(ours, there: present)
            plan.lost = Set(links.keys).subtracting(present).subtracting(plan.goneHere)

            let noted = Dictionary(notes.albums.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var taken = Set(links.filter { present.contains($0.key) }.compactMap(\.value.id))
            for p in there.sorted(by: { $0.lid < $1.lid }) {
                if let l = links[p.lid] {
                    guard let id = l.id else { continue }
                    guard let a = noted[id] else { plan.goneThere.insert(p.lid); continue }
                    let theirs = Set(a.photos.compactMap { map[$0, notes.content($0)] })
                    let m = AlbumLink.moves(here: p.items, there: theirs, base: l.items, known: known)
                    let both = p.items.union(m.add).subtracting(m.remove)
                    let tell = p.title != l.name && p.title != a.name && !p.title.isEmpty
                    plan.linked.append((p, id, m, both, tell, !tell && a.name != p.title && !a.name.isEmpty ? a.name : nil))
                } else if !p.title.isEmpty {
                    // after a reinstall, or on a second iPhone: the entry this album has already
                    let id = noted.values.filter { $0.apple && $0.name == p.title && !taken.contains($0.id) }.map(\.id).min()
                    guard id != nil || !p.items.isEmpty else { continue }
                    if let id { taken.insert(id) }
                    plan.new.append((p, id))
                }
            }
            return plan
        }.value
    }

    private func agreeAlbums() async throws {
        let at = epoch
        var plan = await compare()
        guard at == epoch, plan.full else { return }
        let now = Date().timeIntervalSince1970
        func main(_ ids: Set<String>) -> [Int64] { ids.compactMap(entry) }
        if plan.news || !plan.lost.isEmpty { edits += 1 }
        for l in plan.goneHere { if let id = links[l]?.id { notes.set(album: id, "deleted", .bool(true), now: now) }; links[l] = nil }
        for l in plan.lost { links[l] = nil }
        if !plan.new.isEmpty {
            for (p, known) in plan.new {
                let id = known ?? UUID().uuidString.lowercased()
                if known == nil { notes.make(album: id, name: p.title, created: p.start ?? Date(), now: now) }
                links[p.lid] = AlbumLink(id: id, name: p.title)
            }
            Log.note("notes of Android: \(plan.new.count) albums of Photos are new")
            plan = await compare()   // now with their entries
            guard at == epoch else { return }
        }
        for x in plan.linked {
            if x.tellName { notes.set(album: x.id, "name", .string(x.album.title), now: now) }
            if x.moves.tells {
                notes.set(album: x.id, main(x.moves.tellAdded), inside: true, now: now)
                let out = x.moves.tellRemoved
                if !out.isEmpty {
                    notes.set(album: x.id, notes.albums.first { $0.id == x.id }?.photos.filter { map[$0, notes.content($0)].map { out.contains($0) } ?? false } ?? [], inside: false, now: now)
                }
            }
            if !x.moves.takes, x.takeName == nil { links[x.album.lid] = AlbumLink(id: x.id, name: x.album.title, items: x.both) }
        }
        save(); show()

        for x in plan.linked where x.moves.takes || x.takeName != nil {
            guard let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [x.album.lid], options: nil).firstObject else { continue }
            do {
                let a = PhotoAlbum(id: Albums.id(c), title: x.album.title, collection: c, count: 0)
                if let n = x.takeName { try await Albums.rename(a, to: n) }
                if !x.moves.add.isEmpty { try await Albums.add(Array(x.moves.add), to: a); try await Albums.addFreed(Array(x.moves.add), to: c) }
                if !x.moves.remove.isEmpty {
                    let all = copies(of: x.moves.remove)
                    try await Albums.remove(all, from: a); try await Albums.removeCopies(all, from: c)
                }
                guard at == epoch else { return }
                links[x.album.lid] = AlbumLink(id: x.id, name: x.takeName ?? x.album.title, items: x.both)
            } catch { Log.note("notes of Android: an album in Photos was not changed – \(error.localizedDescription)") }
        }
        if plan.linked.contains(where: { $0.moves.takes || $0.takeName != nil }) { save(); AlbumActions.changed() }
        await deleteHere(plan.goneThere)
    }

    /// The items that share a file with one of these
    private func copies(of items: Set<String>) -> [String] {
        let records = Ledger.shared.records, cloud = Ledger.shared.cloud
        return PhotoIndex.shared.items.values.filter { it in Self.files(it, records, cloud).flatMap { map.item[$0.main] }.map { items.contains($0) } ?? false }.map(\.asset.id)
    }

    /// Deleted on another device: iOS asks before an app deletes an album. After a no it stays, on this iPhone only.
    private func deleteHere(_ lids: Set<String>) async {
        guard !lids.isEmpty, UIApplication.shared.applicationState == .active else { return }
        let found = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: Array(lids), options: nil), at = epoch
        let done = (try? await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest.deleteAssetCollections(found) }) != nil
        guard at == epoch else { return }
        for l in lids { links[l] = done ? nil : AlbumLink(id: nil) }
        save(); show()
        if done { AlbumActions.changed() }
    }

    /// Deleted in this app
    func deleted(_ lid: String) {
        guard let id = links[lid]?.id else { return }
        edits += 1
        notes.set(album: id, "deleted", .bool(true), now: Date().timeIntervalSince1970)
        links[lid] = nil
        save(); show(); syncSoon()
    }
    /// Photos can't hold what is only in Drime: that part of an album is in the file alone.
    func addExtras(_ items: [String], to lid: String) {
        let new = items.filter { i in if case .cloud = PhotoIndex.shared.item(i)?.source { return true }; return false }
        changeExtras(new.compactMap(entry), lid, true)
    }
    func removeExtras(_ items: [String], from lid: String) {
        guard let id = links[lid]?.id, let has = extras[lid] else { return }
        let gone = has.intersection(items)
        changeExtras(notes.albums.first { $0.id == id }?.photos.filter { map[$0, notes.content($0)].map { gone.contains($0) } ?? false } ?? [], lid, false)
    }
    private func changeExtras(_ entries: some Collection<Int64>, _ lid: String, _ inside: Bool) {
        guard !entries.isEmpty, notes.writable, let id = links[lid]?.id else { return }
        edits += 1
        notes.set(album: id, entries, inside: inside, now: Date().timeIntervalSince1970)
        save(); show(); syncSoon()
    }

    private func entry(_ item: String) -> Int64? {
        PhotoIndex.shared.item(item).flatMap { Self.files($0, Ledger.shared.records, Ledger.shared.cloud)?.main }
    }
}
