import Foundation

/// The folder in Drime the owner wants backups in, and how files are sorted there. Choosing another one moves nothing: every
/// folder that was ever used stays part of the library, on this device and, through a small list in Drime, on the others.
@MainActor @Observable
final class BackupPlace {
    static let shared = BackupPlace()
    private typealias Rules = LocationRules
    private static let key = "backup.location", foldersKey = "backup.folders"

    private var state: LocationState
    private(set) var folders: BackupFolders

    private init() {
        let d = UserDefaults.standard
        state = d.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(LocationState.self, from: $0) } ?? LocationState()
        folders = d.string(forKey: Self.foldersKey).flatMap { BackupFolders(rawValue: $0) } ?? .album
        tell()
    }
    private func tell() {
        DrimeAPI.shared.workspaces = library.map { [$0] } ?? Rules.workspaces(chosen: chosen, known: known)
        DrimeAPI.shared.home = home
    }

    // MARK: The library

    /// The workspace everything of this library is in. nil: in several (`LocationRules.library`)
    var library: Int64? { current ? Rules.library(state) : 0 }
    /// Where "Camera uploads" with the lists of this library is
    var home: Int64 { library ?? 0 }
    var libraryName: String? { home == 0 ? nil : state.libraryName }
    func workspaceName(_ id: Int64) -> String? { id == home ? libraryName : known.first { $0.workspace == id }?.workspaceName }
    /// Nobody has said yet which library this is
    var undecided: Bool { !current || state.library == nil }
    /// Before the first backup, and only then: with another library everything this device knows about Drime would be wrong.
    func choose(library: Int64, name: String?) {
        let other = !current || home != library
        change {
            $0.library = library; $0.libraryName = library == 0 ? nil : name
            if let c = $0.chosen, (c.workspace ?? 0) != library { $0.chosen = nil }
        }
        // a folder's name from another library or account says nothing here; this device's own is found by its entry (`Devices`)
        if other { BackupEngine.shared.deviceFolder = "" }
        DrimeLayout.shared.reset(); Devices.shared.forget()
        Log.note("backup: the library is in \(library == 0 ? "the personal space" : "a workspace")")
    }
    /// Disconnected, or the settings came to another device: asked again with the next connection. The folders stay known.
    func startOver(folder: Bool = false) {
        guard state.library != nil || folder && state.chosen != nil else { return }
        state.library = nil; state.libraryName = nil
        if folder { state.chosen = nil }
        if let d = try? JSONEncoder().encode(state) { UserDefaults.standard.set(d, forKey: Self.key) }
        tell()
    }

    /// The IDs mean nothing in another account, and without one there is no folder. What is stored stays: it counts again
    /// once that account is back.
    private var current: Bool {
        guard let a = state.account else { return true }
        // connected, but nobody noted whose account it is: the chosen folder must not be swapped for another one
        guard let b = DrimeAccountStore.account?.id else { return DrimeAPI.shared.isConnected || DrimeAPI.shared.needsReconnect }
        return a == b
    }
    /// Signed in or disconnected: `DrimeAPI` must not ask for workspaces of the account before.
    func accountChanged() { tell() }
    /// nil: this device's folder in "Camera uploads"
    var chosen: BackupLocation? { current ? state.chosen : nil }
    var known: [BackupLocation] { current ? state.known ?? [] : [] }

    var title: String {
        chosen?.title ?? ([libraryName].compactMap { $0 } + path.split(separator: "/").map(String.init)).joined(separator: " / ")
    }
    /// 0: the personal one
    var workspace: Int64 { chosen.map { $0.workspace ?? 0 } ?? home }

    /// As it is called in Drime, in its workspace
    var path: String {
        if let c = chosen { return c.path }
        let device = BackupEngine.shared.deviceFolder
        return "\(Rules.standard)/\(device.isEmpty ? Devices.shared.proposed : device)"
    }

    /// `sorted`: the folder has month folders already, so new photos follow them.
    func choose(_ c: LocationRules.Choice, sorted: Bool = false) {
        switch c {
        case .nowhere: return
        case .device(let name):
            change { $0.chosen = nil }
            BackupEngine.shared.deviceFolder = name
        case .folder(let l):
            change { $0.chosen = l; $0.known = Rules.union($0.known ?? [], [l]) }
        }
        if sorted { sort(.month) }
        Devices.shared.picked()
        DrimeLayout.shared.placeChanged()
        Log.note("backup: another folder in Drime chosen")
        Task { await BackupEngine.shared.locationChanged() }
    }

    /// Only for new files
    func sort(_ f: BackupFolders) {
        folders = f
        UserDefaults.standard.set(f.rawValue, forKey: Self.foldersKey)
    }

    /// Another device has the chosen folder: this one goes on in a folder of its own in there.
    func narrow(to l: BackupLocation) { change { $0.chosen = l; $0.known = Rules.union($0.known ?? [], [l]) } }

    /// Renamed or moved in Drime
    func moved(_ id: Int64, to path: String) {
        change {
            if $0.chosen?.id == id { $0.chosen?.path = path }
            $0.known = $0.known?.map { l in var l = l; if l.id == id { l.path = path }; return l }
        }
        WidgetFeeder.syncAccess()
    }

    private func change(_ f: (inout LocationState) -> Void) {
        // disconnected while something was still running: an empty state must not replace the account's folders
        guard current || DrimeAccountStore.account != nil else { return }
        var s = current ? state : LocationState()
        s.account = DrimeAccountStore.account?.id ?? s.account
        f(&s)
        guard s != state else { return }
        state = s
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: Self.key) }
        tell()
    }

    #if DEBUG
    /// As after a reinstall
    func forget() {
        state = LocationState(); folders = .album
        UserDefaults.standard.removeObject(forKey: Self.key); UserDefaults.standard.removeObject(forKey: Self.foldersKey)
        DrimeLayout.shared.placeChanged(); tell()
    }
    #endif

    // MARK: The list in Drime

    /// All folders of this library any device ever backed up to, from the lists in "Camera uploads" and this device. What Drime does not
    /// know yet is added. `root` nil: there is no "Camera uploads" yet
    func gather(_ files: [DrimeEntry], in root: DrimeEntry?) async throws -> [BackupLocation] {
        let session = DrimeAPI.shared.accountSession, startedAccount = DrimeAccountStore.account?.id
        var stored: [BackupLocation] = [], read: [Int64] = []
        for f in files.sorted(by: { ($0.clientLastModified ?? 0, $0.id) < ($1.clientLastModified ?? 0, $1.id) }) {
            do {
                // one that can't be understood stays where it is
                guard let l = LocationFile.read(try await DrimeAPI.shared.data(f.hash)) else { continue }
                guard DrimeAPI.shared.accountSession == session, DrimeAccountStore.account?.id == startedAccount else { throw CancellationError() }
                stored = Rules.union(stored, l.folders); read.append(f.id)
            } catch DrimeError.http(404, _) {}   // listed, but its content is gone
        }
        guard DrimeAPI.shared.accountSession == session, DrimeAccountStore.account?.id == startedAccount else { throw CancellationError() }
        let mine = known, all = Rules.union(mine, stored)
        if all != mine { change { $0.known = all } }
        if let root, Rules.incomplete(stored, known: mine) {
            do { try await write(all, in: root, replacing: read) } catch {
                if error is CancellationError { throw error }
                Log.note("backup: the list of folders could not be saved in Drime, the next listing tries again")
            }
        }
        // (folders in other workspaces stay in the list, for installs that show them)
        return library.map { l in all.filter { ($0.workspace ?? 0) == l } } ?? all
    }

    /// The copies it was made from go to the trash only once Drime proves it holds the new one.
    private func write(_ l: [BackupLocation], in root: DrimeEntry, replacing old: [Int64]) async throws {
        let dir = FileManager.default.temporaryDirectory
        let file = dir.appendingPathComponent("folders-\(UUID().uuidString).json"), body = dir.appendingPathComponent("folders-body-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: body) }
        try JSONEncoder().encode(LocationFile(version: 1, folders: l)).write(to: file, options: .atomic)
        let (sha, size) = try BackupEngine.sha256(of: file), api = DrimeAPI.shared
        let u = DrimeAPI.Upload(file: file, name: LocationFile.name, size: size, mime: "application/json", parentID: root.id,
                                sha256: sha, lastModified: Int64(Date().timeIntervalSince1970 * 1000), workspace: root.workspaceId ?? 0)
        var r = try api.directUploadRequest(u, body: body)
        r.httpBody = try Data(contentsOf: body)
        let (d, resp) = try await api.send(r, retries: 1)
        let entry = try DrimeAPI.uploadResult(d, resp)
        guard try await api.verify(entry.id, sha256: sha) else { throw DrimeError.integrity }
        try? await api.trash(old.filter { $0 != entry.id })
    }
}
