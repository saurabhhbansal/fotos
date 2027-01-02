import Foundation
import Photos
import CoreLocation

/// A Photos album as the screens know it (Immich album shape).
struct PhotoAlbum {
    let id: String
    let title: String
    let collection: PHAssetCollection
    let count: Int
    var moved: Set<String> = []

    @MainActor var json: [String: Any] {
        var d: [String: Any] = ["id": id, "albumName": title, "assetCount": count, "shared": false]
        if let cover = Albums.cover(self), let item = PhotoIndex.shared.item(cover) {
            // Album lists can arrive before the timeline has registered its thumbnail versions.
            ImageCache.shared.setHash(cover, item.token, video: item.asset.isVideo)
            d["albumThumbnailAssetId"] = cover
        }
        d["order"] = UserDefaults.standard.string(forKey: "album.order.\(id)") ?? "desc"
        let f = LocalServer.utc
        if let s = collection.startDate { d["createdAt"] = f.string(from: s) + ".000Z" }
        if let e = collection.endDate { d["endDate"] = f.string(from: e) + ".000Z"; d["updatedAt"] = f.string(from: e) + ".000Z" }
        return d
    }
}

/// The iPhone's own albums. Albums made here are real Photos albums (they show up in Apple's Photos app too),
/// and items removed by "Free Up Space" keep their album membership.
@MainActor
enum Albums {
    nonisolated static func id(_ c: PHAssetCollection) -> String { id(forLocal: c.localIdentifier) }
    nonisolated static func id(forLocal lid: String) -> String { "album-" + PhotoIndex.assetID(forLocal: lid) }

    /// The own albums' kinds (iCloud Shared Albums are listed apart, view-only: `sharedJSON`).
    nonisolated static let subtypes: [PHAssetCollectionSubtype] = [.albumRegular, .albumSyncedAlbum, .albumImported]

    static func collections() -> [PHAssetCollection] {
        var out: [PHAssetCollection] = []
        for sub in subtypes {
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: sub, options: nil).enumerateObjects { c, _, _ in out.append(c) }
        }
        return out
    }

    /// Where each album stands in Photos: its own order, folders included ("Sort by Custom Order").
    static func positions() -> [String: Int] {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return [:] }
        var out: [String: Int] = [:]
        func walk(_ found: PHFetchResult<PHCollection>, _ depth: Int) {
            found.enumerateObjects { c, _, _ in
                if let a = c as? PHAssetCollection { out[id(a)] = out.count }
                else if let l = c as? PHCollectionList, depth < 5 { walk(PHCollection.fetchCollections(in: l, options: nil), depth + 1) }
            }
        }
        walk(PHCollectionList.fetchTopLevelUserCollections(with: nil), 0)
        return out
    }

    static func list(containing assetID: String? = nil) -> [PhotoAlbum] {
        let freed = freedMembers()
        if let assetID {
            if let a = MediaSource.shared.phAsset(assetID) {
                var out: [PhotoAlbum] = []
                PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).enumerateObjects { c, _, _ in
                    if subtypes.contains(c.assetCollectionSubtype) { out.append(ref(c, freed: freed)) }
                }
                return out
            }
            return collections().filter { freed[$0.localIdentifier]?.contains(assetID) == true }.map { ref($0, freed: freed) }
        }
        return collections().map { ref($0, freed: freed) }
    }

    /// In how many albums an item on the iPhone is (quick: without what is in them)
    static func count(containing it: CatalogItem) -> Int {
        guard let a = PhotoIndex.shared.localAsset(it.asset.id) else { return 0 }
        var n = 0
        PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).enumerateObjects { c, _, _ in
            if subtypes.contains(c.assetCollectionSubtype) { n += 1 }
        }
        return n
    }

    private static func ref(_ c: PHAssetCollection, freed: [String: Set<String>]) -> PhotoAlbum {
        // a freed item's compressed copy is in the album too: it counts once, as the freed item (`moved`);
        // items hidden in this app are not counted, like the album's grid
        let index = PhotoIndex.shared, folded = index.foldedCopies
        var n = 0
        PHAsset.fetchAssets(in: c, options: PhotoIndex.fetchOptions(hidden: false)).enumerateObjects { a, _, _ in
            let lid = a.localIdentifier
            if folded.contains(lid) { return }
            if let id = index.id(forLocal: lid), index.item(id)?.asset.isHidden == true { return }
            n += 1
        }
        let moved = freed[c.localIdentifier] ?? []
        return PhotoAlbum(id: id(c), title: c.localizedTitle ?? "", collection: c, count: n + moved.count, moved: moved)
    }

    static func album(_ id: String) -> PhotoAlbum? {
        let freed = freedMembers()
        return collections().first { Self.id($0) == id }.map { ref($0, freed: freed) }
    }

    /// Album membership of items no longer on the iPhone (collection localIdentifier → asset IDs).
    static func freedMembers() -> [String: Set<String>] {
        var out: [String: Set<String>] = [:]
        for r in Ledger.shared.records.values where r.freed && PhotoIndex.shared.item(r.assetID)?.asset.isHidden == false {
            for a in r.snapshot?.albums ?? [] { out[a, default: []].insert(r.assetID) }
        }
        // only in Drime, put into the album on another device
        for (lid, ids) in AndroidNotes.shared.extras {
            out[lid, default: []].formUnion(ids.filter { i in PhotoIndex.shared.item(i).map { !$0.asset.isHidden && !$0.isLocal } ?? false })
        }
        return out
    }

    static func members(_ a: PhotoAlbum) -> [String] {
        var ids: [String] = []
        let map = PhotoIndex.shared.byLocal
        PHAsset.fetchAssets(in: a.collection, options: PhotoIndex.fetchOptions(hidden: false)).enumerateObjects { x, _, _ in
            if let id = map[x.localIdentifier] { ids.append(id) }
        }
        return ids + (freedMembers()[a.collection.localIdentifier] ?? [])
    }

    static func allMembers() -> Set<String> {
        var s = Set<String>()
        let freed = freedMembers()
        let map = PhotoIndex.shared.byLocal
        let options = PhotoIndex.fetchOptions(hidden: false)
        for c in collections() {
            PHAsset.fetchAssets(in: c, options: options).enumerateObjects { x, _, _ in
                if let id = map[x.localIdentifier] { s.insert(id) }
            }
            if let more = freed[c.localIdentifier] { s.formUnion(more) }
        }
        return s
    }

    static func cover(_ a: PhotoAlbum) -> String? {
        guard a.count > 0 else { return nil }
        let index = PhotoIndex.shared
        let options = PhotoIndex.fetchOptions(hidden: false)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let local = PHAsset.fetchAssets(in: a.collection, options: options)
        if let chosen = UserDefaults.standard.string(forKey: "album.cover.\(a.id)"),
           let item = index.item(chosen), !item.asset.isHidden {
            if a.moved.contains(chosen) { return chosen }
            if let asset = index.localAsset(chosen), local.contains(asset) { return chosen }
        }
        // PhotoKit knows the album's key photo. Some albums have only members
        // preserved in the backup ledger, or the first local asset isn't indexed yet.
        if let key = PHAsset.fetchKeyAssets(in: a.collection, options: PhotoIndex.fetchOptions(hidden: false))?.firstObject,
           let id = index.id(forLocal: key.localIdentifier), index.item(id)?.asset.isHidden == false { return id }
        for i in 0..<local.count {
            if let id = index.id(forLocal: local.object(at: i).localIdentifier),
               index.item(id)?.asset.isHidden == false { return id }
        }
        return a.moved.compactMap { index.item($0) }.filter { !$0.asset.isHidden }
            .max { ($0.taken, $0.asset.id) < ($1.taken, $1.asset.id) }?.asset.id
    }
    /// An iCloud Shared Album in the server's album shape (`shared`: the screens offer no changes).
    static func sharedJSON(_ s: SharedAlbum) -> [String: Any] {
        var d: [String: Any] = ["id": s.id, "albumName": s.title, "assetCount": s.members.count, "shared": true]
        let chosen = UserDefaults.standard.string(forKey: "album.cover.\(s.id)").flatMap { s.members.contains($0) ? $0 : nil }
        if let cover = chosen ?? s.members.last { d["albumThumbnailAssetId"] = cover }
        // like Photos: a shared album reads oldest to newest
        d["order"] = UserDefaults.standard.string(forKey: "album.order.\(s.id)") ?? "asc"
        let f = LocalServer.utc
        if let st = s.start { d["createdAt"] = f.string(from: st) + ".000Z" }
        if let e = s.end { d["endDate"] = f.string(from: e) + ".000Z"; d["updatedAt"] = f.string(from: e) + ".000Z" }
        return d
    }

    static func setCover(_ id: String, _ asset: String) { UserDefaults.standard.set(asset, forKey: "album.cover.\(id)") }
    static func setOrder(_ id: String, _ order: String) { UserDefaults.standard.set(order, forKey: "album.order.\(id)") }

    private static func phAssets(_ ids: [String]) -> PHFetchResult<PHAsset> {
        let lids = ids.compactMap { PhotoIndex.shared.item($0)?.localID }
        return PHAsset.fetchAssets(withLocalIdentifiers: lids, options: nil)
    }

    static func create(_ name: String, assets: [String]) async throws -> PhotoAlbum {
        var placeholder: String?
        let list = phAssets(assets)
        try await PHPhotoLibrary.shared().performChanges {
            let r = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name)
            if list.count > 0 { r.addAssets(list) }
            placeholder = r.placeholderForCreatedAssetCollection.localIdentifier
        }
        guard let lid = placeholder,
              let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [lid], options: nil).firstObject
        else { throw LocalServer.Failure.notFound }
        return PhotoAlbum(id: id(c), title: name, collection: c, count: list.count)
    }

    static func rename(_ a: PhotoAlbum, to name: String) async throws {
        try await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest(for: a.collection)?.title = name }
    }
    static func add(_ ids: [String], to a: PhotoAlbum) async throws {
        AndroidNotes.shared.addExtras(ids, to: a.collection.localIdentifier)
        let list = phAssets(ids)
        guard list.count > 0 else { return }
        try await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest(for: a.collection)?.addAssets(list) }
    }
    /// Freed items: the compressed copy in Photos joins the album, and the membership is remembered with the backup.
    static func addFreed(_ ids: [String], to c: PHAssetCollection) async throws {
        let lid = c.localIdentifier
        let freed = ids.compactMap { PhotoIndex.shared.item($0) }.filter { !$0.isLocal }
        let copies = freed.compactMap(\.standIn)
        if !copies.isEmpty {
            let list = PHAsset.fetchAssets(withLocalIdentifiers: copies, options: nil)
            try await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest(for: c)?.addAssets(list) }
        }
        for it in freed {
            guard var r = Ledger.shared.record(asset: it.asset.id), r.freed, var s = r.snapshot, !s.albums.contains(lid) else { continue }
            s.albums.append(lid); r.snapshot = s
            Ledger.shared.save(r)
        }
    }
    /// The compressed copies of freed items leave the album too.
    static func removeCopies(_ ids: [String], from c: PHAssetCollection) async throws {
        let copies = ids.compactMap { PhotoIndex.shared.item($0) }.filter { !$0.isLocal }.compactMap(\.standIn)
        guard !copies.isEmpty else { return }
        let list = PHAsset.fetchAssets(withLocalIdentifiers: copies, options: nil)
        try await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest(for: c)?.removeAssets(list) }
    }
    static func remove(_ ids: [String], from a: PhotoAlbum) async throws {
        AndroidNotes.shared.removeExtras(ids, from: a.collection.localIdentifier)
        let list = phAssets(ids)
        if list.count > 0 {
            try await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest(for: a.collection)?.removeAssets(list) }
        }
        for id in ids {
            guard var r = Ledger.shared.record(asset: id), r.freed, var s = r.snapshot else { continue }
            s.albums.removeAll { $0 == a.collection.localIdentifier }
            r.snapshot = s
            Ledger.shared.save(r)
        }
    }
    /// Deletes the album only – its photos stay in the library.
    static func delete(_ a: PhotoAlbum) async throws {
        let lid = a.collection.localIdentifier
        try await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest.deleteAssetCollections([a.collection] as NSArray) }
        AndroidNotes.shared.deleted(lid)
    }
}

/// Changes to items: in Photos for what is on the iPhone, in the app/Drime for the rest.
@MainActor
enum Actions {
    static func update(_ ids: [String], _ f: [String: Any]) async throws {
        // items of iCloud Shared Albums: PhotoKit can't change them, and nothing is kept for them here
        if ids.contains(where: { PhotoIndex.shared.isShared($0) }) { throw LocalServer.Failure.readOnly }
        let items = ids.compactMap { PhotoIndex.shared.ownItem($0) }
        let local = items.compactMap(\.localID)
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: local, options: PhotoIndex.fetchOptions(hidden: true))
        let said = f["dateTimeOriginal"] as? String
        let exact = said.flatMap { ISO8601DateFormatter().date(from: $0) }, clock = exact == nil ? said.flatMap(DateParsing.wallClock) : nil
        let date = exact ?? clock.map { $0.addingTimeInterval(-TimeInterval(TimeZone.current.secondsFromGMT(for: $0))) }
        // several items at once: each keeps its distance to the others
        let shift = (f["dateTimeRelative"] as? Int).flatMap { $0 == 0 ? nil : TimeInterval($0) * 60 }
        var location: CLLocation?? = nil
        if let la = f["latitude"] as? Double, let lo = f["longitude"] as? Double {
            location = .some(la == 0 && lo == 0 ? nil : CLLocation(latitude: la, longitude: lo))
        }
        let favorite = f["isFavorite"] as? Bool
        let visibility = f["visibility"] as? String
        if let visibility {
            guard visibility == "archive" || visibility == "timeline" else { throw LocalServer.Failure.unsupported }
            guard !ids.isEmpty, ids.count == items.count, assets.count == local.count else { throw LocalServer.Failure.notFound }
            // hidden is this app's own (PrivateHide), never Apple's locked Hidden album
            if visibility == "archive" { _ = await PrivateHide.hide(ids) } else { _ = await PrivateHide.unhide(ids) }
            var rest = f; rest["visibility"] = nil
            if !rest.isEmpty { try await update(ids, rest) }
            return
        }
        if assets.count > 0, favorite != nil || visibility != nil || date != nil || shift != nil || location != nil {
            try await PHPhotoLibrary.shared().performChanges {
                assets.enumerateObjects { a, _, _ in
                    let r = PHAssetChangeRequest(for: a)
                    if let favorite { r.isFavorite = favorite }
                    if let visibility { r.isHidden = visibility == "archive" }
                    if let date { r.creationDate = date }
                    else if let shift, let taken = a.creationDate { r.creationDate = taken.addingTimeInterval(shift) }
                    if let location { r.location = location }
                }
            }
        }
        if said != nil || shift != nil || location != nil {
            try await adjust(items.filter { !$0.isLocal }, date: { it in
                // (a freed one keeps the zone it was taken in, others are shown in the one of this device)
                exact ?? clock.map { c in if case .freed = it.source { c.addingTimeInterval(-TimeInterval(it.offset)) } else { c.addingTimeInterval(-TimeInterval(TimeZone.current.secondsFromGMT(for: c))) } } ?? shift.map { it.taken.addingTimeInterval($0) }
            }, place: location)
        }
        var touched = false
        for it in items where !it.isLocal {
            if let visibility { Ledger.shared.setHidden(it.asset.id, visibility == "archive") }
            if let favorite { Ledger.shared.updateExtra(it.asset.id) { $0.favorite = favorite }; touched = true }
        }
        // freed items: their compressed copy in Photos follows, so Apple's Photos shows the same
        let standIns = items.compactMap(\.standIn) + items.flatMap(\.copies)
        if !standIns.isEmpty, favorite != nil || visibility != nil {
            let copies = PHAsset.fetchAssets(withLocalIdentifiers: standIns, options: PhotoIndex.fetchOptions(hidden: true))
            try? await PHPhotoLibrary.shared().performChanges {
                copies.enumerateObjects { a, _, _ in
                    let r = PHAssetChangeRequest(for: a)
                    if let favorite { r.isFavorite = favorite }
                    if let visibility { r.isHidden = visibility == "archive" }
                }
            }
        }
        if let caption = f["description"] as? String {
            for id in ids { Ledger.shared.updateExtra(id) { $0.caption = caption.isEmpty ? nil : caption } }
            await PhotosCaptions.write(ids.map { ($0, CaptionMerge.text(caption)) })
            AndroidNotes.shared.libraryChanged()
        }
        if visibility != nil {
            // Refresh both grids together, even for edits that don't trigger a PhotoKit notification.
            PhotoIndex.shared.rebuild()
            await PhotoIndex.shared.settled()
        } else if touched { PhotoIndex.shared.rebuildSoon(after: 0.2) }
    }

    enum DeleteFailure: Error {
        case disconnected
        /// Drime doesn't answer: nothing was deleted
        case unreachable
        /// Gone from Photos; the files in Drime follow as soon as it can be reached (`Departures`)
        case later
        /// Only in Drime, and it did not say that it took them
        case unconfirmed

        /// The person's part is done
        var done: Bool { self == .later }
        var text: String {
            switch self {
            case .disconnected: String(localized: "Connect Drime before deleting backed-up items.")
            case .unreachable: String(localized: "Drime can’t be reached. Nothing was deleted.")
            case .later: String(localized: "Moved to Recently Deleted. The copies in Drime follow as soon as it can be reached.")
            case .unconfirmed: String(localized: "Couldn’t confirm deletion. Check Drime Trash and try again.")
            }
        }
    }

    /// Like iCloud Photos: removed from the iPhone (Photos asks; "Recently Deleted" keeps it 30 days) and the Drime
    /// copy moves to the Drime trash (restorable there).
    static func delete(_ ids: [String]) async throws {
        do { try await PhotoIndex.shared.withoutLooking { try await remove(ids) } } catch let e as DeleteFailure where e.done {
            WidgetFeeder.remove(Set(ids)); throw e
        }
        WidgetFeeder.remove(Set(ids))       // off the Home Screen now, not with the next refill
    }

    private static func remove(_ ids: [String]) async throws {
        if ids.contains(where: { PhotoIndex.shared.isShared($0) }) { throw LocalServer.Failure.readOnly }
        let items = ids.compactMap { PhotoIndex.shared.ownItem($0) }
        guard items.count == ids.count else { throw LocalServer.Failure.notFound }
        let parts = try items.map(departing)
        if !Departures.free(parts).isEmpty {
            guard DrimeAPI.shared.isConnected else { throw DeleteFailure.disconnected }
            // Asked before anything leaves the iPhone. (The session waits for a connection for hours and says nothing.)
            do { _ = try await DrimeAPI.within(8) { try await DrimeAPI.shared.me() } } catch { throw DeleteFailure.unreachable }
        }
        // freed items take their compressed copy in Photos with them (one iOS prompt for all)
        let local = items.compactMap(\.localID), copies = items.compactMap(\.standIn) + items.flatMap(\.copies)
        var assets: [PHAsset] = [], found = Set<String>()
        PHAsset.fetchAssets(withLocalIdentifiers: local + copies, options: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
            if found.insert(a.localIdentifier).inserted { assets.append(a) }
        }
        guard found.isSuperset(of: local) else { throw LocalServer.Failure.notFound }
        try await Departures.carryOut(parts, remove: assets)
    }

    /// Everything that goes with one item of the library: what the library shows as this one item would come back as an item of its own.
    private static func departing(_ it: CatalogItem) throws -> Departure.Item {
        let ledger = Ledger.shared
        // (a record only recognised by name and time stays: its original in Drime is not proven to be the same)
        var records = it.twins.compactMap { ledger.record(local: $0) }.filter { $0.entryID == it.entryID || StandIn.isMarked($0.name) }
        var files = it.copyEntries
        switch it.source {
        case .local(let lid), .freed(let lid):
            if let r = ledger.record(local: lid) { records.append(r) } else if !it.isLocal { throw LocalServer.Failure.notFound }
        case .cloud(let e):
            files.append(e)
            if let pair = it.liveHash, let v = ledger.cloud.values.first(where: { $0.hash == pair }) { files.append(v.entryID) }
        }
        files += records.flatMap(\.entries)
        return Departure.Item(photos: [it.localID, it.standIn].compactMap { $0 } + it.copies, records: records.map(\.localID), files: files,
                              hidden: it.asset.isHidden ? PrivateHide.knownIDs(of: it).sorted() : [])
    }

    /// "Revert to Original" (Photos keeps the original under every edit).
    static func revert(_ id: String) async throws {
        if PhotoIndex.shared.isShared(id) { throw LocalServer.Failure.readOnly }
        guard let a = MediaSource.shared.phAsset(id) else { throw LocalServer.Failure.unsupported }
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).revertAssetContentToOriginal() }
    }

    /// "Save to Library" for items of an iCloud Shared Album: a copy of the file (with its capture date and place)
    /// becomes a new photo in the iPhone's library – then it is the owner's own and is backed up like any other.
    /// Returns how many were saved.
    static func saveToLibrary(_ ids: [String]) async -> Int {
        var n = 0
        for id in ids {
            guard let it = PhotoIndex.shared.anyItem(id), PhotoIndex.shared.isShared(id),
                  let file = try? await MediaSource.shared.originalFile(id) else { continue }
            defer { try? FileManager.default.removeItem(at: file) }
            let place = it.latitude.flatMap { la in it.longitude.map { lo in CLLocation(latitude: la, longitude: lo) } }
            if (try? await add(file: file, video: it.asset.isVideo, created: it.taken, location: place)) != nil { n += 1 }
        }
        if n > 0 { PhotoIndex.shared.rebuildSoon(after: 0.3) }
        return n
    }

    /// New photo/video in the iPhone's library, with its `motion` a Live Photo (edits saved as a copy, video frames, the share extension).
    static func add(file: URL, motion: URL? = nil, video: Bool, created: Date?, location: CLLocation?, favorite: Bool = false, name: String? = nil) async throws -> String {
        var placeholder: String?
        try await PHPhotoLibrary.shared().performChanges {
            let r = PHAssetCreationRequest.forAsset()
            let o = PHAssetResourceCreationOptions()
            o.originalFilename = name       // (nil: the file's own)
            r.addResource(with: video ? .video : .photo, fileURL: file, options: o)
            if let motion {
                let m = PHAssetResourceCreationOptions()
                m.originalFilename = name.map { ($0 as NSString).deletingPathExtension + ".MOV" }
                r.addResource(with: .pairedVideo, fileURL: motion, options: m)
            }
            r.creationDate = created
            r.location = location
            r.isFavorite = favorite
            placeholder = r.placeholderForCreatedAsset?.localIdentifier
        }
        guard let lid = placeholder else { throw LocalServer.Failure.notFound }
        return PhotoIndex.assetID(forLocal: lid)
    }
}
