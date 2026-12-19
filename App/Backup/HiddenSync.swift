import Foundation

/// The hidden list, kept in Drime as well, so a reinstall (whose catalog starts empty) finds hidden photos hidden.
///
/// A small JSON file in "Camera uploads" lists the Drime files of every hidden item (original, Live Photo motion,
/// edited rendition) by entry ID and SHA-256. It is not a photo, so the library never shows it. This iPhone's flags
/// are the truth while the app is installed: the file is rewritten after each change. After a fresh install the file
/// is read once, after the first listing of Drime, and its items are hidden again.
@MainActor
enum HiddenSync {
    static let fileName = ".drime-photos-hidden.json"
    private static let restoredKey = "hidden.manifestRestored"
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

    /// After a listing of Drime: on a fresh install read the file once; otherwise write it if a change is unsaved.
    static func afterListing(_ items: [CloudItem]) async {
        guard DrimeAPI.shared.isConnected else { return }
        if UserDefaults.standard.bool(forKey: restoredKey) {
            if UserDefaults.standard.bool(forKey: dirtyKey) { await write() }
            return
        }
        do {
            let root = try await DrimeAPI.shared.folder(named: BackupEngine.cameraUploads, in: nil)
            let files = try await DrimeAPI.shared.children(of: root).filter { !$0.isFolder && $0.name.hasPrefix(".drime-photos-hidden") }
            if let newest = files.max(by: { $0.id < $1.id }) {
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
    private static func apply(_ m: Manifest, _ items: [CloudItem]) {
        let entries = Set(m.entries), hashes = Set(m.hashes)
        var n = 0
        for c in items where entries.contains(c.entryID) || (c.fileHash.map(hashes.contains) ?? false) {
            Ledger.shared.updateExtra(PhotoIndex.cloudID(c.entryID)) { $0.hidden = true }; n += 1
        }
        for r in Ledger.shared.records.values where entries.contains(r.entryID) || (r.sha256.map(hashes.contains) ?? false) {
            Ledger.shared.updateExtra(r.assetID) { $0.hidden = true }; n += 1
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

    /// Uploads the list as a new file, then moves older copies to the Drime trash.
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
            let old = try await DrimeAPI.shared.children(of: root).filter { !$0.isFolder && $0.name.hasPrefix(".drime-photos-hidden") }
            let u = DrimeAPI.Upload(file: file, name: fileName, size: size, mime: "application/json", parentID: root.id,
                                    sha256: sha, lastModified: Int64(Date().timeIntervalSince1970 * 1000))
            var r = try DrimeAPI.shared.directUploadRequest(u, body: body)
            r.httpBody = try Data(contentsOf: body)
            let (d, resp) = try await DrimeAPI.shared.send(r, retries: 1)
            let entry = try DrimeAPI.uploadResult(d, resp)
            let stale = old.map(\.id).filter { $0 != entry.id }
            if !stale.isEmpty { try? await DrimeAPI.shared.trash(stale) }
            UserDefaults.standard.set(false, forKey: dirtyKey)
        } catch {
            Log.note("hidden list: not written – \(error.localizedDescription)")
        }
    }
}
