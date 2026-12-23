import Foundation
import Photos
import CoreLocation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Hiding belongs to this app, not to Apple's Photos.
///
/// Apple's Hidden album is locked behind Face ID and other apps can no longer read what is in it, so a photo hidden
/// there would vanish from this app too. Instead a hidden photo leaves the Photos library: it is backed up first
/// (if it was not yet), Drime proves it holds the same bytes, its previews stay in the app, and only then is it
/// removed from Photos (iOS asks; "Recently Deleted" keeps it 30 days). From then on it is a Drime item with the
/// app's own hidden flag, shown only in the app's Hidden album (behind Face ID). No compressed copy is put back.
/// That goes for every kind of photo: of a burst, a RAW + JPEG or an edited photo Drime first gets all files (`PhotoParts`).
/// Unhiding makes it a photo like any other: the Optimize setting decides whether its original goes back onto the
/// iPhone (with all its files) or stays in Drime with a compressed copy in Photos. Nothing of having been hidden is left,
/// so it can be hidden and shown again any number of times. The hidden list is also kept in Drime (`HiddenSync`), so a
/// reinstall finds it hidden again.
///
/// Nothing is removed that is not proven in Drime: an item that cannot be backed up or proven now is hidden in this
/// app right away and stays in Photos until a later try (`finishPending`) succeeds.
///
/// Many photos take a while (each is proven on its own), so they leave Photos in parts of `batch`: iOS asks
/// once per part, and whatever was removed or proven by then is done, also when the app is closed. It goes on by itself
/// the next time the app is in front (`resume`), except after "Don't Allow".
@MainActor
enum PrivateHide {
    /// Hidden here, on the way out of Photos: what the Hidden album and the library say about it.
    @MainActor @Observable
    final class Progress {
        static let shared = Progress()
        fileprivate(set) var done = 0
        fileprivate(set) var total = 0
        var running: Bool { total > 0 }
        /// Hidden here but still in Photos, after the last try
        fileprivate(set) var waiting = 0
        fileprivate func start(_ n: Int) { done = 0; total = n; BackupEngine.shared.keepAwake() }
        fileprivate func end() { done = 0; total = 0; BackupEngine.shared.keepAwake() }
    }
    struct Report {
        var removed = 0, waiting = 0
        var restored = 0, notRestored = 0
        /// Back in Photos, but iOS did not take the edit yet (`retryEdits`)
        var unedited = 0
        /// "Don't Allow": not asked again before somebody opens Hidden
        var declined = false
        /// Ready to leave Photos, but the app was not in front, where iOS can ask
        var postponed = false
        /// Of those: proven in Drime, only iOS' question is missing
        var ready = 0
        /// Drime can't be reached: the rest would fail, too
        var stopped = false
    }

    // MARK: Hide

    /// `flagged`: called once the photos are hidden in the app, with how many now have to leave Photos.
    static func hide(_ ids: [String], flagged: (Int) -> Void = { _ in }) async -> Report {
        let index = PhotoIndex.shared
        let items = ids.compactMap { index.ownItem($0) }
        // hidden in this app at once, whatever happens to the Photos copy below
        let gone = Set(items.map(\.asset.id)).union(burstMates(of: items))
        Ledger.shared.together { for id in gone { Ledger.shared.setHidden(id, true) } }
        LaunchSnapshot.forget(gone)
        WidgetFeeder.remove(gone)
        index.rebuild()
        flagged(items.filter(inPhotos).count)
        if items.count >= large { HiddenSync.changed() }   // the list in Drime must not wait for all of them
        let report = await finish(items)
        HiddenSync.changed()
        index.rebuild()
        await index.settled()
        return report
    }

    /// Items hidden here that are still in Photos (not provable at the time, or hidden in Apple's Photos while it
    /// was unlocked): tries again. Called when the Hidden album opens.
    /// Goes on when the page is left: only ending the app stops it. One that is running already is enough.
    @discardableResult
    static func finishPending() async -> Report {
        if let run { return await run.value }
        guard !finishing else { return Report() }
        let t = Task { await finishAllPending() }
        run = t
        defer { run = nil }
        return await t.value
    }
    private static var run: Task<Report, Never>?
    /// iOS ends the time it gave at night
    static func stop() { run?.cancel() }

    /// The app is in front (or iOS gives it time at night): what an earlier run did not get to. Large numbers need more
    /// time than somebody keeps the app open. Not after "Don't Allow", and not over and over for photos that can't leave.
    /// `tell`: many are about to leave, how many.
    static func resume(tell: @escaping (Int) -> Void = { _ in }) async {
        let net = Connectivity.shared, d = UserDefaults.standard
        // right after a start the library is still being read
        for _ in 0..<120 where !PhotoIndex.shared.ready || !net.checked { try? await Task.sleep(for: .milliseconds(500)); if Task.isCancelled { return } }
        guard DrimeAPI.shared.isConnected, PhotoIndex.shared.ready, !finishing, run == nil, net.checked, !net.serverOffline,
              net.onWiFi && !net.expensive && !net.constrained || (!BackupEngine.shared.wifiOnly && !net.constrained),
              d.object(forKey: "hidden.unfinished") as? Bool ?? true,   // unknown: from a version that did not go on
              postponed || lastRun.map({ Date().timeIntervalSince($0) > 600 }) ?? true else { return }
        await PhotoIndex.shared.settled()
        let n = pending.count
        if n >= large, UIApplication.shared.applicationState == .active { tell(n) }
        await finishPending()
    }
    static var lastRun: Date?
    private static var postponed = false

    private static var pending: [CatalogItem] { PhotoIndex.shared.hiddenIDs.compactMap { PhotoIndex.shared.item($0) }.filter(inPhotos) }
    private static func inPhotos(_ it: CatalogItem) -> Bool { it.isLocal || it.standIn != nil }
    /// From this many on the app shows how far it is
    static var large = 20
    /// Photos that leave Photos with one question of iOS
    static var batch = 200

    private static func finishAllPending() async -> Report {
        let index = PhotoIndex.shared
        await index.settled()
        let pending = Self.pending
        guard !pending.isEmpty else {
            Progress.shared.waiting = 0
            UserDefaults.standard.set(false, forKey: "hidden.unfinished")
            return Report()
        }
        let all = Set(pending.map(\.asset.id)).union(burstMates(of: pending))
        Ledger.shared.together { for id in all { Ledger.shared.setHidden(id, true) } }
        let report = await finish(pending)
        HiddenSync.changed()   // items backed up just now can be listed in Drime's hidden list
        if report.removed > 0 { index.rebuild(); await index.settled() }
        return report
    }

    /// Photos can show several frames of one burst (the ones picked by hand), and other ones later. A burst is hidden, shown
    /// and removed as one: these are the IDs any of its frames has or would have.
    private static func burstMates(of items: [CatalogItem]) -> Set<String> {
        let bursts = Set(photos(items.compactMap(\.localID)).compactMap(\.burstIdentifier))
        return Set(bursts.flatMap(PhotoParts.burst).map { PhotoIndex.shared.id(forLocal: $0.localIdentifier) ?? PhotoIndex.assetID(forLocal: $0.localIdentifier) })
    }

    private static func finish(_ items: [CatalogItem]) async -> Report {
        // one at a time: Hidden opened while a hide is still uploading would ask iOS for the same photos twice
        while finishing { try? await Task.sleep(for: .milliseconds(200)); if Task.isCancelled { return Report(waiting: items.count) } }
        finishing = true
        let time = BackgroundTime.begin("hide"), progress = Progress.shared
        defer { finishing = false; lastRun = Date(); progress.end(); time.end() }
        // the quick ones first: freed already, then in Drime already, then those still to be uploaded
        let known = Ledger.shared
        func rank(_ it: CatalogItem) -> Int {
            guard it.isLocal else { return 0 }
            if let l = it.localID, slow.contains(l) { return 4 }
            return it.localID.flatMap { known.record(local: $0) }?.verified == true ? 1 : known.record(asset: it.asset.id) != nil ? 2 : 3
        }
        let ranked = items.filter(inPhotos).map { (rank($0), $0) }.sorted { $0.0 < $1.0 }, list = ranked.map(\.1)
        let quick = ranked.prefix { $0.0 <= 1 }.count
        if !list.isEmpty { UserDefaults.standard.set(true, forKey: "hidden.unfinished") }
        if list.count >= large { progress.start(list.count); LongWork.shared.begin(list.count) }
        let listed = await listing(list)
        var report = Report(), at = 0
        while at < list.count {
            // the question for the part before is closing: until then uploads would be handed to iOS
            if at > 0 { _ = await inFront() }
            // those proven before are ready in a moment: more of them with one question
            let size = max(batch, min(quick - at, batch * 5))
            let part = Array(list[at..<min(list.count, at + size)])
            let base = at
            let r = await finish(part, of: items, listed: listed) { n in if progress.running { progress.done = max(progress.done, min(list.count, base + n)) } }
            at += part.count
            report.removed += r.removed; report.waiting += r.waiting; report.ready += r.ready
            report.postponed = report.postponed || r.postponed
            if r.declined || r.stopped || Task.isCancelled {
                report.declined = r.declined; report.stopped = r.stopped
                report.waiting += list.count - at
                break
            }
            if r.removed > 0, at < list.count { PhotoIndex.shared.rebuild() }
        }
        if !list.isEmpty {
            postponed = report.postponed || Task.isCancelled
            progress.waiting = report.waiting
            if report.postponed { Notices.hiddenReady(report.ready) }
            UserDefaults.standard.set(report.waiting > 0 && !report.declined, forKey: "hidden.unfinished")
            Log.note("hide: \(list.count) items, \(report.removed) removed, \(report.waiting) waiting\(report.declined ? ", declined" : "")\(report.stopped ? ", stopped" : "")\(report.postponed ? ", postponed" : "")")
        }
        await PhotoParts.tidy()   // shown again while its files were on their way
        return report
    }

    /// Runs `work` for all of `list`, a few at a time (most of it is waiting for Drime).
    private static func each<T: Sendable>(_ list: [T], atOnce: Int = 5, _ work: @escaping @MainActor (T) async -> Void) async {
        await withTaskGroup(of: Void.self) { g in
            var next = 0
            func start() {
                guard next < list.count, !Task.isCancelled else { return }
                let x = list[next]; next += 1
                g.addTask { await work(x) }
            }
            for _ in 0..<atOnce { start() }
            while await g.next() != nil { start() }
        }
    }

    /// iOS asks only over an app that is in front. true: it is.
    private static func inFront() async -> Bool {
        for _ in 0..<300 where UIApplication.shared.applicationState == .inactive { try? await Task.sleep(for: .milliseconds(200)) }
        return UIApplication.shared.applicationState == .active
    }

    /// What a burst was made of when its files went to Drime
    private struct Whole {
        var others: [PHAsset] = []
        var state: [String: Date?] { Dictionary(uniqueKeysWithValues: others.map { ($0.localIdentifier, $0.modificationDate) }) }
    }

    /// One part. `all`: everything that is being hidden (for further copies of the same photos).
    /// `listed`: what Drime has listed a moment ago (entry → SHA-256).
    private static func finish(_ items: [CatalogItem], of all: [CatalogItem], listed: [Int64: String], step: @escaping @MainActor (Int) -> Void) async -> Report {
        var report = Report()
        let ledger = Ledger.shared
        // a burst is one photo, whichever of its frames were chosen
        var wholes: [String: Whole] = [:]
        for a in photos(items.compactMap(\.localID)) {
            guard let w = PhotoParts.whole(a) else { report.waiting += 1; continue }
            wholes[w.photo.localIdentifier] = Whole(others: w.others)
        }
        let local = Array(wholes.keys)
        if local.contains(where: { PhotoIndex.shared.id(forLocal: $0) == nil }) { PhotoIndex.shared.rebuild(); await PhotoIndex.shared.settled() }
        let freed = items.filter { !$0.isLocal && $0.standIn != nil }
        guard !local.isEmpty || !freed.isEmpty else { return report }
        // what lies in Drime's trash is no backup: it is deleted there after a while (asked again right before the removal)
        guard let trashed = await inTrash() else {
            report.waiting += local.count + freed.count
            report.stopped = true
            return report
        }
        let count = Count()
        func settled(_ lid: String, _ ok: Bool) async {
            if !ok, Task.isCancelled { return }   // iOS wants its time back: nothing wrong with this one
            if ok { count.proven.insert(lid); count.missed = 0; slow.remove(lid) } else { slow.insert(lid); count.missed += 1 }
            count.done += 1; step(count.done)
            // several in a row: is it them, or is Drime out of reach?
            if !ok, count.missed % 5 == 0, await inTrash() == nil { count.stopped = true }
        }

        // 1. originals in Photos: in Drime (now, if needed) and proven there with every file, previews kept.
        // Each on its own: one that can't be read or proven now is left for later and holds up nobody.
        var originals: [PHAsset] = []
        let going = photos(local)
        await each(going) { a in
            guard !count.stopped else { return }
            let lid = a.localIdentifier
            guard BackupEngine.shared.currentVersionBackedUp(a) else { count.send.append(a); return }
            switch await FreeUp.shared.prove(a, trashed: trashed, listed: listed) {
            case .proven: await settled(lid, await sendParts(a, wholes[lid]?.others ?? [], trashed))
            case .unknown: await settled(lid, false)
            case .missing: count.send.append(a)
            }
        }
        await each(count.send, atOnce: BackupEngine.parallelUploads) { a in
            guard !count.stopped else { return }
            let lid = a.localIdentifier, engine = BackupEngine.shared
            var proof = FreeUp.Proof.missing
            if !engine.currentVersionBackedUp(a) {
                guard await engine.backUpNow([lid]).contains(lid) else { await settled(lid, false); return }
                proof = await FreeUp.shared.prove(a, trashed: trashed)
            }
            // the file is gone from Drime although it was backed up once, or Drime has it in another form only:
            // upload the original, then prove it
            if proof == .missing, await engine.backUpAgain(a) { proof = await FreeUp.shared.prove(a, trashed: trashed) }
            guard proof == .proven else { await settled(lid, false); return }
            await settled(lid, await sendParts(a, wholes[lid]?.others ?? [], trashed))
        }
        UserDefaults.standard.set(Array(slow), forKey: "hidden.slow")
        if count.stopped {
            report.waiting = local.count + freed.count; report.stopped = true
            return report
        }
        originals = going.filter { count.proven.contains($0.localIdentifier) }
        report.waiting += going.count - originals.count
        // 2. freed items' compressed copies: Drime still holds the original, and the previews move back into the app
        var copies: [(record: BackupRecord, copy: PHAsset)] = []
        let there = Dictionary(photos(freed.compactMap(\.standIn)).map { ($0.localIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
        await each(freed) { it in
            if let r = ledger.record(asset: it.asset.id), it.standIn.flatMap({ there[$0] }) != nil,
               await FreeUp.originalHeld(r, trashed: trashed), await keepPreviews(it.asset.id) { count.held[it.asset.id] = r }
            count.done += 1; step(count.done)
        }
        for it in freed {
            guard let copy = it.standIn.flatMap({ there[$0] }) else { continue }
            if let r = count.held[it.asset.id] { copies.append((r, copy)) } else { report.waiting += 1 }
        }
        step(items.count)
        guard !originals.isEmpty || !copies.isEmpty else { return report }
        // proven, and that is noted: the next run only asks Drime once more
        guard await inFront() else {
            report.waiting += originals.count + copies.count; report.postponed = true; report.ready = originals.count + copies.count
            return report
        }
        // deleted in Drime while the others were on their way?
        guard let now = await inTrash() else {
            report.waiting += originals.count + copies.count; report.stopped = true
            return report
        }
        func held(_ r: BackupRecord?) -> Bool {
            r.map { BackupRules.stillInDrime([$0.entryID, $0.liveEntryID, $0.editedEntryID] + ($0.files ?? []).map(\.entry), trashed: now) } ?? false
        }
        let before = originals.count + copies.count
        originals.removeAll { !held(ledger.record(local: $0.localIdentifier)) }
        copies.removeAll { !held(ledger.record(local: $0.record.localID)) }
        report.waiting += before - originals.count - copies.count

        // All this can take minutes: shown again, or edited, meanwhile → it stays.
        let checked = Set(originals.map(\.localIdentifier))
        originals = photos(Array(checked)).filter { a in
            guard let r = ledger.record(local: a.localIdentifier), ledger.isHidden(r) || a.isHidden else { return false }
            guard BackupEngine.shared.currentVersionBackedUp(a), let was = wholes[a.localIdentifier], let w = PhotoParts.whole(a),
                  w.photo.localIdentifier == a.localIdentifier, Whole(others: w.others).state == was.state else { report.waiting += 1; return false }
            return true
        }
        copies.removeAll { !(ledger.isHidden($0.record) || $0.copy.isHidden) }
        guard !originals.isEmpty || !copies.isEmpty else { return report }

        for (n, a) in originals.enumerated() {
            if n % 8 == 7 { await Task.yield() }   // Photos is asked about each: the screen goes on in between
            guard var r = ledger.record(local: a.localIdentifier) else { continue }
            // noted before the removal: if iOS ends the app right after it, the next start still knows the photo
            // (`HiddenRules.leftUnnoted`); as long as it is in Photos this changes nothing
            r.snapshot = FreeUp.snapshot(a, r)
            r.nameInPhotos = PhotoIndex.originalName(a)
            if let b = a.burstIdentifier { r.burstIDs = [r.burstIDs?.first ?? b] + (r.burstIDs?.first ?? b == b ? [] : [b]) }
            ledger.save(r)
            // while it was in Photos, Photos had the say; from here on the app keeps it
            if ledger.extra(r.assetID).favorite != nil { ledger.updateExtra(r.assetID) { $0.favorite = nil } }
        }
        // shown again in that moment
        originals.removeAll { a in !a.isHidden && ledger.record(local: a.localIdentifier).map { !ledger.isHidden($0) } ?? true }
        guard !originals.isEmpty || !copies.isEmpty else { return report }

        // 3. further compressed copies of these photos (left by an earlier run): they go with the original or the first
        // copy, never on their own – whatever could not be proven above keeps them
        let leaving = Set(originals.map(\.localIdentifier) + copies.map(\.record.localID))
        let extra = photos(all.filter { it in
            leaving.contains(it.localID ?? ledger.record(asset: it.asset.id)?.localID ?? "")
        }.flatMap(\.copies)).filter { ledger.isStandIn($0.localIdentifier) }
        let frames = originals.flatMap { wholes[$0.localIdentifier]?.others ?? [] }
        // other iPhones must not take the frames and the RAW for photos of their own
        if originals.contains(where: { ledger.record(local: $0.localIdentifier)?.files != nil }) { HiddenSync.changed() }
        // one prompt from iOS for all of them
        do {
            try await FreeUp.deleteFromLibrary(originals + frames + copies.map(\.copy) + extra)
        } catch {
            report.waiting += originals.count + copies.count   // "Don't Allow": hidden here, still in Photos
            report.declined = true
            return report
        }
        ledger.together {
            for a in originals {
                guard var r = ledger.record(local: a.localIdentifier) else { continue }
                r.freed = true
                r.standIn = nil; r.standInSize = nil
                // frames that Photos showed as photos of their own were backed up, too: part of this one now
                for f in wholes[a.localIdentifier]?.others ?? [] {
                    let own = ledger.record(local: f.localIdentifier), id = own?.assetID ?? PhotoIndex.assetID(forLocal: f.localIdentifier)
                    if id != r.assetID, ledger.extras[id] != nil { ledger.updateExtra(id) { $0 = ItemExtra() } }
                    guard let own else { continue }
                    r.alternates = Array(Set((r.alternates ?? []) + own.entries).subtracting([r.entryID])).sorted()
                    OfflineStore.shared.remove(own.assetID)
                    ledger.remove(local: own.localID)
                }
                ledger.save(r)
                report.removed += 1
            }
            for (old, _) in copies {
                guard var r = ledger.record(local: old.localID) else { continue }
                r.standIn = nil; r.standInSize = nil
                ledger.save(r)
                report.removed += 1
            }
        }
        return report
    }
    private static var finishing = false
    @MainActor private final class Count {
        var done = 0, missed = 0, stopped = false
        var proven = Set<String>(), send: [PHAsset] = [], held: [String: BackupRecord] = [:]
    }
    /// Could not be proven the last time: these come last, so they never keep the others waiting (localIdentifiers)
    private static var slow = Set(UserDefaults.standard.stringArray(forKey: "hidden.slow") ?? [])

    /// Many were proven before (the app was closed before iOS asked): Drime lists its files once instead of being asked
    /// about each photo again. Empty: not possible now, then each is asked about.
    private static func listing(_ items: [CatalogItem]) async -> [Int64: String] {
        guard items.count(where: { $0.localID.flatMap { Ledger.shared.record(local: $0) }?.proven != nil }) >= large else { return [:] }
        await BackupEngine.shared.openLayout()
        guard DrimeLayout.shared.root != nil,
              let files = try? await DrimeAPI.within(180, { try await DrimeLayout.shared.listLibrary() }) else { return [:] }
        return Dictionary(files.compactMap { f in f.fileHash.map { (f.entryID, $0) } }, uniquingKeysWith: { a, _ in a })
    }

    /// Everything in Drime's trash. nil: Drime can't be reached.
    private static func inTrash() async -> Set<Int64>? {
        (try? await DrimeAPI.within(120) { try await DrimeAPI.shared.trashedMedia(all: true) }).map { Set($0.map(\.id)) }
    }

    /// The files of this photo that the backup leaves out go to Drime. true: Drime has proven to hold every one of them.
    private static func sendParts(_ a: PHAsset, _ others: [PHAsset], _ trashed: Set<Int64>) async -> Bool {
        var bad = Set<Int64>()
        for _ in 0..<2 {
            do { try await BackupEngine.shared.backUpParts(a, others: others, trashed: trashed.union(bad)) } catch {
                Log.note("hide: not all files in Drime – \(error.localizedDescription)")
                return false
            }
            guard let r = Ledger.shared.record(local: a.localIdentifier) else { return false }
            guard r.files != nil else { return true }   // the backup has everything
            guard let missing = await PhotoParts.unproven(r, trashed: trashed) else { return false }
            if missing.isEmpty { return true }
            bad = missing   // gone from Drime, though it said it has them: sent again
        }
        return false
    }

    private static func photos(_ lids: [String]) -> [PHAsset] {
        guard !lids.isEmpty else { return [] }
        var out: [PHAsset] = []
        let o = PhotoIndex.fetchOptions(hidden: true)
        o.includeAllBurstAssets = true   // Photos may show another frame of the burst by now
        PHAsset.fetchAssets(withLocalIdentifiers: lids, options: o).enumerateObjects { a, _, _ in out.append(a) }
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
    /// a compressed copy (edits included) goes into Photos now; otherwise the photo goes back onto the iPhone with all
    /// its files. Bursts and RAW + JPEG always do (Optimize leaves them alone). Edited videos and Live Photos hidden by an
    /// earlier version keep the compressed copy (Drime does not have what their edit is made of).
    /// What Drime can't deliver now gets its compressed copy with the next offline sync, as for Free Up Space.
    static func unhide(_ ids: [String]) async -> Report {
        var report = Report()
        let index = PhotoIndex.shared
        let items = ids.compactMap { index.item($0) }
        let mates = burstMates(of: items)
        Ledger.shared.together {
            for id in mates where Ledger.shared.extra(id).hidden == true { Ledger.shared.setHidden(id, false) }
            for it in items {
                // also under the photo's other IDs (it came back to the iPhone under a new identifier, or was listed as a
                // file in Drime before); only where there is a flag, so the ledger does not fill with rows
                Ledger.shared.setHidden(it.asset.id, false)
                for id in knownIDs(of: it) where Ledger.shared.extra(id).hidden == true { Ledger.shared.setHidden(id, false) }
            }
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
            // (asked for twice in a row: it is on its way)
            guard var r = Ledger.shared.record(asset: it.asset.id), r.freed, r.standIn == nil, r.snapshot != nil,
                  returning.insert(r.localID).inserted else { continue }
            defer { returning.remove(r.localID) }
            // it may have been made a favorite, or none, while it was hidden
            r.snapshot?.favorite = it.asset.isFavorite
            Ledger.shared.save(r)
            Ledger.shared.updateExtra(r.assetID) { $0.favorite = nil }
            guard let s = r.snapshot else { continue }
            let types = Set((r.files ?? []).map(\.type))
            let editKeepsCopy = r.editedEntryHash != nil && (s.live || s.isVideo) && !types.contains(PhotoFile.Kind.edit)
            let always = r.frames != nil || types.contains(PhotoFile.Kind.rawPhoto)
            if editKeepsCopy || (!always && OptimizeStorage.shared.wouldFree(taken: s.date, favorite: s.favorite)) {
                copies.insert(r.localID)
            } else if let edited = await putBack(r) {
                report.restored += 1
                if !edited { report.unedited += 1 }
            } else {
                copies.insert(r.localID)
            }
        }
        // never left Photos ("Don't Allow", Drime out of reach): what was noted for the removal goes, too
        for it in items {
            guard it.isLocal, var r = Ledger.shared.record(asset: it.asset.id), !r.freed, r.snapshot != nil || r.nameInPhotos != nil else { continue }
            r.snapshot = nil; r.nameInPhotos = nil
            Ledger.shared.save(r)
        }
        if !finishing { await PhotoParts.tidy() }
        if !copies.isEmpty {
            await StandIn.migrate(limit: copies.count, videos: true, only: copies)
            report.notRestored = copies.filter { Ledger.shared.record(local: $0)?.standIn == nil }.count
        }
        HiddenSync.changed()
        index.rebuild()
        await index.settled()
        return report
    }

    private static var returning: Set<String> = []

    /// The photo back into Photos, made from all its files, with date, place, favorite and albums as before; a burst with
    /// all its frames. An edit that Drime only has the result of is applied on top (revertible in Photos). The record then
    /// points at the new Photos item; it keeps its ID, so analysis, people, caption and albums stay.
    /// nil: not put back. false: put back, but iOS did not take the edit; it is tried again (`retryEdits`).
    private static func putBack(_ r: BackupRecord) async -> Bool? {
        guard let s = r.snapshot else { return nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("original-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func sha(_ e: Int64?) -> String? { r.proven?.first { $0.entry == e }?.sha ?? (e == r.entryID && r.alternateOnly != true ? r.sha256 : nil) }
        let name = r.nameInPhotos.flatMap { $0.isEmpty ? nil : $0 } ?? r.name
        let files = r.files ?? []

        // everything from Drime first: nothing is made of half a photo
        guard case .file(let main) = await PhotoParts.fetch(r.entryHash, sha: sha(r.entryID), name: name, in: dir) else { return nil }
        var photo = PhotoParts.Made(files: [(s.isVideo ? PhotoFile.Kind.video : PhotoFile.Kind.photo, main, name)],
                                    about: PhotoFrame(date: s.date, latitude: s.latitude, longitude: s.longitude, favorite: s.favorite, albums: s.albums))
        if s.live, let hash = r.liveEntryHash {
            let n = (name as NSString).deletingPathExtension + ".MOV"
            guard case .file(let f) = await PhotoParts.fetch(hash, sha: sha(r.liveEntryID), name: n, in: dir) else { return nil }
            photo.files.append((PhotoFile.Kind.motion, f, n))
        } else if s.live { return nil }
        var rendition: URL?
        if let hash = r.editedEntryHash {
            let n = s.isVideo ? "FullSizeRender.mov" : "FullSizeRender." + (Ledger.shared.cloud[r.editedEntryID ?? 0]?.ext ?? "jpg")
            guard case .file(let f) = await PhotoParts.fetch(hash, sha: sha(r.editedEntryID), name: n, in: dir) else { return nil }
            rendition = f
        }
        var made = [photo] + (r.frames ?? []).map { PhotoParts.Made(about: $0) }
        for f in files where f.entry != 0 && made.indices.contains(f.frame) {
            switch await PhotoParts.fetch(f.hash, sha: f.sha, name: f.name, in: dir) {
            case .file(let u): made[f.frame].files.append((f.type, u, f.name))
            case .missing: Log.note("unhide: a file of type \(f.type) is gone from Drime")   // deleted there for good: without it
            case .notNow: return nil
            }
        }
        // how the edit was made, and its result: as it was. Else the result is applied to the photo below.
        if let rendition {
            if made[0].files.contains(where: { $0.type == PhotoFile.Kind.edit }) {
                made[0].files.append((s.isVideo ? PhotoFile.Kind.editedVideo : PhotoFile.Kind.editedPhoto, rendition, rendition.lastPathComponent))
            } else if s.isVideo || s.live { return nil }
            else { made[0].files.removeAll { PhotoFile.edits.contains($0.type) } }
        }
        if let ids = r.burstIDs { await PhotoParts.renew(made, from: ids) }
        let numbers = made.indices.filter { n in made[n].files.contains { $0.type == PhotoFile.Kind.photo || $0.type == PhotoFile.Kind.video } }
        guard numbers.first == 0, let (lids, withEdit) = await PhotoParts.make(numbers.map { made[$0] }, edit: rendition != nil && (s.isVideo || s.live))
        else { return nil }

        // Photos may need a moment before it lists the new item. Without it here no record would know the photo, and the
        // caller would add a compressed copy beside it.
        var frame = 0, lid = lids[0]
        var found = PhotoParts.photo(lid)
        for _ in 0..<10 where found == nil || (lids.count > 1 && !lids.contains { PhotoParts.photo($0)?.representsBurst == true }) {
            try? await Task.sleep(for: .milliseconds(300)); found = PhotoParts.photo(lid)
        }
        // Photos chose another frame to stand for the burst: that is the photo it shows
        if lids.count > 1, let n = lids.firstIndex(where: { PhotoParts.photo($0)?.representsBurst == true }), n > 0 {
            frame = numbers[n]; lid = lids[n]; found = PhotoParts.photo(lid)
        }
        var editDone = true
        if let rendition, !withEdit {
            editDone = false
            for attempt in 0..<3 where !editDone {
                if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                if let a = photos([lids[0]]).first ?? found { editDone = await applyEdit(rendition, to: a) }
            }
            found = PhotoParts.photo(lid) ?? found
            if !editDone, let hash = r.editedEntryHash {
                Log.note("unhide: edit not applied, tried again later")
                var list = missingEdits; list[lids[0]] = hash; missingEdits = list
            }
        }
        // the same bytes as in Drime: backed up and proven, nothing to upload again
        var back = r.shown(frame)
        back.localID = lid
        if frame > 0, let found, let x = PHAssetResource.assetResources(for: found).first(where: { $0.type == .photo }) { back.size = FreeUp.size(of: [x]) }
        back.freed = false
        back.snapshot = nil
        back.standIn = nil; back.standInSize = nil
        if back.files == nil { back.nameInPhotos = nil }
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
        // the very file, if Photos takes its format: encoded anew, it would lose a little each time
        let type = CGImageSourceCreateWithURL(rendition as CFURL, nil).flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
        if let type, out.supportedRenderedContentTypes.contains(type), let to = try? out.renderedContentURL(for: type),
           (try? Data(contentsOf: rendition).write(to: to)) != nil,
           (try? await PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest(for: a).contentEditingOutput = out })) != nil { return true }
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

    private final class EditInput: @unchecked Sendable { var input: PHContentEditingInput? }
}
