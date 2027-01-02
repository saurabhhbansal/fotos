import Observation
import Photos

/// A photo deleted in Apple's Photos goes to Drime's trash as well (owner, 2 January 2027; docs/devices-format.md, 9). This deletes backups, so:
/// only what Photos' own history names as deleted and the app has not removed itself, never for good, never what another device needs, and
/// with a question when many go at once. Recovered in Photos, its files come back.
@MainActor @Observable
final class GalleryDeletions {
    static let shared = GalleryDeletions()

    /// Deleted in Photos for certain, but the owner is asked first (localIdentifiers of the records)
    private(set) var asking: [String] = []
    /// No longer in Photos, and nobody can say why: deleted before the app followed this, for example. Only by a tap.
    private(set) var missing: [String] = []
    var open: [String] { asking + missing }
    /// The owner said that they go, and Drime hasn't taken them yet
    private(set) var waiting = 0
    /// So many at once that the app asks by itself
    private(set) var many = false
    /// Asked in this run of the app
    var asked = false
    /// Other devices that have not said what they need (an earlier version of the app)
    private(set) var silent: [DeviceEntry] = []

    /// (shorter in the self-test)
    @ObservationIgnored static var pause = GalleryRules.pause
    @ObservationIgnored private var reading = false
    @ObservationIgnored private var settling = false
    /// When Drime was last asked for the lists, and when this device's own one was last compared. (Each look at the library gets here.)
    @ObservationIgnored private var gathered = Date.distantPast
    @ObservationIgnored private var compared = (revision: -1, at: Date.distantPast)
    /// What the last list of this device in Drime says
    @ObservationIgnored private var written: RelianceList?
    /// The list in Drime when it was first read: of an installation or a run before this one
    @ObservationIgnored private var earlier: RelianceList?
    /// Otherwise a photo that isn't in the library may still be on the device. (Changed in the self-test)
    @ObservationIgnored static var seesAll: () -> Bool = { PhotoAccess.full && PhotoIndex.shared.ready }
    /// With the backup off the owner is asked. (The self-test has it off and sends what it needs itself.)
    @ObservationIgnored static var byItself: () -> Bool = { BackupEngine.shared.enabled }
    private enum Key { static let history = "gallery.history", own = "gallery.own", told = "gallery.told" }

    // MARK: What the app removes itself

    /// Before iOS is asked: these are no deletions of the owner.
    static func mine(_ lids: [String]) {
        own.formUnion(lids); removals += 1
    }
    static func finished(_ lids: [String], removed: Bool) {
        removals -= 1
        if !removed { own.subtract(lids) }
    }
    private static var removals = 0
    private static var own: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: Key.own) ?? []) }
        set { UserDefaults.standard.set(newValue.isEmpty ? nil : newValue.sorted(), forKey: Key.own) }
    }

    // MARK: What Photos says

    private struct News: Sendable { let deleted: Set<String>; var back: Set<String> = []; let token: Data? }

    /// Reads Photos' history since the last time. Without full access, and when Photos can't tell any more, it starts afresh: nothing counts.
    func read() async {
        guard !reading else { return }
        reading = true
        defer { reading = false }
        let d = UserDefaults.standard
        guard PhotoAccess.full else { d.removeObject(forKey: Key.history); return }
        let last = d.data(forKey: Key.history)
        let news = await Task.detached(priority: .utility) { Self.history(since: last) }.value
        guard let token = news.token else { return }
        // (the app is asking iOS right now: who removed them is known as soon as that is over)
        guard Self.removals == 0 else { return }
        let ledger = Ledger.shared, own = Self.own
        for var v in ledger.vanished.values where v.back != true && !news.back.isDisjoint(with: v.photos) { v.back = true; ledger.save(v) }
        let deleted = news.deleted.subtracting(own)
        let busy = Set(ledger.departures.values.flatMap(\.items).flatMap(\.records)), now = Date().timeIntervalSince1970
        if !deleted.isEmpty {
            let there = Self.present(Array(deleted))
            var new = 0
            ledger.together {
                for lid in deleted where !there.contains(lid) {
                    let copyOf = ledger.standIns[lid], id = copyOf ?? lid
                    guard let r = ledger.record(local: id), r.freed == (copyOf != nil), r.leaving == nil, !busy.contains(id), ledger.vanished[id] == nil else { continue }
                    ledger.save(Vanished(id: id, photos: [lid], smallCopy: copyOf != nil, noticed: now))
                    new += 1
                }
            }
            if new > 0 { Log.note("gallery: \(new) backed-up photos were deleted in Photos"); PhotoIndex.shared.ledgerChanged() }
        }
        Self.own = own.subtracting(news.deleted).subtracting(Self.present(Array(own)))
        d.set(token, forKey: Key.history)
    }

    nonisolated private static func history(since last: Data?) -> News {
        let library = PHPhotoLibrary.shared()
        func pack(_ t: PHPersistentChangeToken) -> Data? { try? NSKeyedArchiver.archivedData(withRootObject: t, requiringSecureCoding: true) }
        let afresh = News(deleted: [], token: pack(library.currentChangeToken))
        guard let last, let token = try? NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: last) else { return afresh }
        do {
            var deleted = Set<String>(), back = Set<String>(), end = token
            for change in try library.fetchPersistentChanges(since: token) {
                let d = try change.changeDetails(for: .asset)
                // (in this order: recovered, or the same one put in again)
                deleted.formUnion(d.deletedLocalIdentifiers); back.subtract(d.deletedLocalIdentifiers)
                let new = d.insertedLocalIdentifiers.subtracting(d.deletedLocalIdentifiers)
                deleted.subtract(new); back.formUnion(new)
                end = change.changeToken
            }
            return News(deleted: deleted, back: back, token: pack(end))
        } catch {
            Log.note("gallery: Photos has no history from then on (\((error as NSError).code))")
            return afresh
        }
    }

    private static func present(_ lids: [String]) -> Set<String> {
        var out = Set<String>()
        guard !lids.isEmpty else { return out }
        let o = PhotoIndex.fetchOptions(hidden: true)
        o.includeAllBurstAssets = true      // Photos may show another frame of a burst
        PHAsset.fetchAssets(withLocalIdentifiers: lids, options: o).enumerateObjects { a, _, _ in out.insert(a.localIdentifier) }
        return out
    }

    // MARK: What becomes of them

    /// After each look at the library, and when the app comes back
    func look() async {
        guard !settling, PhotoAccess.full, PhotoIndex.shared.ready, DrimeAPI.shared.isConnected, !RestoreOriginals.shared.active else { return }
        settling = true
        defer { settling = false }
        await read()
        recount()
        do {
            try await recover()
            try await settle()
            try await tell()
            freedBefore()
        } catch { Log.note("gallery: later – \((error as NSError).code)") }
        recount()
    }

    /// Recovered in Photos: what had gone to Drime's trash comes back, or the photo is backed up again like a new one.
    private func recover() async throws {
        let ledger = Ledger.shared, all = ledger.vanished.values, now = Date().timeIntervalSince1970
        guard !all.isEmpty else { return }
        let there = Self.present(all.flatMap(\.photos)), leaving = Set(ledger.departures.values.flatMap(\.items).flatMap(\.records))
        var trash: [DrimeEntry]?
        for v in all {
            guard !there.isDisjoint(with: v.photos) || v.back == true && !leaving.contains(v.id) else {
                if let t = v.trashed, now - t > GalleryRules.kept { ledger.remove(vanished: v.id) }
                continue
            }
            guard v.trashed != nil, var r = v.record else { ledger.remove(vanished: v.id); continue }
            // not if it was backed up again already. (The same record is still there: Drime's answer never arrived, and they may be in the trash.)
            let known = ledger.record(local: r.localID)
            if known == nil || known?.entries == r.entries {
                if trash == nil { trash = try await DrimeAPI.shared.inTrash() }
                let files = (trash ?? []).filter { r.entries.contains($0.id) }
                if !files.isEmpty { try await DrimeAPI.shared.restoreWithFreeNames(files) }
                let back = Set(files.map(\.id))
                let complete = try await DrimeNow.look().stillHolds(r.backedUp)
                if ledger.record(local: r.localID) == nil, complete || r.freed {
                    if !complete { r.lost = now }
                    if !r.freed { r.verified = false; r.proven = nil }
                    ledger.save(r)
                }
                Log.note("gallery: recovered in Photos, \(back.count) files back from Drime's trash")
                BackupEngine.shared.invalidateListing()
            }
            ledger.remove(vanished: v.id)
        }
        PhotoIndex.shared.ledgerChanged()
    }

    private func settle() async throws {
        let ledger = Ledger.shared, now = Date().timeIntervalSince1970
        // noted as freed meanwhile (the small copy another device made arrived): nobody deleted it
        for v in ledger.vanished.values where v.trashed == nil && (ledger.record(local: v.id).map { $0.freed != v.smallCopy } ?? true) { ledger.remove(vanished: v.id) }
        let due = ledger.vanished.values.filter { $0.trashed == nil && (now - $0.noticed >= Self.pause || $0.approved == true) }
        guard !due.isEmpty else { asking = []; many = false; return }
        guard due.contains(where: { $0.approved == true }) || Date().timeIntervalSince(gathered) > min(600, Self.pause) else { return }
        guard let said = try await gather(), let me = Devices.shared.id else { return }
        gathered = Date()
        let others = GalleryRules.others(said.devices, lists: said.lists, me: me)
        let known = !said.incomplete && GalleryRules.allKnown(others, lists: said.lists)
        silent = Self.silent(others, said.lists)
        let heard = GalleryRules.heard(said.devices, lists: said.lists, me: me), own = said.lists.reduce(into: Set<Int64>()) { if $1.device == me { $0.formUnion($1.freed) } }
        let alone = Set(others.map(\.id)), folders = Devices.shared.folders
        func foreign(_ e: Int64) -> Bool { ledger.cloud[e].flatMap { folders.foreign($0.folder) }.map(alone.contains) ?? false }
        // a folder nobody has claimed may be that of a phone with an earlier version
        let loose = Devices.shared.loose.map { LocationRules.shown([LocationRules.standard, $0]) }
        func unclaimed(_ v: Vanished) -> Bool {
            guard !loose.isEmpty, let r = ledger.record(local: v.id) else { return false }
            return r.entries.contains { e in ledger.cloud[e].map { c in loose.contains { c.folder == $0 || c.folder.hasPrefix($0 + "/") } } ?? false }
        }
        let twins = Self.notBackedUp()
        var going: [Vanished] = [], changed = false
        for v in due {
            guard let r = ledger.record(local: v.id) else { continue }
            switch GalleryRules.verdict(Set(r.entries), smallCopy: v.smallCopy, twin: !v.smallCopy && v.approved != true && twins.contains(Self.key(r, ledger.cloud[r.entryID])),
                                        heard: heard, own: own, now: now) {
            case .wait: continue
            case .trash: going.append(v)
            case .freedElsewhere:
                inDrimeOnly([v.id]); changed = true
            }
        }
        let free = going.filter { $0.approved != true }
        let lots = GalleryRules.asks(free.count, of: ledger.records.count)
        let ask = known && Self.byItself() && !lots ? free.filter(unclaimed) : free
        let held = Set(ask.map(\.id))
        asking = held.sorted()
        many = known && Self.byItself() && lots
        going.removeAll { held.contains($0.id) }
        if !going.isEmpty {
            let items = going.compactMap { v -> Departure.Item? in
                guard let r = ledger.record(local: v.id) else { return nil }
                return .init(photos: v.photos, records: [r.localID], files: r.entries.filter { !foreign($0) },
                             hidden: ledger.isHidden(r) ? HiddenRules.ids(r.assetID, entries: r.entries).sorted() : [])
            }
            ledger.save(Departure(id: UUID().uuidString, at: now, items: items, removed: true))
            Log.note("gallery: \(items.count) photos follow into Drime's trash")
            await Departures.finish()
            changed = true
        }
        if changed { PhotoIndex.shared.ledgerChanged() }
    }

    /// Photos on this iPhone that the backup doesn't know: one of them may be the same photo (imported again, moved to the shared library)
    private static func notBackedUp() -> Set<String> {
        let ledger = Ledger.shared
        return Set(PhotoIndex.shared.items.values.compactMap { i in
            guard let l = i.localID, ledger.record(local: l) == nil else { return nil }
            return "\(CatalogRules.stem(i.filename ?? ""))|\(Int(i.taken.timeIntervalSince1970))"
        })
    }
    private static func key(_ r: BackupRecord, _ c: CloudItem?) -> String {
        "\(CatalogRules.stem(r.nameInPhotos ?? r.name))|\(Int((r.snapshot?.date ?? c?.captured ?? .distantPast).timeIntervalSince1970))"
    }

    /// What an installation before this one freed, or the other Fotos app on this iPhone, while this one still has it as a photo in Photos
    private func freedBefore() {
        let ledger = Ledger.shared, index = PhotoIndex.shared
        guard let freed = earlier?.freed, !freed.isEmpty, Self.seesAll() else { return }
        let gone = ledger.records.values.filter { !$0.freed && $0.leaving == nil && index.id(forLocal: $0.localID) == nil && !freed.isDisjoint(with: $0.entries) }.map(\.localID)
        let some = Set(gone).subtracting(Self.present(gone)).subtracting(ledger.gone)
        guard !some.isEmpty else { return }
        Log.note("gallery: \(some.count) photos were freed before, or by the other app")
        inDrimeOnly(some.sorted())
        index.ledgerChanged()
    }

    /// Shown from their files, as only in Drime. Hidden ones stay hidden.
    private func inDrimeOnly(_ ids: [String]) {
        let ledger = Ledger.shared
        let files = Set(ids.compactMap { ledger.record(local: $0) }.filter { ledger.isHidden($0) }.flatMap(\.entries))
        // (not those a duplicate in the library needs: that one is not hidden)
        let hidden = files.subtracting(files.isEmpty ? [] : Departures.needed(without: ids)).map(HiddenRules.cloudID)
        ledger.together {
            for id in hidden { ledger.setHidden(id, true) }
            for id in ids { ledger.remove(local: id); ledger.remove(vanished: id) }
        }
        if !hidden.isEmpty { HiddenSync.changed() }
    }

    // MARK: The owner's word

    private func recount() {
        let ledger = Ledger.shared, index = PhotoIndex.shared
        let held = ledger.vanished.values.filter { $0.approved == true && $0.trashed == nil }.count + ledger.departures.values.filter(\.removed).flatMap(\.items).count
        if waiting != held { waiting = held }
        guard PhotoAccess.full, index.ready else { return }
        asking = asking.filter { ledger.vanished[$0]?.trashed == nil && ledger.vanished[$0] != nil }
        if asking.isEmpty { many = false }
        let left = Set(ledger.departures.values.flatMap(\.items).flatMap(\.records))
        let gone = ledger.records.values.filter {
            !$0.freed && $0.leaving == nil && $0.snapshot == nil && index.id(forLocal: $0.localID) == nil && ledger.vanished[$0.localID] == nil
                && !left.contains($0.localID) && !ledger.isStandIn($0.localID) && !ledger.isHidden($0)
        }.map(\.localID)
        let there = Self.present(gone), twins = gone.isEmpty ? [] : Self.notBackedUp()
        // (after a move to another phone the same photos have other identifiers: what one of them needs is not missing)
        let needed = gone.isEmpty ? [] : Departures.needed(without: gone)
        let now = gone.filter { l in
            guard !there.contains(l), let r = ledger.record(local: l) else { return false }
            return needed.isDisjoint(with: r.entries) && !twins.contains(Self.key(r, ledger.cloud[r.entryID]))
        }.sorted()
        if missing != now { missing = now }
    }

    /// The page opens: is there a device that could still need some of them?
    func refresh() async {
        recount()
        guard !open.isEmpty, let me = Devices.shared.id, let said = try? await gather() else { return }
        silent = Self.silent(GalleryRules.others(said.devices, lists: said.lists, me: me), said.lists)
    }
    private static func silent(_ others: [DeviceEntry], _ lists: [RelianceList]) -> [DeviceEntry] {
        others.filter { d in !lists.contains { $0.device == d.id } }
    }

    /// Their files go to Drime's trash, too.
    func delete(_ ids: [String]) async {
        let ledger = Ledger.shared, now = Date().timeIntervalSince1970
        ledger.together {
            for id in ids {
                guard let r = ledger.record(local: id) else { continue }
                var v = ledger.vanished[id] ?? Vanished(id: id, photos: [id], smallCopy: r.freed, noticed: now)
                v.approved = true
                ledger.save(v)
            }
        }
        asking.removeAll(where: ids.contains)
        await look()
        recount()
    }
    /// They stay, and are shown as only in Drime.
    func keep(_ ids: [String]) {
        let ledger = Ledger.shared
        // (a freed one stays what it is, and gets a small copy again)
        let freed = ids.filter { ledger.record(local: $0)?.freed == true }
        for id in freed { ledger.remove(vanished: id) }
        inDrimeOnly(ids.filter { !freed.contains($0) })
        asking.removeAll(where: ids.contains)
        PhotoIndex.shared.rebuildSoon(after: 0.2)
        recount()
    }

    // MARK: What the devices need

    private struct Said { var devices: DeviceList; var lists: [RelianceList]; var incomplete: Bool }

    /// Asked just now. nil: nothing is there to ask
    private func gather() async throws -> Said? {
        guard let root = try await DrimeLayout.shared.findRoot(again: true) else { return nil }
        let (devices, files) = try await Devices.shared.lists(in: root)
        var said = Said(devices: devices ?? Devices.shared.list, lists: [], incomplete: devices == nil)
        for f in files where RelianceList.matches(f.name) {
            guard (f.fileSize ?? .max) <= RelianceList.maxBytes, let l = RelianceList.read(try await DrimeAPI.shared.data(f.hash)) else { said.incomplete = true; continue }
            said.lists.append(l)
        }
        return said
    }

    /// As it is now. `leaving`: about to be removed from Photos
    private func list(leaving: [BackupRecord]) -> RelianceList? {
        guard let id = Devices.shared.id else { return nil }
        let ledger = Ledger.shared, index = PhotoIndex.shared, folders = Devices.shared.folders, seesAll = Self.seesAll()
        var l = written ?? RelianceList(device: id)
        // (a photo that isn't given may have been freed by the other app)
        let known = Set(ledger.records.values.filter { $0.freed || index.id(forLocal: $0.localID) != nil }.flatMap(\.entries) + ledger.vanished.values.flatMap { $0.record?.entries ?? [] })
        let carried = GalleryRules.carried(earlier?.freed ?? [], known: known)
        earlier?.freed = carried
        l.freed = carried.union(leaving.flatMap(\.entries))
        let gone = ledger.gone
        var uses = Set<Int64>()
        for r in ledger.records.values where !gone.contains(r.localID) {
            if r.freed || r.leaving != nil { l.freed.formUnion(r.entries) }
            else {
                uses.formUnion(r.entries.filter { e in ledger.cloud[e].map { folders.place($0.folder)?.mine != true } ?? true })
            }
        }
        l.uses = GalleryRules.uses(uses, before: written?.uses ?? earlier?.uses ?? [], seesAll: seesAll)
        l.freed.remove(0); l.uses.remove(0)
        return l
    }

    /// Before originals leave Photos: the other devices must not take that for a deletion. Throws if it can't be said now.
    func announce(_ leaving: [BackupRecord]) async throws {
        guard !Devices.shared.others.isEmpty, let l = list(leaving: leaving) else { return }
        try await write(l, leaving: leaving)
    }

    /// Keeps this device's list up to date: at once if a file is no longer needed or newly only in Drime, else once a day.
    private func tell() async throws {
        guard !Devices.shared.others.isEmpty || written != nil, compared.revision != Ledger.shared.revision, Date().timeIntervalSince(compared.at) > min(60, Self.pause),
              let l = list(leaving: []) else { return }
        compared = (Ledger.shared.revision, Date())
        let d = UserDefaults.standard, last = d.double(forKey: Key.told), now = Date().timeIntervalSince1970
        if let w = written {
            if l.freed == w.freed, w.uses.isSubset(of: l.uses), now - last < 86_400 { return }
        }
        try await write(l)
    }

    private func write(_ new: RelianceList, leaving: [BackupRecord] = []) async throws {
        guard let root = try await DrimeLayout.shared.findRoot() else { return }
        let name = RelianceList.name(new.device), api = DrimeAPI.shared, session = api.accountSession
        let old = try await api.children(of: root).filter { !$0.isFolder && RelianceList.matches($0.name) && $0.name.lowercased().hasPrefix((name as NSString).deletingPathExtension) }
        var l = new
        if written == nil, new.unused.isEmpty, let f = old.max(by: { $0.id < $1.id }), let was = RelianceList.read(try await api.data(f.hash)), was.device == new.device {
            earlier = was
            guard let now = list(leaving: leaving) else { return }
            l = was; l.freed = now.freed; l.uses = now.uses      // what the owner said about other devices, and fields of newer versions
        }
        l.at = Date().timeIntervalSince1970
        guard try await api.replace(old.map(\.id), with: try l.data(), as: name, in: root, valid: { api.accountSession == session }) != nil else { throw CancellationError() }
        written = l
        UserDefaults.standard.set(l.at, forKey: Key.told)
    }

    /// The owner said that they no longer use this device.
    func unused(_ device: String) async throws {
        guard var l = list(leaving: []) else { return }
        if written == nil { try await write(l); l = written ?? l }
        l.unused[device] = Date().timeIntervalSince1970
        try await write(l)
        silent.removeAll { $0.id == device }; gathered = .distantPast
        await look()
    }

    /// Nothing counts that happened in Photos until now: the other Fotos app was the one in use.
    func startAfresh() {
        written = nil; earlier = nil; gathered = .distantPast; compared = (-1, .distantPast)
        for k in [Key.history, Key.own] { UserDefaults.standard.removeObject(forKey: k) }
    }

    /// Disconnected, or another library
    func forget() {
        written = nil; earlier = nil; asking = []; missing = []; silent = []; many = false; asked = false; gathered = .distantPast; compared = (-1, .distantPast)
        for k in [Key.history, Key.own, Key.told] { UserDefaults.standard.removeObject(forKey: k) }
    }
}
