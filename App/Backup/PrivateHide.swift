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
    struct Report { var removed = 0; var waiting = 0; var restored = 0; var notRestored = 0 }

    // MARK: Hide

    static func hide(_ ids: [String]) async -> Report {
        let index = PhotoIndex.shared
        let items = ids.compactMap { index.item($0) }
        // hidden in this app at once, whatever happens to the Photos copy below
        for it in items { Ledger.shared.updateExtra(it.asset.id) { $0.hidden = true } }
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
        for it in pending { Ledger.shared.updateExtra(it.asset.id) { $0.hidden = true } }
        let report = await finish(pending)
        HiddenSync.changed()   // items backed up just now can be listed in Drime's hidden list
        if report.removed > 0 { index.rebuild(); await index.settled() }
        return report
    }

    private static func finish(_ items: [CatalogItem]) async -> Report {
        var report = Report()
        // 1. originals in Photos: in Drime (now, if needed) and proven there, previews kept
        let lids = items.compactMap(\.localID)
        var originals: [PHAsset] = []
        if !lids.isEmpty {
            let backedUp = await BackupEngine.shared.backUpNow(lids)
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: lids, options: PhotoIndex.fetchOptions(hidden: true))
            var assets: [PHAsset] = []
            fetched.enumerateObjects { a, _, _ in assets.append(a) }
            for a in assets {
                let proven = backedUp.contains(a.localIdentifier)
                    && Ledger.shared.record(local: a.localIdentifier)?.alternateOnly != true
                if proven, await FreeUp.shared.prepare(a) { originals.append(a) } else { report.waiting += 1 }
            }
        }
        // 2. freed items' compressed copies: the previews move back into the app before the copy leaves Photos
        var copies: [(record: BackupRecord, copy: PHAsset)] = []
        for it in items where !it.isLocal {
            guard let lid = it.standIn, let r = Ledger.shared.record(asset: it.asset.id),
                  let copy = PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject
            else { continue }
            if await keepPreviews(it.asset.id) { copies.append((r, copy)) } else { report.waiting += 1 }
        }
        guard !originals.isEmpty || !copies.isEmpty else { return report }

        var snapshots: [String: ItemSnapshot] = [:]
        for a in originals { if let r = Ledger.shared.record(local: a.localIdentifier) { snapshots[a.localIdentifier] = FreeUp.snapshot(a, r) } }
        // one prompt from iOS for all of them
        do {
            try await FreeUp.deleteFromLibrary(originals + copies.map(\.copy))
        } catch {
            report.waiting += originals.count + copies.count   // "Don't Allow": hidden here, still in Photos
            return report
        }
        for a in originals {
            guard var r = Ledger.shared.record(local: a.localIdentifier) else { continue }
            r.freed = true
            r.snapshot = snapshots[a.localIdentifier]
            r.standIn = nil; r.standInSize = nil
            Ledger.shared.save(r)
            report.removed += 1
        }
        for (old, _) in copies {
            guard var r = Ledger.shared.record(local: old.localID) else { continue }
            r.standIn = nil; r.standInSize = nil
            Ledger.shared.save(r)
            report.removed += 1
        }
        return report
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
            // also under the other records of the same photo (it came back to the iPhone under a new identifier)
            for id in [it.asset.id] + it.twins.compactMap({ Ledger.shared.record(local: $0)?.assetID }) {
                Ledger.shared.updateExtra(id) { $0.hidden = false }
            }
        }
        // hidden in Apple's Photos (from an earlier version, or by hand while it was unlocked)
        let lids = items.compactMap(\.localID)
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
            } else if await putBack(r) {
                report.restored += 1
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
    private static func putBack(_ r: BackupRecord) async -> Bool {
        guard let s = r.snapshot,
              let original = try? await MediaSource.shared.namedOriginal(r.assetID, edited: false) else { return false }
        // the edit first: without it the photo would come back unedited
        var rendition: URL?
        if r.editedEntryHash != nil {
            guard let e = try? await MediaSource.shared.namedOriginal(r.assetID, edited: true) else { return false }
            rendition = e.url
        }
        var motion: URL?
        if s.live {
            guard let m = await MediaSource.shared.liveFile("live-\(r.assetID)") else { return false }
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
            return false
        }
        if original.temporary { try? FileManager.default.removeItem(at: original.url) }
        guard let lid = box.lid,
              var a = PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject
        else { return false }
        if let rendition {
            if await applyEdit(rendition, to: a),
               let edited = PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject {
                a = edited
            } else {
                Log.note("unhide: edit not applied")
            }
        }
        // the same bytes as in Drime: backed up and proven, nothing to upload again
        var back = r
        back.localID = lid
        back.freed = false
        back.snapshot = nil
        back.standIn = nil; back.standInSize = nil
        back.modified = (a.modificationDate ?? Date()).timeIntervalSince1970
        if back.editedEntryHash != nil { back.editedModified = back.modified }   // the edit in Photos is the one in Drime
        Ledger.shared.remove(local: r.localID)
        Ledger.shared.save(back)
        OfflineStore.shared.remove(r.assetID)   // Photos has the item again: no second copy of its previews
        return true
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
