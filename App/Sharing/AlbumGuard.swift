import Foundation

/// Who and what the owner doesn't want to see in shared albums, and which albums of other people they let in. An album somebody shares
/// appears only after its owner's name was shown (`SharedAlbums.invitations`).
///
/// Drime knows no blocking, so this is the app's own: the list hides on all devices of the owner (a file of each device in the
/// folder "Shared"), and nothing changes for the other people.
@MainActor @Observable
final class AlbumGuard {
    static let shared = AlbumGuard()

    private(set) var list = GuardList() { didSet { sort() } }
    private(set) var blocked = Set<Int64>()
    private(set) var hiddenAlbums = Set<Int64>()
    private(set) var letIn = Set<Int64>()
    private(set) var photos = Set<Int64>()
    private(set) var comments = Set<Int64>()
    /// Something in `list` that Drime has not been told
    @ObservationIgnored private var unsent = false
    @ObservationIgnored private var account: Int64?
    @ObservationIgnored private var read: [Int64: GuardList] = [:]
    @ObservationIgnored private var working = false

    private struct Saved: Codable { var account: Int64; var list: GuardList; var unsent: Bool }
    private static var store: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drime", isDirectory: true).appendingPathComponent("shared-hidden.json")
    }

    private var unreadable = false

    private init() {
        guard FileManager.default.fileExists(atPath: Self.store.path) else { return }
        guard let d = try? Data(contentsOf: Self.store), let s = try? JSONDecoder().decode(Saved.self, from: d) else {
            unreadable = true
            let backup = Self.store.deletingPathExtension().appendingPathExtension("\(Int(Date().timeIntervalSince1970)).bad")
            try? FileManager.default.copyItem(at: Self.store, to: backup)
            Log.note("shared albums: shared-hidden.json could not be read, kept backup and will merge from Drime first")
            return
        }
        account = s.account; unsent = s.unsent; list = s.list
        sort()   // (in an initializer didSet is not called)
    }

    private func sort() {
        blocked = list.ids(.person, hidden: true); hiddenAlbums = list.ids(.album, hidden: true); letIn = list.ids(.album, hidden: false)
        photos = list.ids(.photo, hidden: true); comments = list.ids(.comment, hidden: true)
    }

    private func save() {
        guard let account, !SharedAlbums.shared.isSample, let d = try? JSONEncoder().encode(Saved(account: account, list: list, unsent: unsent)) else { return }
        try? FileManager.default.createDirectory(at: Self.store.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: Self.store, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// `known`: the albums of others that were on this device before there was such a list. They were let in long ago.
    func begin(_ account: Int64, known: [SharedAlbums.Album] = []) {
        guard self.account != account else { return }
        self.account = account; read = [:]
        // If local state was unreadable, do not push fresh defaults over remote hides/blocks before merging.
        unsent = !unreadable && !known.isEmpty
        var l = GuardList()
        // Ancient timestamp so any explicit hidden: true decision from another device always wins.
        for a in known { l.set(.album, a.folderID, hidden: false, name: a.name, at: 0) }
        list = l
        guard !unreadable else { return }
        guard let d = try? JSONEncoder().encode(Saved(account: account, list: l, unsent: unsent)) else { return }
        try? FileManager.default.createDirectory(at: Self.store.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: Self.store, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Disconnect
    func forget() {
        account = nil; read = [:]; unsent = false; unreadable = false; list = GuardList()
        try? FileManager.default.removeItem(at: Self.store)
    }

    // MARK: What the screens ask

    var isEmpty: Bool { blocked.isEmpty && hiddenAlbums.isEmpty && photos.isEmpty && comments.isEmpty }
    func hides(_ a: SharedAlbums.Album) -> Bool { !a.mine && (hiddenAlbums.contains(a.folderID) || a.ownerID.map(blocked.contains) == true) }
    func hides(_ r: SharedRow) -> Bool { photos.contains(r.file.id) || r.writer.map(blocked.contains) == true }
    func hides(_ c: TalkComment) -> Bool { comments.contains(c.id) || c.user.map(blocked.contains) == true }

    /// Several at once: the pages are built anew only once
    func set(_ all: [(kind: GuardList.Kind, id: Int64, name: String?)], hidden: Bool) {
        guard !all.isEmpty else { return }
        var l = list
        let now = Date().timeIntervalSince1970
        for x in all { l.set(x.kind, x.id, hidden: hidden, name: x.name, at: now) }
        list = l; unsent = true; unreadable = false
        save()
        SharedAlbums.shared.guardChanged()
        guard !SharedAlbums.shared.isSample else { return }
        Task { await sync() }
    }

    // MARK: Drime

    /// Reads what the other devices know and sends what is new here. What doesn't work now is tried again at the next look into the albums.
    func sync() async {
        guard !working, let startedAccount = account, DrimeAPI.shared.isConnected, let device = Devices.shared.id else { return }
        let session = DrimeAPI.shared.accountSession
        func sameSession() -> Bool { account == startedAccount && DrimeAPI.shared.accountSession == session }
        working = true
        defer { working = false }
        do {
            for _ in 0..<3 {
                let api = DrimeAPI.shared
                guard let folder = try await SharedAlbums.shared.root(create: unsent), sameSession() else { return }
                let files = try await api.children(of: folder).filter { !$0.isFolder && GuardList.isOne($0.name) && ($0.fileSize ?? .max) <= GuardList.maxBytes }
                guard sameSession() else { return }
                for f in files where read[f.id] == nil {
                    let data = try await api.data(f.hash)
                    guard sameSession() else { return }
                    if let l = try? JSONDecoder().decode(GuardList.self, from: data) { read[f.id] = l }
                }
                let all = GuardList.merge([list] + files.compactMap { read[$0.id] })
                if all != list || unreadable { unreadable = false; list = all; save(); SharedAlbums.shared.guardChanged() }
                guard unsent else { return }
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("shared-hidden-\(UUID().uuidString).json")
                defer { try? FileManager.default.removeItem(at: file) }
                let sending = list
                try JSONEncoder().encode(sending).write(to: file, options: .atomic)
                let e = try await SharedAlbums.shared.send(file, name: GuardList.fileName(device), mime: "application/json", modified: Date(), into: folder)
                guard sameSession() else { return }
                read[e.id] = sending
                // this device's own earlier files, of those only what was read
                let old = files.filter { GuardList.isOne($0.name, of: device) && $0.id != e.id && read[$0.id] != nil }
                if !old.isEmpty { try? await api.eraseReplaced(old, in: folder) }
                guard sameSession() else { return }
                if list == sending { unsent = false; save(); return }   // else: changed meanwhile, once more
            }
        } catch { Log.note("shared albums: the list of what is hidden was not synced") }
    }
}
