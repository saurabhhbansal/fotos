import CoreLocation
import Photos

/// Date and place of photos whose original is only in Drime: Drime is told first, and what this device knows of them follows. So the photo
/// is found again under its new date after a reinstall, and its small copy in Photos says the same.
extension Actions {
    /// Some could not be changed; the others were.
    struct NotAdjusted: LocalizedError {
        let count: Int, of: Int
        var errorDescription: String? {
            of == 1 ? "Couldn’t change this photo in Drime. Try again when Drime can be reached." : "\(count) of \(of) couldn’t be changed in Drime. Try again when Drime can be reached."
        }
    }

    /// `date` gets the item's offset from GMT, `place`: nil = stays, .some(nil) = none
    static func adjust(_ items: [CatalogItem], date: (CatalogItem) -> Date?, place: CLLocation??) async throws {
        var failed = 0, moved: [(item: CatalogItem, taken: Date?, place: CLLocation??)] = []
        var open = items.map { (item: $0, taken: date($0)) }.filter { $0.taken != nil || place != nil }[...]
        let all = open.count
        while !open.isEmpty {
            try Task.checkCancellation()
            let some = open.prefix(4)
            open = open.dropFirst(4)
            await withTaskGroup(of: (Int, Bool).self) { g in
                for (n, x) in zip(some.indices, some) { g.addTask { @MainActor in (n, await tell(x.item, taken: x.taken, place: place)) } }
                for await (n, ok) in g { if ok { moved.append((some[n].item, some[n].taken, place)) } else { failed += 1 } }
            }
        }
        if !moved.isEmpty {
            AndroidNotes.shared.moved(moved)
            LocalServer.shared.forget(moved.map(\.item.asset.id))
            let copies = Dictionary(moved.flatMap { m in ([m.item.standIn].compactMap { $0 } + m.item.copies).map { ($0, m.taken) } }, uniquingKeysWith: { a, _ in a })
            if !copies.isEmpty {
                let found = PHAsset.fetchAssets(withLocalIdentifiers: Array(copies.keys), options: PhotoIndex.fetchOptions(hidden: true))
                try? await PHPhotoLibrary.shared().performChanges {
                    found.enumerateObjects { a, _, _ in
                        let r = PHAssetChangeRequest(for: a)
                        if let t = copies[a.localIdentifier] ?? nil { r.creationDate = t }
                        if let place { r.location = place }
                    }
                }
            }
            PhotoIndex.shared.rebuildSoon(after: 0.2)
        }
        if failed > 0 { throw NotAdjusted(count: failed, of: all) }
    }

    /// Every file of the photo gets the same date: what belongs together is also told by that.
    private static func tell(_ it: CatalogItem, taken: Date?, place: CLLocation??) async -> Bool {
        let ledger = Ledger.shared, api = DrimeAPI.shared
        var lid: String?
        if case .freed(let l) = it.source { lid = l }
        guard api.isConnected, let main = it.entryID else { return false }
        let motion = it.liveHash.flatMap { h in ledger.cloud.values.first { $0.hash == h }?.entryID }
        let files = Set((lid.flatMap { ledger.record(local: $0) }?.entries ?? []) + it.copyEntries + [main] + [motion].compactMap { $0 }).subtracting([0])
        let when = taken ?? it.taken
        let at: CLLocationCoordinate2D? = if let place { place?.coordinate } else if let la = it.latitude, let lo = it.longitude { .init(latitude: la, longitude: lo) } else { nil }
        // (all of it each time: nobody knows whether Drime keeps what isn't said)
        var exif: [String: Any] = ["DateTimeOriginal": ISO8601DateFormatter().string(from: when)]
        if let at { exif["latitude"] = at.latitude; exif["longitude"] = at.longitude }
        if it.width > 0 { exif["ImageWidth"] = it.width; exif["ImageHeight"] = it.height }
        for f in files.sorted(by: { $0 == main ? false : $1 == main ? true : $0 < $1 }) {      // the photo itself last: then the others have it already
            do { try await api.setMetadata(f, lastModified: taken.map { Int64($0.timeIntervalSince1970 * 1000) }, exif: exif, livePhotoCID: nil) }
            catch DrimeError.http(404, _) where f != main {} catch DrimeError.http(403, _) where f != main {} catch {
                Log.note("adjust: Drime did not take it (\((error as NSError).code))")
                return false
            }
        }
        ledger.together {
            if let lid, var r = ledger.record(local: lid) {
                r.snapshot?.date = when
                if place != nil { r.snapshot?.latitude = at?.latitude; r.snapshot?.longitude = at?.longitude }
                ledger.save(r)
            } else if place != nil {
                ledger.updateExtra(it.asset.id) { $0.place = at.map { [$0.latitude, $0.longitude] } }
            }
            if taken != nil { for f in files { if var c = ledger.cloud[f] { c.captured = when; c.dated = true; ledger.addCloud(c) } } }
        }
        return true
    }
}
