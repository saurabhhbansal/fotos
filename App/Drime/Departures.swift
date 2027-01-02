import Foundation
import Photos

/// The second half of a deletion: the files in Drime follow the photos that left Photos. At once, or when Drime can be reached again.
@MainActor
enum Departures {
    /// iOS is asking about these, or Drime is being told right now
    private static var busy = Set<String>()
    private static var running: Task<Void, Never>?

    /// At the start, when the app comes back and after each look at the library: what an end of the app or a lost connection has left open
    static func resume() {
        FreeUp.settle()
        Task { await finish(); await GalleryDeletions.shared.look() }
    }

    /// Everything the app has started to delete and not finished. Until then it is shown nowhere.
    static func finish() async {
        // (one that runs may have begun before Drime could be reached, or before the last of them was written down)
        while let r = running { await r.value }
        guard !Ledger.shared.departures.isEmpty, PhotoAccess.full, PhotoIndex.shared.ready, DrimeAPI.shared.isConnected else { return }
        let t = Task { await finishAll(); running = nil }
        running = t
        await t.value
    }
    private static func finishAll() async {
        for d in Ledger.shared.departures.values.sorted(by: { ($0.at, $0.id) < ($1.at, $1.id) }) where !busy.contains(d.id) {
            let due = d.due(present: present(d.items.flatMap(\.photos)))
            do {
                if !due.isEmpty { try await tellDrime(due) }
                Ledger.shared.remove(departure: d.id)
                Log.note("delete: \(due.count) of \(d.items.count) items finished later")
            } catch {
                Log.note("delete: \(due.count) items still wait for Drime (\((error as NSError).code))")
                return
            }
        }
        PhotoIndex.shared.ledgerChanged()
    }

    /// Photos first, then Drime. iOS' prompt comes before anything else: cancelling it leaves everything as it is.
    static func carryOut(_ items: [Departure.Item], remove assets: [PHAsset]) async throws {
        var d = Departure(id: UUID().uuidString, at: Date().timeIntervalSince1970, items: items)
        busy.insert(d.id)
        defer { busy.remove(d.id) }
        let ledger = Ledger.shared
        if !assets.isEmpty {
            ledger.save(d)
            do { try await FreeUp.deleteFromLibrary(assets) } catch { ledger.remove(departure: d.id); throw error }
            d.removed = true
            ledger.save(d)
            ledger.tookAway()
        }
        do { try await tellDrime(items) } catch {
            Log.note("delete: Drime did not take it (\((error as NSError).code))")
            guard !assets.isEmpty else { throw Actions.DeleteFailure.unconfirmed }
            PhotoIndex.shared.rebuild()
            throw Actions.DeleteFailure.later
        }
        ledger.remove(departure: d.id)
    }

    /// Duplicates in Photos share one file in Drime: it stays as long as another item needs it.
    static func free(_ items: [Departure.Item]) -> [Int64] {
        Set(items.flatMap(\.files)).subtracting(needed(without: items.flatMap(\.records))).subtracting([0]).sorted()
    }
    /// What the photos other than these records need in Drime
    static func needed(without records: [String]) -> Set<Int64> {
        let going = Set(records)
        var needed = Set<Int64>()
        for r in Ledger.shared.records.values where !going.contains(r.localID) && (r.freed || PhotoIndex.shared.id(forLocal: r.localID) != nil) {
            needed.formUnion(r.entries)
        }
        return needed
    }

    private static func tellDrime(_ items: [Departure.Item]) async throws {
        let ledger = Ledger.shared, files = free(items)
        let records = items.flatMap(\.records).compactMap { ledger.record(local: $0) }
        // Recovered in Drime, a hidden photo comes back as a file of its own there, and what was only taken for the same photo stays behind as
        // such: still hidden. (Not the files a duplicate in the library needs: that one is not hidden.)
        let hidden = Set(items.flatMap(\.hidden)).subtracting(needed(without: items.flatMap(\.records)).map(HiddenRules.cloudID)).filter { $0.hasPrefix("drime-") }
        if !hidden.isEmpty {
            for id in hidden { ledger.setHidden(id, true) }
            HiddenSync.changed()
        }
        // recovered in Photos, they get their files back (`GalleryDeletions.recover`)
        let moment = Date().timeIntervalSince1970
        let kept = items.flatMap { i in i.photos.isEmpty ? [] : i.records.compactMap { l in
            ledger.record(local: l).map { Vanished(id: l, photos: i.photos, smallCopy: $0.freed, noticed: moment, record: $0, trashed: moment) }
        } }
        try await DrimeAPI.within(max(60, Double(files.count) / 10)) { try await DrimeNow.trash(files) }
        // the other clouds of the library move their copies to the trash, too (written down before the ledger forgets the photos)
        Clouds.shared.deleted(records.map(\.assetID) + files.map(HiddenRules.cloudID))
        // Keep the ledger intact until Drime confirms, including any newer backup made while waiting.
        for r in records where ledger.record(local: r.localID) == r { ledger.remove(local: r.localID) }
        ledger.removeCloud(files)
        ledger.together { for v in kept { ledger.save(v) } }
        PhotoIndex.shared.rebuildSoon(after: 0.2)
    }

    private static func present(_ lids: [String]) -> Set<String> {
        var out = Set<String>()
        guard !lids.isEmpty else { return out }
        PHAsset.fetchAssets(withLocalIdentifiers: lids, options: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in out.insert(a.localIdentifier) }
        return out
    }
}
