import Foundation
import Photos
import CoreLocation
import ImageIO
import UniformTypeIdentifiers

/// Hiding belongs to this app, not to Apple's Photos.
///
/// Apple's Hidden album is locked behind Face ID and other apps can no longer read what is in it, so a photo hidden
/// there would vanish from Drime Photos too. Instead a hidden photo leaves the Photos library: it is backed up first
/// (if it was not yet), Drime proves it holds the same bytes, its previews stay in the app, and only then is it
/// removed from Photos (iOS asks; "Recently Deleted" keeps it 30 days). From then on it is a Drime item with the
/// app's own hidden flag, shown only in the app's Hidden album (behind Face ID). No compressed copy is put back.
/// Unhiding makes it a photo like any other: the Optimize setting decides whether its original goes back onto the
/// iPhone (with its edit) or stays in Drime with a compressed copy in Photos. The hidden list is also kept in Drime
/// (`HiddenSync`), so a reinstall finds it hidden again.
///
/// Nothing is removed that is not proven in Drime: an item that cannot be backed up or proven now is hidden in this
/// app right away and stays in Photos until a later try (`finishPending`) succeeds.
@MainActor
enum PrivateHide {
    struct Report {
        var removed = 0, waiting = 0
        /// Bursts and RAW + JPEG: hidden here, but they stay in Photos, because the backup does not hold all their files
        var incomplete = 0
        var restored = 0, notRestored = 0
        /// Back in Photos, but iOS did not take the edit yet (`retryEdits`)
        var unedited = 0
    }

    static func incompleteText(_ n: Int) -> String {
        String(localized: "Hidden here. \(n) bursts or RAW photos stay in iPhone Photos: Drime does not hold all their files.")
    }

    // MARK: Hide

    static func hide(_ ids: [String]) async -> Report {
        let index = PhotoIndex.shared
        let items = ids.compactMap { index.item($0) }
        // hidden in this app at once, whatever happens to the Photos copy below
        for it in items { Ledger.shared.setHidden(it.asset.id, true) }
        let gone = Set(items.map(\.asset.id))
        LaunchSnapshot.forget(gone)
        WidgetFeeder.remove(gone)
        index.rebuild()
        let report = await finish(items)
        HiddenSync.changed()
        index.rebuild()
        await index.settled()
        return report
    }

    /// Items hidden here that are still in Photos (not provable at the time, or hidden in Apple's Photos while it
    /// was unlocked): tries again. Called when the Hidden album opens.
    @discardableResult
    static func finishPending() async -> Report {
        let index = PhotoIndex.shared
        await index.settled()
        let pending = index.hiddenIDs.compactMap { index.item($0) }.filter { $0.isLocal || $0.standIn != nil }
        guard !pending.isEmpty else { return Report() }
        for it in pending { Ledger.shared.setHidden(it.asset.id, true) }
        let report = await finish(pending)
        HiddenSync.changed()   // items backed up just now can be listed in Drime's hidden list
        if report.removed > 0 { index.rebuild(); await index.settled() }
        return report
    }

    private static func finish(_ items: [CatalogItem]) async -> Report {
        // one at a time: Hidden opened while a hide is still uploading would ask iOS for the same photos twice
        while finishing { try? await Task.sleep(for: .milliseconds(200)); if Task.isCancelled { return Report(waiting: items.count) } }
        finishing = true
        defer { finishing = false }
        var report = Report()
        let ledger = Ledger.shared
        let local = items.compactMap(\.localID)
        let freed = items.filter { !$0.isLocal && $0.standIn != nil }
        guard !local.isEmpty || !freed.isEmpty else { return report }
        // uploads need a moment; what Drime's trash holds is asked after them
        let backedUp = local.isEmpty ? [] : await BackupEngine.shared.backUpNow(local)
        // what lies in Drime's trash is no backup: it is deleted there after a while
        guard let trash = try? await DrimeAPI.shared.trashedMedia() else {
            report.waiting = local.count + freed.count
            return report
        }
        let trashed = Set(trash.map(\.id))

        // 1. originals in Photos: in Drime (now, if needed) and proven there, previews kept
        var originals: [PHAsset] = []
        for a in photos(local) {
            guard FreeUp.complete(a, PHAssetResource.assetResources(for: a)) else { report.incomplete += 1; continue }
            guard backedUp.contains(a.localIdentifier) else { report.waiting += 1; continue }
            var proven = await FreeUp.shared.prepare(a, trashed: trashed)
            // the file is gone from Drime although it was backed up once, or Drime has it in another form only:
            // upload the original, then prove it
            if !proven, await BackupEngine.shared.backUpAgain(a) { proven = await FreeUp.shared.prepare(a, trashed: trashed) }
            if proven { originals.append(a) } else { report.waiting += 1 }
        }
        // 2. freed items' compressed copies: Drime still holds the original, and the previews move back into the app
        var copies: [(record: BackupRecord, copy: PHAsset)] = []
        for it in freed {
            guard let lid = it.standIn, let r = ledger.record(asset: it.asset.id), let copy = photos([lid]).first else { continue }
            if await FreeUp.originalHeld(r, trashed: trashed), await keepPreviews(it.asset.id) { copies.append((r, copy)) }
            else { report.waiting += 1 }
        }

        // All this can take minutes: shown again, or edited, meanwhile → it stays.
        let checked = Set(originals.map(\.localIdentifier))
        originals = photos(Array(checked)).filter { a in
            guard let r = ledger.record(local: a.localIdentifier), ledger.isHidden(r) || a.isHidden else { return false }
            guard BackupEngine.shared.currentVersionBackedUp(a) else { report.waiting += 1; return false }
            return true
        }
        copies.removeAll { !(ledger.isHidden($0.record) || $0.copy.isHidden) }
        guard !originals.isEmpty || !copies.isEmpty else { return report }

        // 3. further compressed copies of these photos (left by an earlier run): they go with the original or the first
        // copy, never on their own – whatever could not be proven above keeps them
        let leaving = Set(originals.map(\.localIdentifier) + copies.map(\.record.localID))
        let extra = photos(items.filter { it in
            leaving.contains(it.localID ?? ledger.record(asset: it.asset.id)?.localID ?? "")
        }.flatMap(\.copies)).filter { ledger.isStandIn($0.localIdentifier) }

        for a in originals {
            guard var r = ledger.record(local: a.localIdentifier) else { continue }
            // noted before the removal: if iOS ends the app right after it, the next start still knows the photo
            // (`HiddenRules.leftUnnoted`); as long as it is in Photos this changes nothing
            r.snapshot = FreeUp.snapshot(a, r)
            ledger.save(r)
        }
        // one prompt from iOS for all of them
        do {
            try await FreeUp.deleteFromLibrary(originals + copies.map(\.copy) + extra)
        } catch {
            report.waiting += originals.count + copies.count   // "Don't Allow": hidden here, still in Photos
            return report
        }
        for a in originals {
            guard var r = ledger.record(local: a.localIdentifier) else { continue }
            r.freed = true
            r.standIn = nil; r.standInSize = nil
            ledger.save(r)
            report.removed += 1
        }
        for (old, _) in copies {
            guard var r = ledger.record(local: old.localID) else { continue }
            r.standIn = nil; r.standInSize = nil
            ledger.save(r)
            report.removed += 1
        }
        return report
    }
    private static var finishing = false

    private static func photos(_ lids: [String]) -> [PHAsset] {
        guard !lids.isEmpty else { return [] }
        var out: [PHAsset] = []
        PHAsset.fetchAssets(withLocalIdentifiers: lids, options: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in out.append(a) }
        return out
    }

    /// Thumbnail and large preview in the app's store (from the compressed copy while it is still in Photos).
    private static func keepPreviews(_ id: String) async -> Bool {
        for (kind, size) in [(OfflineStore.Kind.thumbnail, ImmichClient.Size.thumbnail), (.preview, .preview)] where !OfflineStore.shared.has(kind, id) {
            if let img = await MediaSource.shared.image(id, size), let d = img.jpegData(compressionQuality: kind == .thumbnail ? 0.8 : 0.85) {
                OfflineStore.shared.store(kind, id, d)
            }
        }
        return OfflineStore.shared.has(.thumbnail, id) && OfflineStore.shared.has(.preview, id)
    }

    /// A copy, frame, clip or edit made from a hidden photo is hidden, too.
    static func inherit(from source: String, to id: String) async {
        guard PhotoIndex.shared.item(source)?.asset.isHidden == true || Ledger.shared.isHidden(source, entries: []) else { return }
        // made a moment ago: the flag first, so the catalog never lists it as a photo of the library
        Ledger.shared.setHidden(id, true)
        PhotoIndex.shared.rebuild()
        await PhotoIndex.shared.settled()
        _ = await hide([id])
    }

    /// Every ID this photo is or was known by.
    static func knownIDs(of it: CatalogItem) -> Set<String> {
        let known = (it.twins.compactMap { Ledger.shared.record(local: $0) } + [Ledger.shared.record(asset: it.asset.id)].compactMap { $0 })
        return HiddenRules.ids(it.asset.id, entries: known.flatMap(\.entries) + it.copyEntries + [it.entryID].compactMap { $0 })
            .union(known.map(\.assetID))
    }

    // MARK: Unhide

    /// The flag goes and the item behaves like any other photo again. Items hidden in Apple's Photos are shown there
    /// again. Originals that left Photos when hidden: where Optimize would free them, the original stays in Drime and
    /// a compressed copy (edits included) goes into Photos now; otherwise the original goes back onto the iPhone with
    /// its edit. Edited videos and Live Photos keep the compressed copy (their edit can't be rebuilt in Photos).
    /// What Drime can't deliver now gets its compressed copy with the next offline sync, as for Free Up Space.
    static func unhide(_ ids: [String]) async -> Report {
        var report = Report()
        let index = PhotoIndex.shared
        let items = ids.compactMap { index.item($0) }
        for it in items {
            // also under the photo's other IDs (it came back to the iPhone under a new identifier, or was listed as a
            // file in Drime before); only where there is a flag, so the ledger does not fill with rows
            Ledger.shared.setHidden(it.asset.id, false)
            for id in knownIDs(of: it) where Ledger.shared.extra(id).hidden == true { Ledger.shared.setHidden(id, false) }
        }
        // hidden in Apple's Photos (from an earlier version, or by hand while it was unlocked)
        let lids = items.compactMap(\.localID) + items.compactMap(\.standIn) + items.flatMap(\.copies)
        if !lids.isEmpty {
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: lids, options: PhotoIndex.fetchOptions(hidden: true))
            try? await PHPhotoLibrary.shared().performChanges {
                assets.enumerateObjects { a, _, _ in if a.isHidden { PHAssetChangeRequest(for: a).isHidden = false } }
            }
        }
        var copies: Set<String> = []   // record localIDs that get a compressed copy in Photos
        for it in items where !it.isLocal {
            guard let r = Ledger.shared.record(asset: it.asset.id), r.freed, r.standIn == nil, let s = r.snapshot else { continue }
            let editKeepsCopy = r.editedEntryHash != nil && (s.live || s.isVideo)
            if editKeepsCopy || OptimizeStorage.shared.wouldFree(taken: s.date, favorite: s.favorite) {
                copies.insert(r.localID)
            } else if let edited = await putBack(r) {
                report.restored += 1
                if !edited { report.unedited += 1 }
            } else {
                copies.insert(r.localID)
            }
        }
        if !copies.isEmpty {
            await StandIn.migrate(limit: copies.count, videos: true, only: copies)
            report.notRestored = copies.filter { Ledger.shared.record(local: $0)?.standIn == nil }.count
        }
        HiddenSync.changed()
        index.rebuild()
        await index.settled()
        return report
    }

    /// The original (and a Live Photo's motion) back into Photos, with date, place, favorite and albums as before,
    /// and its edit applied on top (revertible in Photos). The record then points at the new Photos item; it keeps
    /// its ID, so analysis, people and albums stay.
    /// nil: not put back. false: put back, but iOS did not take the edit; it is tried again (`retryEdits`).
    private static func putBack(_ r: BackupRecord) async -> Bool? {
        guard let s = r.snapshot,
              let original = try? await MediaSource.shared.namedOriginal(r.assetID, edited: false) else { return nil }
        // the edit first: without it the photo would come back unedited
        var rendition: URL?
        if r.editedEntryHash != nil {
            guard let e = try? await MediaSource.shared.namedOriginal(r.assetID, edited: true) else { return nil }
            rendition = e.url
        }
        var motion: URL?
        if s.live {
            guard let m = await MediaSource.shared.liveFile("live-\(r.assetID)") else { return nil }
            motion = m
        }
        let box = NewAsset()
        let motionFile = motion, file = original.url
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                let o = PHAssetResourceCreationOptions()
                o.originalFilename = r.name
                req.addResource(with: s.isVideo ? .video : .photo, fileURL: file, options: o)
                if let motion = motionFile {
                    let mo = PHAssetResourceCreationOptions()
                    mo.originalFilename = ((r.name as NSString).deletingPathExtension) + ".MOV"
                    req.addResource(with: .pairedVideo, fileURL: motion, options: mo)
                }
                req.creationDate = s.date
                req.location = s.latitude.flatMap { la in s.longitude.map { CLLocation(latitude: la, longitude: $0) } }
                req.isFavorite = s.favorite
                guard let ph = req.placeholderForCreatedAsset else { return }
                box.lid = ph.localIdentifier
                if !s.albums.isEmpty {
                    PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: s.albums, options: nil).enumerateObjects { c, _, _ in
                        PHAssetCollectionChangeRequest(for: c)?.addAssets([ph] as NSArray)
                    }
                }
            }
        } catch {
            Log.note("unhide: not put back – \(error.localizedDescription)")
            return nil
        }
        if original.temporary { try? FileManager.default.removeItem(at: original.url) }
        guard let lid = box.lid else { return nil }
        // Photos may need a moment before it lists the new item. Without it here no record would know the photo, and the
        // caller would add a compressed copy beside it.
        var found = photos([lid]).first
        for _ in 0..<10 where found == nil { try? await Task.sleep(for: .milliseconds(300)); found = photos([lid]).first }
        var editDone = true
        if let rendition {
            editDone = false
            for attempt in 0..<3 where !editDone {
                if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                if let a = found { editDone = await applyEdit(rendition, to: a) }
            }
            found = photos([lid]).first ?? found
            if !editDone, let hash = r.editedEntryHash {
                Log.note("unhide: edit not applied, tried again later")
                var list = missingEdits; list[lid] = hash; missingEdits = list
            }
        }
        // the same bytes as in Drime: backed up and proven, nothing to upload again
        var back = r
        back.localID = lid
        back.freed = false
        back.snapshot = nil
        back.standIn = nil; back.standInSize = nil
        back.modified = (found?.modificationDate ?? Date()).timeIntervalSince1970
        if back.editedEntryHash != nil { back.editedModified = back.modified }   // the edit in Photos is the one in Drime
        Ledger.shared.remove(local: r.localID)
        Ledger.shared.save(back)
        OfflineStore.shared.remove(r.assetID)   // Photos has the item again: no second copy of its previews
        return editDone
    }

    // MARK: Edits iOS did not take

    private static let editsKey = "hidden.missingEdits"
    /// Photos that came back without their edit: localIdentifier → Drime hash of the edited version
    private static var missingEdits: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: editsKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue.isEmpty ? nil : newValue, forKey: editsKey) }
    }
    private static var retrying = false

    /// The app is in front again: the edited versions, which are safe in Drime, go onto their photos. A photo that was
    /// edited again in the meantime keeps that edit.
    static func retryEdits() async {
        guard !retrying, !missingEdits.isEmpty, DrimeAPI.shared.isConnected else { return }
        retrying = true
        defer { retrying = false }
        for (lid, hash) in missingEdits {
            guard let a = photos([lid]).first, a.mediaType == .image,
                  !PHAssetResource.assetResources(for: a).contains(where: { $0.type == .fullSizePhoto }) else {
                missingEdits[lid] = nil; continue
            }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("original-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: file) }
            guard (try? await DrimeAPI.shared.download(hash, to: file)) != nil, await applyEdit(file, to: a) else { continue }
            missingEdits[lid] = nil
            if var r = Ledger.shared.record(local: lid), r.editedEntryHash == hash, let now = photos([lid]).first {
                r.modified = (now.modificationDate ?? Date()).timeIntervalSince1970   // the edit in Photos is the one in Drime
                r.editedModified = r.modified
                Ledger.shared.save(r)
            }
            ImageCache.shared.bump(PhotoIndex.shared.id(forLocal: lid) ?? lid)
        }
    }

    /// The rendered edit from Drime as the photo's edit in Photos (Photos keeps the original for Revert).
    private static func applyEdit(_ rendition: URL, to a: PHAsset) async -> Bool {
        let opts = PHContentEditingInputRequestOptions()
        opts.isNetworkAccessAllowed = true
        let box = EditInput()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            a.requestContentEditingInput(with: opts) { input, _ in box.input = input; c.resume() }
        }
        guard let input = box.input else { return false }
        let out = PHContentEditingOutput(contentEditingInput: input)
        out.adjustmentData = PHAdjustmentData(formatIdentifier: "org.homeroll.drime.edit", formatVersion: "1",
                                              data: Data("Edit restored from Drime".utf8))
        guard let src = CGImageSourceCreateWithURL(rendition as CFURL, nil),
              let dst = CGImageDestinationCreateWithURL(out.renderedContentURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImageFromSource(dst, src, 0, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).contentEditingOutput = out }
            return true
        } catch {
            return false
        }
    }

    private final class NewAsset: @unchecked Sendable { var lid: String? }
    private final class EditInput: @unchecked Sendable { var input: PHContentEditingInput? }
}
