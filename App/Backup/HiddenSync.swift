import Foundation

/// The hidden list, kept in Drime as well: a reinstall (whose catalog starts empty) finds hidden photos hidden, and
/// several iPhones on one Drime account hide the same photos.
///
/// A small JSON file in "Camera uploads" lists the Drime files of every photo that was hidden or shown again, by entry ID
/// and SHA-256, with the time of the change (`HiddenManifest`). It is not a photo, so the library never shows it
/// (`HiddenListFile`). Every read combines it with this iPhone's own flags, and every write is a read first: for each
/// photo the later change counts, and in doubt it stays hidden (`HiddenState`).
@MainActor
enum HiddenSync {
    /// Set once the list was read on this install. Up to 2.0.11 the app looked only for the name with a leading dot,
    /// found nothing and still set "hidden.manifestRestored" – so that key proves nothing and the list is read once more.
    private static let restoredKey = "hidden.listRead"
    private static var pending: Task<Void, Never>?
    private static var running: Task<Void, Never>?
    private static var lastRead = Date.distantPast
    /// The list is in Drime, but its newest copy can't be read: said in the Hidden album; the file is left where it is.
    private(set) static var unreadable = false
    private static var known: Bool { UserDefaults.standard.bool(forKey: restoredKey) }
    /// The list was never read on this install (also after an update from 2.0.11): the next run lists Drime at once.
    static var due: Bool { !known && !unreadable }

    /// Hidden flags changed: sync soon (several changes in a row are written once). Not possible now, or ended before:
    /// the next listing or return to the app does it, the flags themselves are what counts.
    static func changed() {
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await sync()
        }
    }

    /// Disconnect: the next account's list has to be read first.
    static func reset() {
        UserDefaults.standard.removeObject(forKey: restoredKey)
        UserDefaults.standard.removeObject(forKey: "hidden.manifestRestored")
        unreadable = false; lastRead = .distantPast
    }

    /// The app is in front again: what another iPhone hid meanwhile (at most every ten minutes).
    static func refresh() {
        Ledger.shared.dateHidden()   // as early as possible after an update: what another iPhone does from now on is later
        guard DrimeAPI.shared.isConnected, known || unreadable, Date().timeIntervalSince(lastRead) > 600 else { return }
        Task { await sync() }
    }

    /// Before a listing of Drime is shown: its hidden photos are never seen in the library, not even for a moment.
    /// Throws when the list was never read on this install and Drime can't be asked now: the listing waits, too, and is
    /// tried again with the next run.
    static func beforeListing(_ items: [CloudItem]) async throws {
        guard DrimeAPI.shared.isConnected else { return }
        let session = DrimeAPI.shared.accountSession
        do {
            let list = try await read()
            guard DrimeAPI.shared.accountSession == session else { return }
            unreadable = list.newestBroken
            // nothing readable: the backup must not stop for good because of it; asked again with every listing
            guard list.files.isEmpty || !list.readable.isEmpty else { return }
            let first = !known
            apply(own().combined(with: list.state).changes, items, hashes: first)
            UserDefaults.standard.set(true, forKey: restoredKey)
        } catch {
            Log.note("hidden list: not read – \(error.localizedDescription)")
            if !known, DrimeAPI.shared.accountSession == session { throw error }
        }
    }

    /// Reads the list, takes over what is news here, and writes it if this iPhone has news for the others.
    static func sync() async {
        while let r = running { await r.value }
        let t = Task { await exchange(); running = nil }
        running = t
        await t.value
    }

    private static func exchange() async {
        // never before Drime was asked for the list on this install (`beforeListing`)
        guard DrimeAPI.shared.isConnected, known || unreadable else { return }
        let session = DrimeAPI.shared.accountSession
        do {
            let list = try await read()
            guard DrimeAPI.shared.accountSession == session else { return }
            unreadable = list.newestBroken
            lastRead = Date()
            let (merged, changes) = own().combined(with: list.state)
            apply(changes, Array(Ledger.shared.cloud.values), hashes: false)
            // nothing new for Drime: its only copy already says the same
            if !merged.isEmpty, list.readable.count != 1 || list.readable[0].manifest != merged.manifest {
                try await write(merged.manifest, replacing: list)
                guard DrimeAPI.shared.accountSession == session else { return }
                unreadable = false
            }
        } catch {
            Log.note("hidden list: not synced – \(error.localizedDescription)")
        }
    }

    // MARK: This iPhone

    /// This iPhone's flags, by the files in Drime they belong to.
    private static func own() -> HiddenState {
        let ledger = Ledger.shared
        ledger.dateHidden()
        // Two photos in the library can share one file in Drime (duplicates). While one of them is hidden, the file is:
        // the other iPhone can't tell which of the two it shows.
        var hidden = HiddenState(), shown = HiddenState()
        for (id, x) in ledger.extras {
            guard let on = x.hidden else { continue }
            let f = HiddenState.Flag(hidden: on, at: x.hiddenAt ?? 0)
            func add(_ e: Int64, _ sha: String?) { if on { hidden.add(e, sha: sha, f) } else { shown.add(e, sha: sha, f) } }
            if let r = ledger.record(asset: id) {
                // with every other form of the photo: after a reinstall they are files of their own
                for e in r.entries + (PhotoIndex.shared.item(id)?.copyEntries ?? []) { add(e, e == r.entryID ? r.sha256 : r.files?.first { $0.entry == e }?.sha ?? ledger.cloud[e]?.fileHash) }
            } else if id.hasPrefix("drime-"), let e = Int64(id.dropFirst(6)) {
                add(e, ledger.cloud[e]?.fileHash)
            }
        }
        return hidden.keeping(shown)
    }

    /// Takes over what the list says. A photo is hidden under its files in Drime, whatever ID it has or will have here;
    /// it is shown again only where this iPhone did not hide it later.
    private static func apply(_ c: HiddenState, _ items: [CloudItem], hashes: Bool) {
        guard !c.isEmpty else { return }
        let ledger = Ledger.shared
        var hidden = Set<String>(), shown = 0
        func set(_ id: String, _ f: HiddenState.Flag) {
            if f.hidden {
                if ledger.setHidden(id, true, at: f.at) { hidden.insert(id) }
            } else if ledger.extra(id).hidden == true, (ledger.extra(id).hiddenAt ?? 0) < f.at {
                if ledger.setHidden(id, false, at: f.at) { shown += 1 }
            }
        }
        for (e, f) in c.entries { set(HiddenRules.cloudID(e), f) }
        for r in ledger.records.values {
            guard let f = c.flag(r.entries, sha: hashes ? [r.sha256].compactMap { $0 } : []) else { continue }
            set(r.assetID, f)
            // one of its files was shown again: so are the others (not every iPhone knows all of them)
            if !f.hidden { for e in r.entries { set(HiddenRules.cloudID(e), f) } }
        }
        if hashes {
            for i in items where c.entries[i.entryID] == nil {
                if let f = c.flag([], sha: [i.fileHash].compactMap { $0 }) { set(HiddenRules.cloudID(i.entryID), f) }
            }
        }
        guard !hidden.isEmpty || shown > 0 else { return }
        Log.note("hidden list: \(hidden.count) hidden, \(shown) shown again")
        PhotoIndex.shared.rebuild()
        WidgetFeeder.remove(hidden)
        LaunchSnapshot.forget(hidden)
    }

    // MARK: Drime

    private struct Copy { let id: Int64; let written: Double; let manifest: HiddenManifest }
    private struct List {
        /// nil: there is no "Camera uploads" yet
        var folder: DrimeEntry?
        var files: [DrimeEntry]
        /// Newest first
        var readable: [Copy] = []
        var broken: Set<Int64> = []
        var newestBroken: Bool { files.first.map { broken.contains($0.id) } ?? false }
        var state: HiddenState { HiddenState(readable.map { ($0.manifest, $0.written) }) }
    }

    private static func read() async throws -> List {
        let api = DrimeAPI.shared
        guard let root = try await DrimeLayout.shared.findRoot() else { return List(folder: nil, files: []) }
        var list = List(folder: root, files: try await api.children(of: root).filter { !$0.isFolder && HiddenListFile.matches($0.name) }
            .sorted { ($0.clientLastModified ?? 0, $0.id) > ($1.clientLastModified ?? 0, $1.id) })
        // up to 2.0.11 every change left another copy behind; the older ones say nothing new
        var gone = Set<Int64>()
        for f in list.files.prefix(20) {
            var d: Data?
            do { d = try await api.data(f.hash) } catch DrimeError.http(404, _) { gone.insert(f.id); continue }   // listed, but its content is gone
            if let m = d.flatMap(HiddenManifest.read) {
                list.readable.append(Copy(id: f.id, written: Double(f.clientLastModified ?? 0) / 1000, manifest: m))
            } else { list.broken.insert(f.id) }
        }
        // None left that says anything: as with a damaged one. Otherwise a new install would never write the list, and list all of Drime with every run
        if list.readable.isEmpty { list.broken.formUnion(gone) }
        return list
    }

    /// Uploads the list as a new file. The copies it was made from go to the Drime trash only once Drime proves it holds
    /// the new one. A copy that can't be read stays, and so does one that was not read or was written meanwhile.
    private static func write(_ m: HiddenManifest, replacing list: List) async throws {
        let folder = if let f = list.folder { f } else { try await DrimeLayout.shared.makeRoot() }
        let dir = FileManager.default.temporaryDirectory
        let file = dir.appendingPathComponent("hidden-\(UUID().uuidString).json")
        let body = dir.appendingPathComponent("hidden-body-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: body) }
        try JSONEncoder().encode(m).write(to: file, options: .atomic)
        let (sha, size) = try BackupEngine.sha256(of: file)
        let u = DrimeAPI.Upload(file: file, name: HiddenListFile.name, size: size, mime: "application/json", parentID: folder.id,
                                sha256: sha, lastModified: Int64(Date().timeIntervalSince1970 * 1000), workspace: folder.workspaceId ?? 0)
        var r = try DrimeAPI.shared.directUploadRequest(u, body: body)
        r.httpBody = try Data(contentsOf: body)
        let (d, resp) = try await DrimeAPI.shared.send(r, retries: 1)
        let entry = try DrimeAPI.uploadResult(d, resp)
        guard try await DrimeAPI.shared.verify(entry.id, sha256: sha) else { throw DrimeError.integrity }
        let stale = list.readable.map(\.id).filter { $0 != entry.id }
        if !stale.isEmpty { try? await DrimeAPI.shared.trash(stale) }
    }
}
