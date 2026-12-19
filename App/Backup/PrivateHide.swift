import Foundation
import Photos
import CoreLocation

/// Hiding belongs to this app, not to Apple's Photos.
///
/// Apple's Hidden album is locked behind Face ID and other apps can no longer read what is in it, so a photo hidden
/// there would vanish from Drime Photos too. Instead a hidden photo leaves the Photos library: it is backed up first
/// (if it was not yet), Drime proves it holds the same bytes, its previews stay in the app, and only then is it
/// removed from Photos (iOS asks; "Recently Deleted" keeps it 30 days). From then on it is a Drime item with the
/// app's own hidden flag, shown only in the app's Hidden album (behind Face ID). No compressed copy is put back.
/// Unhiding puts the original back into Photos.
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

    /// The flag goes; items hidden in Apple's Photos are shown there again, and originals that left Photos when
    /// they were hidden go back in (downloaded from Drime). One that cannot be downloaded now stays a Drime item in
    /// the Library – its compressed copy goes into Photos with the next offline sync, as for Free Up Space.
    static func unhide(_ ids: [String]) async -> Report {
        var report = Report()
        let index = PhotoIndex.shared
        let items = ids.compactMap { index.item($0) }
        for it in items { Ledger.shared.updateExtra(it.asset.id) { $0.hidden = false } }
        // hidden in Apple's Photos (from an earlier version, or by hand while it was unlocked)
        let lids = items.compactMap(\.localID)
        if !lids.isEmpty {
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: lids, options: PhotoIndex.fetchOptions(hidden: true))
            try? await PHPhotoLibrary.shared().performChanges {
                assets.enumerateObjects { a, _, _ in if a.isHidden { PHAssetChangeRequest(for: a).isHidden = false } }
            }
        }
        for it in items where !it.isLocal {
            guard let r = Ledger.shared.record(asset: it.asset.id), r.freed, r.standIn == nil else { continue }
            if await putBack(r) { report.restored += 1 } else { report.notRestored += 1 }
        }
        index.rebuild()
        await index.settled()
        return report
    }

    /// The original (and a Live Photo's motion) back into Photos, with date, place, favorite and albums as before.
    /// The record then points at the new Photos item; it keeps its ID, so analysis, people and albums stay.
    private static func putBack(_ r: BackupRecord) async -> Bool {
        guard let s = r.snapshot,
              let original = try? await MediaSource.shared.namedOriginal(r.assetID, edited: false) else { return false }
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
              let a = PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject
        else { return false }
        // the same bytes as in Drime: backed up and proven, nothing to upload again
        var back = r
        back.localID = lid
        back.freed = false
        back.snapshot = nil
        back.standIn = nil; back.standInSize = nil
        back.modified = (a.modificationDate ?? Date()).timeIntervalSince1970
        Ledger.shared.remove(local: r.localID)
        Ledger.shared.save(back)
        OfflineStore.shared.remove(r.assetID)   // Photos has the item again: no second copy of its previews
        return true
    }

    private final class NewAsset: @unchecked Sendable { var lid: String? }
}
