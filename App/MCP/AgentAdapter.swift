import CryptoKit
import os
import Photos
import UIKit

/// Agents' changes on the real library. Hidden, deleted and shared-album items do not exist here.
@MainActor
final class AgentLibraryAdapter: AgentLibrary {
    /// Something was changed that the photo index has to pick up before the next snapshot
    private(set) var touched = false
    /// Favourites set since the index was built last
    private var favorites: [String: Bool] = [:]

    /// Brings the index up to date with what was changed here.
    func settle() async {
        guard touched else { return }
        touched = false
        PhotoIndex.shared.rebuild()
        await PhotoIndex.shared.settled()
        favorites = [:]
    }

    func exists(_ item: String) -> Bool {
        guard let it = PhotoIndex.shared.item(item) else { return false }
        return !it.asset.isHidden && Ledger.shared.extras[item]?.hidden != true
    }
    func isFavorite(_ item: String) -> Bool {
        favorites[item] ?? PhotoIndex.shared.item(item)?.asset.isFavorite ?? false
    }
    func caption(_ item: String) -> String { Ledger.shared.extras[item]?.caption ?? "" }
    func canJoinAlbum(_ item: String) -> Bool {
        if case .cloud = PhotoIndex.shared.item(item)?.source { return false }
        return true
    }

    private func collection(_ album: String) -> PHAssetCollection? { Albums.collections().first { Albums.id($0) == album } }
    private func ref(_ album: String) -> PhotoAlbum? {
        collection(album).map { PhotoAlbum(id: album, title: $0.localizedTitle ?? "", collection: $0, count: 0) }
    }
    func albumName(_ album: String) -> String? { collection(album).map { $0.localizedTitle ?? "" } }
    func albumMembers(_ album: String) -> Set<String> { ref(album).map { Set(Albums.members($0)) } ?? [] }
    func album(named: String) -> String? { Albums.collections().first { $0.localizedTitle == named }.map(Albums.id) }
    func personName(_ person: String) -> String? { FaceStore.shared.person(person).flatMap { $0.hidden ? nil : $0.name } }

    func setFavorite(_ items: [String], _ value: Bool) async throws {
        try await ImmichClient.shared.update(items, ["isFavorite": value])
        for i in items { favorites[i] = value; MediaSource.shared.forgetAsset(i) }
        touched = true
    }
    func setCaptions(_ captions: [String: String]) async throws {
        for (id, text) in captions { try await ImmichClient.shared.update([id], ["description": text]) }
    }

    private struct Gone: Error {}

    func createAlbum(_ name: String, _ items: [String]) async throws -> String {
        let made = try await ImmichClient.shared.createAlbum(name, items)
        if !items.isEmpty { try await addToAlbum(made.id, items) }   // freed items: their copy in Photos
        AlbumActions.changed()
        touched = true
        return made.id
    }
    func renameAlbum(_ album: String, _ name: String) async throws {
        guard let a = ref(album) else { throw Gone() }
        try await Albums.rename(a, to: name)
        AlbumActions.changed()
        touched = true
    }
    func addToAlbum(_ album: String, _ items: [String]) async throws {
        guard let a = ref(album) else { throw Gone() }
        let inside = Set(Albums.members(a))
        let new = items.filter { !inside.contains($0) }
        guard !new.isEmpty else { return }
        try await Albums.add(new, to: a)
        // Freed items: the compressed copy in Photos joins the album, and the membership is remembered with the backup.
        let lid = a.collection.localIdentifier
        let freed = new.compactMap { PhotoIndex.shared.item($0) }.filter { !$0.isLocal }
        let copies = freed.compactMap(\.standIn)
        if !copies.isEmpty {
            let list = PHAsset.fetchAssets(withLocalIdentifiers: copies, options: nil)
            try await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest(for: a.collection)?.addAssets(list) }
        }
        for it in freed {
            guard var r = Ledger.shared.record(asset: it.asset.id), r.freed, var s = r.snapshot, !s.albums.contains(lid) else { continue }
            s.albums.append(lid); r.snapshot = s
            Ledger.shared.save(r)
        }
        AlbumActions.changed()
        touched = true
    }
    func removeFromAlbum(_ album: String, _ items: [String]) async throws {
        guard let a = ref(album) else { throw Gone() }
        try await Albums.remove(items, from: a)
        let copies = items.compactMap { PhotoIndex.shared.item($0) }.filter { !$0.isLocal }.compactMap(\.standIn)
        if !copies.isEmpty {
            let list = PHAsset.fetchAssets(withLocalIdentifiers: copies, options: nil)
            try await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest(for: a.collection)?.removeAssets(list) }
        }
        AlbumActions.changed()
        touched = true
    }
    func setPersonName(_ person: String, _ name: String) async throws {
        try await ImmichClient.shared.updatePerson(person, ["name": name])
    }
    func deleteAlbum(_ album: String) async throws {
        guard ref(album) != nil else { throw Gone() }
        try await ImmichClient.shared.deleteAlbum(album)
        AlbumActions.changed()
        touched = true
    }

    // MARK: People

    /// How it was before each change of people (`Application Support/Drime/agent/people`), as long as the history goes back
    nonisolated private static let undoFolder: URL = {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Drime/agent/people", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    nonisolated private static func keep(_ u: PeopleEdits.Undo) -> String? {
        let id = UUID().uuidString
        guard let d = try? JSONEncoder().encode(u), (try? d.write(to: undoFolder.appendingPathComponent(id + ".json"), options: .atomic)) != nil else { return nil }
        let files = (try? FileManager.default.contentsOfDirectory(at: undoFolder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        if files.count > 1_000 {
            func date(_ f: URL) -> Date { (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
            for f in files.map({ (date($0), $0) }).sorted(by: { $0.0 < $1.0 }).prefix(files.count - 1_000) { try? FileManager.default.removeItem(at: f.1) }
        }
        return id
    }

    /// Everything about people was deleted: how they were before a change goes, too.
    nonisolated static func forgetPeople() {
        for f in (try? FileManager.default.contentsOfDirectory(at: undoFolder, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: f) }
    }

    private func edit(_ people: [String], _ work: @escaping @Sendable () -> PeopleEdits.Outcome) async -> AgentPeopleResult {
        let r = await Task.detached(priority: .userInitiated) { () -> AgentPeopleResult in
            let o = work()
            return AgentPeopleResult(applied: o.applied, already: o.already, refused: o.refused, undo: o.undo.flatMap(Self.keep))
        }.value
        if r.applied > 0 { changed(people) }
        return r
    }
    private func changed(_ people: [String]) {
        for p in people { PersonThumbs.forget(p); ImageCache.shared.bumpPerson(p) }
        VisionSync.exportSoon()
        AlbumActions.changed()   // Collections reads its people again
    }

    func addToPerson(_ person: String, _ items: [String], from: String?, new: String?) async throws -> AgentPeopleResult {
        let visible = Set(PhotoIndex.shared.items.values.lazy.filter { !$0.asset.isHidden }.map(\.asset.id))
        return await edit([person] + (from.map { [$0] } ?? [])) {
            let store = FaceStore.shared
            let listed = Set(store.shown(withHidden: true, visible: visible, from: AgentCatalogReader.personFrom).map(\.id))
            return PeopleEdits.add(items, to: person, from: from, new: new, listed: listed)
        }
    }
    func removeFromPerson(_ person: String, _ items: [String]) async throws -> AgentPeopleResult {
        await edit([person]) { PeopleEdits.remove(items, from: person) }
    }
    func mergePeople(_ others: [String], into person: String) async throws -> AgentPeopleResult {
        await edit([person]) { PeopleEdits.merge(others, into: person) }
    }
    func hidePerson(_ person: String) async throws -> AgentPeopleResult {
        await edit([]) { PeopleEdits.hide(person) }
    }
    func restorePeople(_ undo: String) async throws -> Int {
        guard UUID(uuidString: undo) != nil else { return 0 }
        let f = Self.undoFolder.appendingPathComponent(undo + ".json")
        guard let u = try? JSONDecoder().decode(PeopleEdits.Undo.self, from: Data(contentsOf: f)) else { return 0 }
        let n = await Task.detached(priority: .userInitiated) { PeopleEdits.restore(u) }.value
        try? FileManager.default.removeItem(at: f)
        changed(Array(Set(u.faces.flatMap { [$0.person, $0.now].compactMap { $0 } } + u.people.compactMap { ($0.before ?? $0.after)?.id })))
        return n
    }
}

/// The library as agents may see it (rules: `AgentCatalog`). Read here, put together off the main actor.
@MainActor
enum AgentCatalogReader {
    static func read(_ sharing: AgentSharing) async -> AgentSnapshot {
        let index = PhotoIndex.shared
        await index.settled()
        let items = index.items, byLocal = index.byLocal, canRead = index.authorized
        let records = Ledger.shared.records, byAsset = Ledger.shared.byAsset, extras = Ledger.shared.extras, cloud = Ledger.shared.cloud
        return await Task.detached(priority: .utility) {
            let seen = VisionStore.shared.snapshot()
            let rows = items.values.map { it in
                let record = byAsset[it.asset.id].flatMap { records[$0] }
                var x = Self.row(it, record: record, extra: extras[it.asset.id], cloud: it.entryID.flatMap { cloud[$0] }, seen: seen[it.asset.id])
                if sharing.originals { x.stored = Self.stored(it, record, cloud, fresh: x.backedUp) }
                return x
            }
            let visible = Set(rows.lazy.filter { !$0.hidden }.map(\.id))
            let albums = canRead ? Self.albums(byLocal, records) : []
            var vectors: [String: Data] = [:]
            func vector(_ id: String) -> Data? {
                if let v = vectors[id] { return v }
                if vectors.count > 200 { vectors = [:] }   // only neighbours are compared
                guard let v = VisionStore.shared.clipData(id) else { return nil }
                vectors[id] = v; return v
            }
            let who = sharing.people ? Self.people(visible) : ([], [:])
            return AgentCatalog.build(rows, albums: albums, people: who.0, unknown: who.1, sharing: sharing) { a, b in
                guard let x = vector(a), let y = vector(b) else { return nil }
                return AgentDuplicates.cosine(x, y)
            }
        }.value
    }

    nonisolated private static func row(_ it: CatalogItem, record r: BackupRecord?, extra: ItemExtra?, cloud: CloudItem?,
                                        seen: ContentAnalysis?) -> AgentCatalog.Row {
        var x = AgentCatalog.Row(id: it.asset.id)
        x.hidden = it.asset.isHidden || extra?.hidden == true
        x.video = it.asset.isVideo
        x.taken = it.taken; x.offset = it.offset
        x.width = it.width; x.height = it.height
        x.durationMs = it.asset.durationMs
        x.live = it.asset.livePhotoVideoId != nil
        x.favorite = it.asset.isFavorite
        x.latitude = it.latitude; x.longitude = it.longitude
        x.name = it.filename; x.size = it.size ?? r?.size
        x.caption = extra?.caption
        // the hash is the original's: an edited photo (a crop) looks different from another copy of the same file
        x.sha = r?.editedEntryID == nil ? r?.sha256 ?? cloud?.fileHash : nil
        switch it.source {
        case .local:
            x.place = "phone"
            if let r, r.alternateOnly != true {
                // the same rule as Free Up Space: edited since means the current version is not in Drime
                x.backedUp = (Double(it.token.dropFirst(2)) ?? 0) <= r.modified + 1
                x.verified = x.backedUp && r.verified
            }
        case .freed: x.place = "freed"; x.backedUp = true; x.verified = r?.verified
        case .cloud: x.place = "drime"; x.backedUp = true
        }
        x.kinds = it.tags.map { $0.hasPrefix(PhotoIndex.tagPrefix) ? String($0.dropFirst(PhotoIndex.tagPrefix.count)) : $0 } + (seen?.categories ?? [])
        x.labels = seen?.labels ?? [:]
        x.text = seen?.text ?? ""
        return x
    }

    /// Which files in Drime are this item. nil: none.
    nonisolated static func stored(_ it: CatalogItem, _ r: BackupRecord?, _ cloud: [Int64: CloudItem], fresh: Bool) -> AgentStored? {
        func file(_ hash: String?, _ c: CloudItem?, _ name: String?, _ size: Int64?) -> AgentStored.File? {
            guard let hash, !hash.isEmpty else { return nil }
            let n = AgentFileName.clean(name ?? c?.name ?? "", fallback: it.asset.isVideo ? "video" : "photo")
            return .init(hash: hash, name: n, bytes: c?.size ?? size, mime: c?.mime ?? AgentFileName.mime(n))
        }
        guard let r else {
            let c = it.entryID.flatMap { cloud[$0] }
            return file(it.entryHash, c, it.filename, it.size).map { AgentStored(original: $0, live: file(it.liveHash, nil, live(it.filename), nil)) }
        }
        let c = cloud[r.entryID]
        // another form of the photo in Drime: its own name and size, not those of the photo
        guard var x = file(r.entryHash, c, r.alternateOnly == true ? c?.name : r.name, r.alternateOnly == true ? nil : r.size).map({ AgentStored(original: $0) }) else { return nil }
        if let hash = r.editedEntryHash {
            let e = r.editedEntryID.flatMap { cloud[$0] }
            let ext = e?.ext ?? ""
            x.current = file(hash, e, ext.isEmpty ? r.name : AgentFileName.with(r.name, ext: ext), nil)
        }
        x.live = file(r.liveEntryHash, r.liveEntryID.flatMap { cloud[$0] }, live(r.name), nil)
        if !fresh { x.stale = true }
        return x
    }
    nonisolated private static func live(_ name: String?) -> String { AgentFileName.with(name ?? "live", ext: "MOV") }

    nonisolated private static func albums(_ byLocal: [String: String], _ records: [String: BackupRecord]) -> [AgentCatalog.Album] {
        var freed: [String: [String]] = [:]
        for r in records.values where r.freed { for a in r.snapshot?.albums ?? [] { freed[a, default: []].append(r.assetID) } }
        var out: [AgentCatalog.Album] = []
        for sub in [PHAssetCollectionSubtype.albumRegular, .albumSyncedAlbum, .albumImported] {   // `Albums.subtypes`
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: sub, options: nil).enumerateObjects { c, _, _ in
                var members = freed[c.localIdentifier] ?? []
                PHAsset.fetchAssets(in: c, options: PhotoIndex.fetchOptions(hidden: false)).enumerateObjects { a, _, _ in
                    if let id = byLocal[a.localIdentifier] { members.append(id) }
                }
                out.append(.init(id: "album-" + PhotoIndex.assetID(forLocal: c.localIdentifier), name: c.localizedTitle ?? "", members: members))
            }
        }
        return out
    }

    /// Assistants get people from this many photos on; faces seen less often are "unknown" to them, to be put with someone.
    nonisolated static let personFrom = 3

    /// The people, and how many faces in each photo belong to none of them.
    nonisolated private static func people(_ visible: Set<String>) -> ([AgentCatalog.Person], [String: Int]) {
        let store = FaceStore.shared
        let shown = store.shown(withHidden: true, counts: store.photoCounts(visible: visible), from: personFrom)
        let listed = Set(shown.map(\.id))
        var photos: [String: Set<String>] = [:], unknown: [String: Int] = [:]
        for f in store.allFaces() {
            if let p = f.person { photos[p, default: []].insert(f.asset) }
            if visible.contains(f.asset), PeopleEdits.isUnknown(f, store, listed: listed) { unknown[f.asset, default: 0] += 1 }
        }
        let fits = Self.fits(visible, people: Set(shown.lazy.filter { !$0.hidden }.map(\.id)))
        return (shown.filter { !$0.hidden }.map { .init(id: $0.id, name: $0.name, items: photos[$0.id] ?? [], fit: fits[$0.id]) }, unknown)
    }

    /// How well the groups hang together. Comparing all faces takes a moment, so it is done again only when faces, groups or
    /// the visible photos changed.
    nonisolated private static let known = OSAllocatedUnfairLock<(key: Int, fits: [String: AgentFit])?>(initialState: nil)
    nonisolated private static func fits(_ visible: Set<String>, people: Set<String>) -> [String: AgentFit] {
        let store = FaceStore.shared, model = FaceModel.current
        var h = Hasher()
        h.combine(visible); h.combine(people); h.combine(model.id)
        for f in store.allFaces().sorted(by: { $0.id < $1.id }) {
            h.combine(f.id); h.combine(f.person); h.combine(f.manual); h.combine(f.rejected); h.combine(f.face.comparable(model))
        }
        let key = h.finalize()
        if let k = known.withLock({ $0 }), k.key == key { return k.fits }
        func whole(_ x: Float) -> Int { Int((x * 100).rounded()) }
        func rows(_ l: [PeopleFit.Row]) -> [AgentFit.Row] {
            l.map { .init(id: $0.asset, look: $0.look.map { $0 + 1 }, fit: $0.fit.map(whole), near: $0.near, nearFit: $0.nearFit.map(whole), confirmed: $0.confirmed ? true : nil) }
        }
        let hidden = Set(store.allPeople().lazy.filter(\.hidden).map(\.id))
        let fits = PeopleFit.review(store, library: visible, people: people, hidden: hidden, model: model).mapValues { g in
            AgentFit(same: whole(model.tuning.join), apart: whole(model.tuning.suggest),
                     looks: g.looks.map { .init(photos: $0.photos, fit: whole($0.fit), near: $0.near, nearFit: $0.nearFit.map(whole), examples: $0.examples) },
                     inside: rows(g.inside), missing: rows(g.missing), alike: g.alike.map { .init(id: $0.person, fit: whole($0.fit)) })
        }
        known.withLock { $0 = (key, fits) }
        return fits
    }

    static func storage() async -> AgentStorage {
        var s = AgentStorage()
        let home = URL(fileURLWithPath: NSHomeDirectory())
        if let v = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]) {
            s.phoneFree = v.volumeAvailableCapacityForImportantUsage
            s.phoneTotal = v.volumeTotalCapacity.map(Int64.init)
        }
        if DrimeAPI.shared.isConnected, !Connectivity.shared.serverOffline, let u = try? await DrimeAPI.shared.usage() {
            s.drimeUsed = u.used; s.drimeAvailable = u.free
        }
        return s
    }
}

/// Pictures for agents: small, drawn anew (no metadata).
enum AgentPicture {
    static func jpeg(_ image: UIImage, edge: CGFloat, limit: Int) -> Data? {
        let w = image.size.width * image.scale, h = image.size.height * image.scale
        guard w > 0, h > 0 else { return nil }
        let k = min(1, edge / max(w, h))
        let size = CGSize(width: max(1, (w * k).rounded()), height: max(1, (h * k).rounded()))
        let f = UIGraphicsImageRendererFormat()
        f.scale = 1; f.opaque = true; f.preferredRange = .standard
        let small = UIGraphicsImageRenderer(size: size, format: f).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        for q in [0.7, 0.5, 0.3] { if let d = small.jpegData(compressionQuality: q), d.count <= limit { return d } }
        return nil
    }
}

enum AgentHash {
    static func hex(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
    static func short(_ d: Data) -> String { String(hex(d).prefix(12)) }
}
