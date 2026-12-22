import Foundation

/// The hidden list, kept in Drime as well, so a reinstall (whose catalog starts empty) finds hidden photos hidden.
///
/// A small JSON file in "Camera uploads" lists the Drime files of every hidden item (original, Live Photo motion,
/// edited rendition) by entry ID and SHA-256. It is not a photo, so the library never shows it (`HiddenListFile`). This iPhone's flags
/// are the truth while the app is installed: the file is rewritten after each change. After a fresh install the file
/// is read once, after the first listing of Drime, and its items are hidden again.
@MainActor
enum HiddenSync {
    /// Set once the list was read on this install. Up to 2.0.11 the app looked only for the name with a leading dot,
    /// found nothing and still set "hidden.manifestRestored" – so that key proves nothing and the list is read once more.
    private static let restoredKey = "hidden.listRead"
    private static let dirtyKey = "hidden.manifestDirty"
    private static var pending: Task<Void, Never>?

    struct Manifest: Codable {
        var version = 1
        var entries: [Int64] = []
        var hashes: [String] = []
    }

    /// Hidden flags changed: write the file soon (several changes in a row are written once).
    static func changed() {
        UserDefaults.standard.set(true, forKey: dirtyKey)
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await write()
        }
    }

    /// Disconnect: the next account's list has to be read first.
    static func reset() {
        UserDefaults.standard.removeObject(forKey: restoredKey)
        UserDefaults.standard.removeObject(forKey: "hidden.manifestRestored")
    }

    /// After a listing of Drime: on a fresh install read the file once; otherwise write it if a change is unsaved.
    static func afterListing(_ items: [CloudItem]) async {
        guard DrimeAPI.shared.isConnected else { return }
        if UserDefaults.standard.bool(forKey: restoredKey) {
            if UserDefaults.standard.bool(forKey: dirtyKey) { await write() }
            return
        }
        do {
            let root = try await DrimeAPI.shared.folder(named: BackupEngine.cameraUploads, in: nil)
            let files = try await DrimeAPI.shared.children(of: root).filter { !$0.isFolder && HiddenListFile.matches($0.name) }
            if let i = HiddenListFile.newest(files.map { (id: $0.id, modified: $0.clientLastModified) }),
               let newest = files.first(where: { $0.id == i }) {
                let m = try JSONDecoder().decode(Manifest.self, from: try await DrimeAPI.shared.data(newest.hash))
                apply(m, items)
            }
            UserDefaults.standard.set(true, forKey: restoredKey)
            // flags set by this or an earlier version that are not in Drime yet
            if !hiddenIDs().isEmpty || UserDefaults.standard.bool(forKey: dirtyKey) { await write() }
        } catch {
            Log.note("hidden list: not read – \(error.localizedDescription)")
        }
    }

    /// Hides again what the file lists: Drime files by entry ID or content hash, iPhone items by their record.
    /// An item unhidden on this iPhone stays unhidden: its own flag is newer than any file.
    private static func apply(_ m: Manifest, _ items: [CloudItem]) {
        let entries = Set(m.entries), hashes = Set(m.hashes)
        var n = 0
        func hide(_ id: String) {
            guard Ledger.shared.extra(id).hidden == nil else { return }
            Ledger.shared.updateExtra(id) { $0.hidden = true }; n += 1
        }
        for c in items where entries.contains(c.entryID) || (c.fileHash.map(hashes.contains) ?? false) {
            hide(PhotoIndex.cloudID(c.entryID))
        }
        for r in Ledger.shared.records.values where entries.contains(r.entryID) || (r.sha256.map(hashes.contains) ?? false) {
            hide(r.assetID)
        }
        Log.note("hidden list: \(n) restored")
        if n > 0 { PhotoIndex.shared.ledgerChanged() }
    }

    private static func hiddenIDs() -> [String] {
        Ledger.shared.extras.compactMap { $0.value.hidden == true ? $0.key : nil }
    }

    /// The current list from this iPhone's flags.
    private static func manifest() -> Manifest {
        var m = Manifest()
        for id in hiddenIDs() {
            if let r = Ledger.shared.record(asset: id) {
                m.entries += [r.entryID] + [r.liveEntryID, r.editedEntryID].compactMap { $0 }
                if let h = r.sha256 { m.hashes.append(h) }
            } else if id.hasPrefix("drime-"), let e = Int64(id.dropFirst(6)) {
                m.entries.append(e)
                if let h = Ledger.shared.cloud[e]?.fileHash { m.hashes.append(h) }
            }
        }
        m.entries = Array(Set(m.entries)).sorted()
        m.hashes = Array(Set(m.hashes)).sorted()
        return m
    }

    /// Uploads the list as a new file. Older copies go to the Drime trash only once Drime proves it holds the new one.
    private static func write() async {
        // never before Drime's list was read on this install: it would replace that list with an incomplete one
        guard DrimeAPI.shared.isConnected, UserDefaults.standard.bool(forKey: restoredKey) else { return }
        let dir = FileManager.default.temporaryDirectory
        let file = dir.appendingPathComponent("hidden-\(UUID().uuidString).json")
        let body = dir.appendingPathComponent("hidden-body-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: body) }
        do {
            try JSONEncoder().encode(manifest()).write(to: file, options: .atomic)
            let (sha, size) = try BackupEngine.sha256(of: file)
            let root = try await DrimeAPI.shared.folder(named: BackupEngine.cameraUploads, in: nil)
            let old = try await DrimeAPI.shared.children(of: root).filter { !$0.isFolder && HiddenListFile.matches($0.name) }
            let u = DrimeAPI.Upload(file: file, name: HiddenListFile.name, size: size, mime: "application/json", parentID: root.id,
                                    sha256: sha, lastModified: Int64(Date().timeIntervalSince1970 * 1000))
            var r = try DrimeAPI.shared.directUploadRequest(u, body: body)
            r.httpBody = try Data(contentsOf: body)
            let (d, resp) = try await DrimeAPI.shared.send(r, retries: 1)
            let entry = try DrimeAPI.uploadResult(d, resp)
            guard try await DrimeAPI.shared.verify(entry.id, sha256: sha) else {
                Log.note("hidden list: upload not verified, older copies kept"); return   // still marked unsaved: next listing
            }
            let stale = old.map(\.id).filter { $0 != entry.id }
            if !stale.isEmpty { try? await DrimeAPI.shared.trash(stale) }
            UserDefaults.standard.set(false, forKey: dirtyKey)
        } catch {
            Log.note("hidden list: not written – \(error.localizedDescription)")
        }
    }
}
