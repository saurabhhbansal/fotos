import Foundation
import Photos
import UniformTypeIdentifiers

enum SharingError: LocalizedError {
    case notConnected, unknownAlbum, notOwner, noAddress, unknownPerson, holdsBackup, wrongFolder, listing, newerNotes, unknownPeople
    /// Turning a link off didn't work. `sure`: Drime said that it is still there. `why`: its reason, if it gave one
    case linkStillOn(sure: Bool, why: String?)

    var errorDescription: String? {
        switch self {
        case .notConnected: String(localized: "Connect Drime to share albums.")
        case .unknownAlbum: String(localized: "This shared album is no longer available.")
        case .notOwner: String(localized: "Only the owner of this album can do this.")
        case .noAddress: String(localized: "Enter one complete e-mail address.")
        case .unknownPerson: String(localized: "Drime didn’t say who this person is, so access can’t be changed here. Change it on drime.cloud.")
        case .holdsBackup: String(localized: "Your backup relies on a file in this album, so the album was not deleted. You can stop sharing it.")
        case .wrongFolder: String(localized: "Drime didn’t copy this item into the shared album.")
        case .listing: String(localized: "Drime didn’t return the albums shared with you.")
        case .unknownPeople: String(localized: "Drime didn’t say who has access, so sharing can’t be stopped here. Stop it on drime.cloud, or delete the album.")
        case .linkStillOn(true, let why):
            String(localized: "The link is still on: anyone who has it can open the album.") + " " + (why ?? String(localized: "Try again in a moment."))
        case .linkStillOn(false, let why):
            (why ?? String(localized: "Drime can’t be reached.")) + " " + String(localized: "The link is probably still on, and anyone who has it can open the album. Check your connection and try again.")
        case .newerNotes: String(localized: "This album was changed by a newer version of the app. Update to add photos.")
        }
    }

    /// What to tell the user, without pretending to know more than Drime said.
    static func text(_ e: Error) -> String {
        switch e {
        case DrimeError.http(403, let m): String(localized: "Drime didn’t allow this.") + (m.isEmpty ? "" : " (\(m))")
        case DrimeError.http(404, _): String(localized: "Drime can’t find this album, or it is no longer shared with you.")
        case DrimeError.http(422, let m): String(localized: "Drime didn’t accept this.") + (m.isEmpty ? "" : " (\(m))")
        // (made by the app itself after a while, it has no text of its own but its number)
        case let u as URLError where u.code != .cancelled: String(localized: "Drime can’t be reached. Check your connection and try again.")
        default: e.localizedDescription
        }
    }
}

/// Albums shared between people who use this app, on nothing but Drime's own accounts.
///
/// An album is a folder ("Shared/<name>" in the app's folder in the owner's Drime) shared with Drime's own permissions.
/// Photos in it are copies made by Drime from the backup; the backup itself is never moved or shared. The albums appear
/// next to the iCloud Shared Albums and, like those, live in `PhotoIndex.sharedItems` only: not in the timeline, its
/// counts, the backup, the analysis or Free Up Space.
@MainActor @Observable
final class SharedAlbums {
    static let shared = SharedAlbums()
    nonisolated static let folderName = "Shared"
    nonisolated static func albumID(_ folder: Int64) -> String { "drimeshare-\(folder)" }
    nonisolated static func itemID(_ entry: Int64) -> String { "sharedfile-\(entry)" }
    nonisolated static func entry(of item: String) -> Int64? { item.hasPrefix("sharedfile-") ? Int64(item.dropFirst("sharedfile-".count)) : nil }

    struct Person: Codable, Identifiable, Hashable {
        var userID: Int64?
        var email: String
        var name: String?
        var canEdit: Bool?
        var id: String { userID.map(String.init) ?? email.lowercased() }
    }

    struct Album: Codable, Identifiable {
        var folderID: Int64
        var hash: String
        var name: String
        var mine: Bool
        /// nil = Drime did not say; it decides when adding is tried
        var canAdd: Bool?
        var owner: String?
        /// Drime's number of the owner's account, and the address: names can be made up
        var ownerID: Int64? = nil
        var ownerEmail: String? = nil
        var people: [Person]
        /// Drime has told who has access (an empty `people` then means nobody)
        var peopleKnown: Bool?
        var rows: [SharedRow]
        /// The public link made here, the library album it was made from, and the items of that album that are in it
        var link: DrimeLink?
        var source: String?
        var copied: [String]?
        /// What the owner chose for people invited from now on: may they add photos? (nil = not chosen)
        var guestsAdd: Bool?
        /// Anybody invited can add photos (nobody there yet: whoever comes)
        var letsAdd: Bool { people.isEmpty ? guestsAdd ?? false : people.contains { $0.canEdit == true } }
        var id: String { SharedAlbums.albumID(folderID) }
        var folder: DrimeEntry {
            DrimeEntry(id: folderID, name: name, type: "folder", hash: hash, parentId: nil, fileSize: nil, fileHash: nil,
                       mime: nil, capturedAt: nil, clientLastModified: nil, createdAt: nil, thumbnailURL: nil)
        }
    }

    private(set) var albums: [Album] = []
    private(set) var refreshing = false
    /// Why the last refresh was incomplete, for the Shared Albums screen
    private(set) var problem: String?

    /// Kept on this iPhone so the albums show at once and offline (own file; belongs to one Drime account).
    private struct Saved: Codable {
        var account: Int64
        var albums: [Album]
        /// every folder ever seen as a shared album: copies in there are never taken for a backup
        var folders: [Int64]
    }
    @ObservationIgnored private var account: Int64?
    @ObservationIgnored private var folders = Set<Int64>()
    @ObservationIgnored private var ownFoldersListed = false
    @ObservationIgnored private var refreshed = Date.distantPast
    @ObservationIgnored private var running: Task<Void, Never>?
    /// notes already read, by Drime entry (a file's content never changes: a new version is a new entry)
    @ObservationIgnored private var notes: [Int64: SharedManifest] = [:]
    /// folders with notes of this app (albums even while they are empty)
    @ObservationIgnored private var hasNotes = Set<Int64>()
    /// items shown by the last build, so previews of what is gone can be dropped
    @ObservationIgnored private var published = Set<String>()
    private var api: DrimeAPI { DrimeAPI.shared }

    private static var store: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drime", isDirectory: true).appendingPathComponent("shared-albums.json")
    }

    private init() {
        guard let d = try? Data(contentsOf: Self.store), let s = try? JSONDecoder().decode(Saved.self, from: d) else { return }
        account = s.account; albums = s.albums; folders = Set(s.folders)
        published = Set(s.albums.flatMap(\.rows).map { Self.itemID($0.file.id) })
        AlbumGuard.shared.begin(s.account, known: s.albums.filter { !$0.mine })
    }

    private func save() {
        guard let account else { return }
        let s = Saved(account: account, albums: albums, folders: folders.sorted())
        guard let d = try? JSONEncoder().encode(s) else { return }
        try? FileManager.default.createDirectory(at: Self.store.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: Self.store, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Called once at launch: a copy in a shared album must never be taken for a photo's backup. It has the same
    /// SHA-256, but goes away with the album, or when somebody removes it there.
    nonisolated static func install() {
        DrimeAPI.shared.isSharedCopy = { entry in try await SharedAlbums.shared.holds(entry) }
    }

    private func holds(_ e: DrimeEntry) async throws -> Bool {
        _ = try await user()
        // after a reinstall nothing is known yet: list the own shared folders before trusting any match
        if !ownFoldersListed { _ = try await ownFolders() }
        var parent = e.parentId
        if parent == nil { parent = try await api.entry(e.id).parentId }
        guard let parent else { return false }
        if folders.contains(parent) { return true }
        return try await AlbumSync.shared.holds(parent)   // the same for copies of iCloud Shared Albums
    }

    /// The connected account; what belongs to another one is forgotten.
    private func user() async throws -> Int64 {
        guard api.isConnected else { throw SharingError.notConnected }
        let id: Int64
        if let a = DrimeAccountStore.account, a.id > 0 { id = a.id } else { id = try await api.me().id }
        if account != id {
            account = id; albums = []; folders = []; notes = [:]; ownFoldersListed = false; refreshed = .distantPast
        }
        AlbumGuard.shared.begin(id)
        return id
    }

    // MARK: Sample for the walkthrough

    #if DEBUG && targetEnvironment(simulator)
    private(set) var isSample = false
    func sample(linked: Bool) {
        isSample = true; account = 1
        guard linked else { return }
        albums = [Album(folderID: 1, hash: "x", name: "Summer", mine: true, canAdd: true, owner: nil, people: [], peopleKnown: true, rows: [],
                        link: DrimeLink(hash: "sample", download: true, expires: nil, locked: false), source: "sample-album", copied: [])]
    }
    /// An album of somebody else with a like and a comment, and an invitation
    func sampleTalk() {
        isSample = true; account = 1
        let now = Date()
        var rows: [SharedRow] = []
        for i in 1...8 {
            let added: Date = now.addingTimeInterval(Double(-60 * i)), taken: Date = now.addingTimeInterval(Double(-3600 * i)), anna = i < 7
            let file = SharedFile(id: Int64(900 + i), hash: "s\(i)", name: "IMG_\(i).JPG", type: "image", created: added)
            rows.append(SharedRow(file: file, taken: taken, writer: anna ? 7 : 8, writerName: anna ? "Anna Meyer" : "Ben Ode"))
        }
        albums = [Album(folderID: 3, hash: "z", name: "Summer", mine: false, canAdd: false, owner: "Anna Meyer", ownerID: 7, people: [], peopleKnown: true, rows: rows),
                  Album(folderID: 4, hash: "w", name: "Hike", mine: false, canAdd: false, owner: "Carla Diaz", ownerID: 9, ownerEmail: "carla@example.com", people: [], peopleKnown: true, rows: [])]
        AlbumGuard.shared.set([(.album, 3, "Summer")], hidden: false)
        AlbumTalk.shared.sample(folder: 3, [
            TalkComment(id: 1, entry: 901, user: 8, name: "Ben Ode", text: "👍", at: now.addingTimeInterval(-50)),
            TalkComment(id: 2, entry: 901, user: 8, name: "Ben Ode", text: "What a view!", at: now.addingTimeInterval(-40)),
            TalkComment(id: 3, entry: 907, user: 7, name: "Anna Meyer", text: "👍", at: now.addingTimeInterval(-30))])
    }
    #else
    let isSample = false
    #endif

    // MARK: What the screens ask

    func album(_ id: String) -> Album? { visible.first { $0.id == id } }
    /// Photos can be added (own album, or shared with edit permission; unknown = Drime decides).
    func canAdd(_ id: String) -> Bool { album(id).map { $0.mine || $0.canAdd != false } ?? false }
    var mine: [Album] { visible.filter(\.mine) }
    var withMe: [Album] { visible.filter { !$0.mine } }
    /// Nothing of an account that is no longer connected
    private var visible: [Album] {
        let hidden = AlbumGuard.shared
        return reachable.filter { $0.mine || !hidden.hides($0) && hidden.letIn.contains($0.folderID) }.map { a in
            guard a.rows.contains(where: { hidden.hides($0) }) else { return a }
            var a = a
            a.rows.removeAll { hidden.hides($0) }
            return a
        }
    }
    /// Albums of other people that this account has not let in yet: only who invites is shown.
    var invitations: [Album] {
        let hidden = AlbumGuard.shared
        return reachable.filter { !$0.mine && !hidden.hides($0) && !hidden.letIn.contains($0.folderID) }
    }
    /// The owner blocked somebody, hid something or let an album in
    func guardChanged() {
        for id in AlbumGuard.shared.photos.map(Self.itemID) where published.contains(id) { OfflineStore.shared.remove(id) }
        publish()
    }
    private var reachable: [Album] {
        if isSample { return albums }
        guard api.isConnected || api.needsReconnect, let account, DrimeAccountStore.account.map({ $0.id == account }) ?? true else { return [] }
        return albums
    }

    /// The albums in the catalog's terms, merged into `PhotoIndex.sharedItems` / `sharedAlbums` after each build.
    func catalog() -> (items: [String: CatalogItem], albums: [SharedAlbum], thumbs: [Int64: String]) {
        var items: [String: CatalogItem] = [:], list: [SharedAlbum] = [], thumbs: [Int64: String] = [:]
        home = [:]
        for a in visible {
            var members: [String] = []
            for r in a.rows {
                let id = Self.itemID(r.file.id)
                items[id] = Self.item(id, r)
                home[id] = a.id
                members.append(id)
                if let t = r.file.thumbnail { thumbs[r.file.id] = t }
            }
            list.append(SharedAlbum(id: a.id, localID: a.id, title: a.name, members: members,
                                    start: a.rows.first?.taken, end: a.rows.last?.taken))
        }
        return (items, list, thumbs)
    }

    /// item → its album, as of the last build
    @ObservationIgnored private var home: [String: String] = [:]
    /// Where a photo of a shared album lies
    func place(of item: String) -> (album: Album, entry: Int64)? {
        guard let entry = Self.entry(of: item), let a = home[item].flatMap(album) else { return nil }
        return (a, entry)
    }

    private static func item(_ id: String, _ r: SharedRow) -> CatalogItem {
        let offset = r.offset ?? TimeZone.current.secondsFromGMT(for: r.taken)
        let ratio = r.ratio ?? Ledger.shared.extras[id]?.ratio ?? 1
        let asset = Asset(id: id, isImage: !r.file.isVideo, isFavorite: false,
                          date: r.taken.addingTimeInterval(TimeInterval(offset)), ratio: ratio, durationMs: r.durationMs,
                          livePhotoVideoId: r.liveHash.map { _ in "live-\(id)" }, city: nil, country: nil)
        return CatalogItem(asset: asset, source: .cloud(r.file.id), token: "~s\(r.file.id)", taken: r.taken, offset: offset,
                           width: 0, height: 0, latitude: nil, longitude: nil, filename: SharedText.fileName(r.file.name),
                           size: r.file.size, mime: r.file.mime, entryID: r.file.id, entryHash: r.file.hash,
                           liveHash: r.liveHash, tags: [])
    }

    /// Disconnect: nothing of the account (and of the people in its albums) stays on the iPhone.
    func forget() {
        running?.cancel()
        for id in published { OfflineStore.shared.remove(id) }
        account = nil; albums = []; folders = []; notes = [:]; hasNotes = []; published = []
        ownFoldersListed = false; refreshed = .distantPast; problem = nil; home = [:]
        AlbumGuard.shared.forget(); AlbumTalk.shared.forget()
        try? FileManager.default.removeItem(at: Self.store)
    }

    /// The rest of the app follows a moment later: with a big library, or while a backup runs, that takes a while, and
    /// nobody should wait for it to see that an album was made.
    private func publish() {
        if !isSample { save() }
        let now = Set(albums.flatMap(\.rows).map { Self.itemID($0.file.id) })
        for id in published.subtracting(now) { OfflineStore.shared.remove(id) }
        published = now
        PhotoIndex.shared.rebuild()
        Task { await PhotoIndex.shared.settled(); AlbumActions.changed() }
    }

    // MARK: Reading

    /// At most every ten minutes unless asked for.
    func refresh(force: Bool = false) async {
        guard api.isConnected else { return }
        if let running { await running.value; if !force { return } }
        guard force || Date().timeIntervalSince(refreshed) > 600 else { return }
        let t = Task { await load() }
        running = t; refreshing = true
        await t.value
        running = nil; refreshing = false
    }

    private func load() async {
        var trouble: String?
        do {
            let me = try await user()
            let known = Set(albums.map(\.folderID))
            let own = try await ownFolders()
            // before the albums of others are shown: who is blocked on another device
            await AlbumGuard.shared.sync()
            var list: [Album] = []
            for f in own { list.append(try await read(f, mine: true, me: me)) }
            do {
                list += try await others(me: me, own: Set(own.map(\.id)))
            } catch {
                if Task.isCancelled { return }
                trouble = SharingError.text(error)
                list += albums.filter { !$0.mine }   // keep what was known
            }
            guard !Task.isCancelled else { return }
            // made or left while this was loading
            let now = Set(albums.map(\.folderID)), read = Set(list.map(\.folderID))
            list.removeAll { known.contains($0.folderID) && !now.contains($0.folderID) }
            list += albums.filter { !known.contains($0.folderID) && !read.contains($0.folderID) }
            albums = list.map(keepingOwn)
            folders.formUnion(list.map(\.folderID))
            refreshed = Date()
            publish()
        } catch {
            trouble = SharingError.text(error)
            Log.note("shared albums: not refreshed")
        }
        problem = trouble
    }

    private func others(me: Int64, own: Set<Int64>) async throws -> [Album] {
        let found = try await api.foldersSharedWithMe()
        // a reply that contains own folders is not the list that was asked for: show none of it
        guard !found.contains(where: { own.contains($0.entry.id) }) else { throw SharingError.listing }
        var out: [Album] = []
        for f in found.prefix(100) where !(f.users ?? []).contains(where: { $0.owns == true && $0.id == me }) {
            folders.insert(f.entry.id)
            do {
                var a = try await read(f.entry, mine: false, me: me, users: f.users)
                a.canAdd = f.canAdd
                // any folder can be shared; only those with photos, or made by this app, are albums
                if !a.rows.isEmpty || hasNotes.contains(f.entry.id) { out.append(a) }
            } catch let e where Self.gone(e) { continue }
        }
        return out
    }

    private static func gone(_ e: Error) -> Bool {
        switch e { case DrimeError.http(403, _), DrimeError.http(404, _): true; default: false }
    }

    /// "Shared" in the app's folder; nil if there is none and it is not to be made.
    func root(create: Bool) async throws -> DrimeEntry? {
        if create { return try await api.folder(named: Self.folderName, in: try await api.ownAppFolder()) }
        guard let home = try await api.appFolder(create: false) else { return nil }
        return try await api.children(of: home, type: "folder").first { $0.isFolder && $0.name == Self.folderName }
    }

    private func ownFolders() async throws -> [DrimeEntry] {
        guard let r = try await root(create: false) else { ownFoldersListed = true; return [] }
        let list = try await api.children(of: r, type: "folder").filter(\.isFolder)
        if !Set(list.map(\.id)).isSubset(of: folders) { folders.formUnion(list.map(\.id)); save() }
        ownFoldersListed = true
        return list
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    private static let isoPlain = ISO8601DateFormatter()

    private static func listed(_ e: DrimeEntry) -> SharedFile {
        func date(_ s: String?) -> Date? { s.flatMap { iso.date(from: $0) ?? isoPlain.date(from: $0) } }
        return SharedFile(id: e.id, hash: e.hash, name: e.name, type: e.type, mime: e.mime, size: e.fileSize,
                          captured: date(e.capturedAt), modified: e.clientLastModified.map { Date(timeIntervalSince1970: Double($0) / 1000) },
                          created: date(e.createdAt), thumbnail: e.thumbnailURL)
    }

    /// The newest notes of each writer (Drime entry IDs grow).
    private func readNotes(_ files: [DrimeEntry]) async -> [SharedManifest] {
        var newest: [String: DrimeEntry] = [:]
        for f in files where !f.isFolder && SharedManifest.isManifest(f.name) && (f.fileSize ?? .max) <= SharedManifest.maxBytes {
            let writer = String(f.name.dropFirst(SharedManifest.prefix.count).prefix { $0.isNumber })
            if (newest[writer]?.id ?? 0) < f.id { newest[writer] = f }
        }
        var out: [SharedManifest] = []
        for (writer, f) in newest.sorted(by: { $0.value.id < $1.value.id }).suffix(SharedManifest.maxFiles) {
            guard let expected = Int64(writer) else { continue }
            if notes[f.id] == nil, let d = try? await api.data(f.hash), let m = SharedManifest.read(d), m.writer == expected { notes[f.id] = m }
            if let m = notes[f.id], m.writer == expected { out.append(m) }
        }
        return out
    }

    private func read(_ f: DrimeEntry, mine: Bool, me: Int64, users listed: [DrimeUser]? = nil) async throws -> Album {
        let files = try await api.children(of: f)
        if files.contains(where: { SharedManifest.isManifest($0.name) }) { hasNotes.insert(f.id) }
        let rows = SharedRow.build(files.map(Self.listed), notes: SharedMerge.merge(await readNotes(files)))
        let old = albums.first { $0.folderID == f.id }
        var users = listed
        if users == nil { users = (try? await api.sharedFolder(f.id))?.users }
        let owner = users?.first { $0.owns == true }
        return Album(folderID: f.id, hash: f.hash, name: SharedText.title(f.name, fallback: String(localized: "Shared Album")), mine: mine,
                     canAdd: mine ? true : old?.canAdd, owner: owner.flatMap(Self.label) ?? old?.owner,
                     ownerID: owner?.id ?? old?.ownerID, ownerEmail: owner.map { SharedText.title($0.email, fallback: "") } ?? old?.ownerEmail,
                     people: users.map { Self.people($0, me: me, known: old?.people ?? []) } ?? old?.people ?? [],
                     peopleKnown: users != nil ? true : old?.peopleKnown, rows: rows,
                     link: old?.link, source: old?.source, copied: old?.copied, guestsAdd: old?.guestsAdd)
    }

    /// Reading takes a while, and what was done here meanwhile counts: the link, the choice for guests, the copied items.
    private func keepingOwn(_ read: Album) -> Album {
        guard let now = albums.first(where: { $0.folderID == read.folderID }) else { return read }
        var a = read
        a.link = now.link; a.guestsAdd = now.guestsAdd; a.source = now.source; a.copied = now.copied
        return a
    }

    private static func label(_ u: DrimeUser) -> String? {
        let n = SharedText.title(u.name ?? u.email, fallback: "")
        return n.isEmpty ? nil : n
    }

    /// Everybody but the owner and this account. What Drime leaves out about a permission stays as last set here.
    private static func people(_ users: [DrimeUser], me: Int64, known: [Person]) -> [Person] {
        users.filter { $0.owns != true && $0.id != me }.prefix(200).map { u in
            let old = known.first { ($0.userID != nil && $0.userID == u.id) || $0.email.lowercased() == u.email.lowercased() }
            return Person(userID: u.id ?? old?.userID, email: SharedText.title(u.email, fallback: ""), name: label(u), canEdit: u.canEdit ?? old?.canEdit)
        }
    }

    // MARK: Own albums

    /// `plain`: for a link. Its visitors see every file, so this app's own notes stay out.
    func create(_ rawName: String, plain: Bool = false) async throws -> String {
        if isSample {
            try await Task.sleep(for: .seconds(1))
            albums.append(Album(folderID: 2, hash: "y", name: rawName, mine: true, canAdd: true, owner: nil, people: [], peopleKnown: true, rows: []))
            return Self.albumID(2)
        }
        let me = try await user()
        guard let r = try await root(create: true) else { throw DrimeError.invalidResponse }
        let taken = Set(try await api.children(of: r, type: "folder").map { $0.name.lowercased() })
        let base = SharedText.folderName(rawName, fallback: String(localized: "Shared Album"))
        var name = base, n = 2
        while taken.contains(name.lowercased()) { name = "\(base) \(n)"; n += 1 }
        let f = try await api.createFolder(name, in: r)
        guard f.isFolder, !f.hash.isEmpty else { throw DrimeError.invalidResponse }
        folders.insert(f.id)
        albums.append(Album(folderID: f.id, hash: f.hash, name: name, mine: true, canAdd: true, owner: nil, people: [], peopleKnown: true, rows: []))
        // marks the folder as an album of this app for the people it is shared with, even while it is empty
        if !plain { Task { try? await write(SharedManifest(writer: me, writerName: Self.myName), to: f, me: me, replacing: []) } }
        publish()
        return Self.albumID(f.id)
    }

    // MARK: From a library album

    /// The shared album that holds the copies of a library album, for its link and for the people invited to it. Made
    /// once; after that only what is missing goes in.
    func folder(for source: String, named name: String, plain: Bool) async throws -> String {
        if let a = album(source), a.mine { return source }
        _ = try await user()
        let there = Set(try await ownFolders().map(\.id))
        if let a = mine.first(where: { $0.source == source && there.contains($0.folderID) }) { return a.id }
        let id = try await create(name, plain: plain)
        change(id) { $0.source = source; $0.copied = [] }
        save()
        return id
    }
    func copies(of source: String) -> Album? { album(source).flatMap { $0.mine ? $0 : nil } ?? mine.first { $0.source == source } }
    /// Items of the library album that are not in it yet. An album that was not made from one is complete.
    func missing(_ ids: [String], in id: String) -> [String] {
        guard let a = album(id), a.source != nil else { return [] }
        let there = Set(a.copied ?? [])
        return ids.filter { !there.contains($0) }
    }

    /// Asks Drime, which may have been told something else in the meantime. Like all calls for the link it gives up after a while:
    /// the session would wait for a connection for up to a day.
    @discardableResult
    func readLink(_ id: String) async throws -> DrimeLink? {
        let a = try own(id), api = self.api, folder = a.folderID
        if isSample { return a.link }
        var l = try await DrimeAPI.within(20) { try await api.link(of: folder) }
        if l?.hash == a.link?.hash, l?.locked == nil { l?.locked = a.link?.locked }   // not told: what was set here
        change(id) { $0.link = l }
        save()
        return l
    }
    func setLink(_ id: String, password: String?, expires: Date?, download: Bool) async throws -> DrimeLink {
        let api = self.api, folder = try own(id).folderID
        let there = try await DrimeAPI.within(20) { try await api.link(of: folder) } != nil
        let l = try await DrimeAPI.within(30) { try await api.setLink(of: folder, exists: there, password: password, expires: expires, download: download) }
        change(id) { $0.link = l }
        save()
        return l
    }
    /// Returns when Drime has said that it is off.
    func removeLink(_ id: String) async throws {
        let api = self.api, folder = try own(id).folderID
        do { if !isSample { try await DrimeAPI.within(25) { try await api.removeLink(of: folder) } } } catch let failure {
            if failure is CancellationError { throw failure }
            // only the answer may have been lost
            let why = failure is URLError ? nil : SharingError.text(failure)
            let left: DrimeLink?
            do { left = try await readLink(id) } catch { throw SharingError.linkStillOn(sure: false, why: why) }
            if left != nil { throw SharingError.linkStillOn(sure: true, why: why) }
        }
        change(id) { $0.link = nil }
        save()
    }

    private static var myName: String? {
        DrimeAccountStore.account?.displayName.map { SharedText.title($0, fallback: "") }.flatMap { $0.isEmpty ? nil : $0 }
    }

    private func own(_ id: String) throws -> Album {
        guard let a = album(id) else { throw SharingError.unknownAlbum }
        guard a.mine else { throw SharingError.notOwner }
        return a
    }

    private func change(_ id: String, _ f: (inout Album) -> Void) {
        if let i = albums.firstIndex(where: { $0.id == id }) { f(&albums[i]) }
    }

    func rename(_ id: String, to raw: String) async throws {
        let a = try own(id)
        let name = SharedText.folderName(raw, fallback: a.name)
        guard name != a.name else { return }
        try await api.rename(a.folderID, to: name)
        change(id) { $0.name = name }
        publish()
    }

    /// Shares the album with one person. The screens call this only after the address and permission were confirmed.
    /// false = Drime took the invitation but does not list the person (yet).
    func invite(_ raw: String, canEdit: Bool, to id: String) async throws -> Bool {
        let a = try own(id)
        let me = try await user()
        guard let email = SharedText.email(raw) else { throw SharingError.noAddress }
        let users = try await api.share(a.folderID, email: email, canEdit: canEdit)
        let listed = users.contains { $0.email.lowercased() == email.lowercased() }
        change(id) { album in
            album.people = Self.people(users, me: me, known: album.people); album.peopleKnown = true
            if let i = album.people.firstIndex(where: { $0.email.lowercased() == email.lowercased() }) { album.people[i].canEdit = canEdit }
        }
        save()
        return listed
    }

    func setPermission(_ p: Person, canEdit: Bool, in id: String) async throws {
        let a = try own(id)
        let me = try await user()
        guard let uid = p.userID else { throw SharingError.unknownPerson }
        let users = try await api.changePermission(a.folderID, user: uid, canEdit: canEdit)
        change(id) { album in
            album.people = Self.people(users, me: me, known: album.people); album.peopleKnown = true
            if let i = album.people.firstIndex(where: { $0.userID == uid }) { album.people[i].canEdit = canEdit }
        }
        save()
    }

    /// Everybody in the album at once, and whoever is invited later.
    func setGuestsAdd(_ on: Bool, in id: String) async throws {
        let others = try own(id).people.filter { $0.canEdit != on }
        for p in others where p.userID != nil { try await setPermission(p, canEdit: on, in: id) }
        if others.contains(where: { $0.userID == nil }) { throw SharingError.unknownPerson }
        change(id) { $0.guestsAdd = on }
        save()
    }

    func removePerson(_ p: Person, from id: String) async throws {
        let a = try own(id)
        let me = try await user()
        guard let uid = p.userID else { throw SharingError.unknownPerson }
        let users = try await api.unshare(a.folderID, user: uid)
        change(id) { $0.people = Self.people(users, me: me, known: $0.people); $0.peopleKnown = true }
        save()
        if users.contains(where: { $0.id == uid }) { throw DrimeError.invalidResponse }   // still has access
    }

    /// Takes everybody's access away, also that of the public link; the album stays with its owner.
    func stopSharing(_ id: String) async throws {
        try await removeLink(id)
        guard try own(id).peopleKnown == true else { throw SharingError.unknownPeople }
        // Drime's answer to each removal is the list of who is left
        var steps = 0
        while let p = try own(id).people.first, steps < 300 { try await removePerson(p, from: id); steps += 1 }
    }

    /// Moves the album's folder, with the copies in it, to Drime's trash. The library and its backup are untouched.
    func delete(_ id: String) async throws {
        let a = try own(id)
        guard let r = try await root(create: false),
              try await api.children(of: r, type: "folder").contains(where: { $0.id == a.folderID }) else { throw SharingError.unknownAlbum }
        let inside = Set(try await api.children(of: a.folder).map(\.id))
        guard inside.isDisjoint(with: Self.backupEntries) else { throw SharingError.holdsBackup }
        // in the trash nobody else reaches it; take the access away first where Drime said who has it
        // (as far as it goes: an invitation nobody has answered yet can't be taken back one by one)
        if a.peopleKnown == true { try? await stopSharing(id) }
        // also one made on the web or before a reinstall, which this device may not know of
        try? await api.removeLink(of: a.folderID)
        try await api.trash([a.folderID])
        albums.removeAll { $0.id == id }
        publish()
    }

    /// Gives up access to somebody else's album.
    func leave(_ id: String) async throws {
        guard let a = album(id) else { throw SharingError.unknownAlbum }
        guard !a.mine else { throw SharingError.notOwner }
        try await api.leaveShare(a.folderID)
        albums.removeAll { $0.id == id }
        publish()
    }

    // MARK: Photos

    /// Every Drime file the backup knows or relies on.
    static var backupEntries: Set<Int64> { Ledger.shared.claimedEntries.union(Ledger.shared.cloud.keys) }

    struct Added { var done = 0, notBackedUp = 0, failed = 0; var reason: String? }

    /// Copied by Drime in one request
    private static let batch = 20

    /// Adds library items as copies made by Drime. Items not in Drime yet go through the normal backup first, so the
    /// album never holds the only copy. `progress`: finished items. `plain`: only the pictures and videos themselves,
    /// for the visitors of a link.
    func add(_ ids: [String], to id: String, plain: Bool = false, progress: @MainActor (Int) -> Void) async -> Added {
        var result = Added()
        do {
            let me = try await user()
            guard let a = album(id) else { throw SharingError.unknownAlbum }
            let folder = a.folder
            let before = try await api.children(of: folder)
            let mine = plain ? nil : try await ownNotes(before, me: me)
            let room = Room(folder, before, own: a.mine)
            var new: [SharedManifest.Item] = []
            var at = 0
            while at < ids.count {
                let part = ids[at..<min(ids.count, at + Self.batch)]
                do {
                    var sources: [Source] = []
                    for (n, assetID) in part.enumerated() {
                        progress(at + n)
                        try Task.checkCancellation()
                        if let s = await source(assetID) { sources.append(s) } else { result.notBackedUp += 1 }
                    }
                    let r = try await place(sources, in: room, plain: plain)
                    new += r.notes
                    result.done += r.done.count; result.failed += sources.count - r.done.count
                    if let e = r.error { result.reason = SharingError.text(e) }
                    if a.source != nil {
                        change(id) { $0.copied = ($0.copied ?? []) + r.done }
                        save()
                    }
                    if let e = r.error, BackupEngine.stops(e) { throw e }
                } catch {
                    result.reason = SharingError.text(error)
                    if error is CancellationError || BackupEngine.stops(error) { break }
                }
                at += Self.batch
            }
            result.failed = ids.count - result.done - result.notBackedUp
            if result.done > 0 {
                // capture times and Live Photo pairs; without them the photos are still in the album
                if let mine, !new.isEmpty {
                    try? await write(mine.manifest.updated(adding: new, present: Set(before.map(\.id))), to: folder, me: me, replacing: mine.files)
                }
                await reload(id)
            }
        } catch {
            result.failed = ids.count - result.done; result.reason = SharingError.text(error)
        }
        return result
    }

    /// What lies in the album's folder. A copy made by Drime keeps its name, and a file that has it already might be lost by that.
    @MainActor private final class Room {
        let folder: DrimeEntry, own: Bool
        private var files: [FileNames.There]
        init(_ folder: DrimeEntry, _ files: [DrimeEntry], own: Bool) {
            self.folder = folder; self.own = own
            self.files = files.filter { !$0.isFolder }.map(Self.there)
        }
        private static func there(_ e: DrimeEntry) -> FileNames.There {
            .init(id: e.id, name: e.name, sha: e.fileHash, video: TrashPages.isMedia(e) && (e.type == "video" || e.mime?.hasPrefix("video/") == true))
        }
        func added(_ e: [DrimeEntry]) { files += e.map(Self.there) }
        func file(_ name: String, sha: String) -> Int64? { files.first { $0.name.lowercased() == name.lowercased() && $0.sha == sha }?.id }

        /// Files with these names step aside. Not in other people's albums, and not if Drime refuses: then the copy gets a name of its own.
        func make(for names: [String]) async throws {
            let moves = FileNames.makingRoom(for: Set(names), among: files)
            guard !moves.isEmpty else { return }
            guard own else { throw NameTaken() }
            for m in moves {
                do { try await DrimeAPI.shared.rename(m.id, to: m.name) } catch DrimeError.http(let c, _) where (400..<500).contains(c) && c != 401 && c != 429 { throw NameTaken() }
                if let i = files.firstIndex(where: { $0.id == m.id }) { files[i].name = m.name }
            }
        }
    }
    private struct NameTaken: Error {}

    private func name(of entry: Int64) async throws -> String {
        if let n = Ledger.shared.cloud[entry]?.name { return n }
        return try await api.entry(entry).name
    }

    /// Several items with as few requests as possible; one by one where Drime does not take them together.
    private func place(_ list: [Source], in room: Room, plain: Bool) async throws -> (done: [String], notes: [SharedManifest.Item], error: Error?) {
        var done: [String] = [], notes: [SharedManifest.Item] = [], problem: Error?
        var named: [(source: Source, names: [String])] = []
        for s in list {
            let s = plain ? Source(item: s.item, main: s.main, live: nil) : s
            var names = [try await name(of: s.main)]
            if let l = s.live { names.append(try await name(of: l)) }
            named.append((s, names))
        }
        for part in FileNames.rounds(named, names: \.names) {
            if room.own, part.count > 1 {
                do {
                    try await room.make(for: part.flatMap(\.names))
                    let main = try await copies(part.map(\.source.main), into: room)
                    var live: [Int64: Int64] = [:]
                    let motions = Array(Set(part.compactMap(\.source.live)))
                    if !motions.isEmpty, let m = try? await copies(motions, into: room) { live = m }
                    done += part.map(\.source.item.asset.id)
                    notes += part.map(\.source).compactMap { s in main[s.main].map { note(s, $0, s.live.flatMap { live[$0] }) } }
                    continue
                } catch let e where Self.refused(e) {}    // nothing was copied
            }
            for (s, names) in part {
                do {
                    try Task.checkCancellation()
                    notes.append(try await place(s, names, in: room))
                    done.append(s.item.asset.id)
                } catch {
                    problem = error
                    if error is CancellationError || BackupEngine.stops(error) { return (done, notes, problem) }
                }
            }
        }
        return (done, notes, problem)
    }

    /// Copies several files at once: original → copy, as far as that is certain. Drime answers in the order it was asked;
    /// a size that does not fit shows that it did not this time, and then the copies are there without a note.
    private func copies(_ entries: [Int64], into room: Room) async throws -> [Int64: Int64] {
        let made = try await api.duplicate(entries, into: room.folder.id)
        switch SharedSafety.check(sources: Set(entries), copies: made.map { (id: $0.id, parent: $0.parentId) }, folder: room.folder.id) {
        case .ok(let ids):
            room.added(made)
            let known = Ledger.shared.cloud
            let fits = zip(entries, made).allSatisfy { e, m in
                guard let a = known[e]?.size, let b = m.fileSize else { return true }
                return a == b
            }
            return fits ? Dictionary(zip(entries, ids), uniquingKeysWith: { a, _ in a }) : [:]
        case .elsewhere(let ids):
            try? await api.trash(ids.filter { !Self.backupEntries.contains($0) })
            throw SharingError.wrongFolder
        case .none: throw SharingError.wrongFolder
        }
    }

    private struct Source { let item: CatalogItem; let main: Int64; let live: Int64? }

    /// The item's files in Drime, as it looks now (an edited photo is shared edited). nil = not in Drime.
    private func source(_ id: String) async -> Source? {
        guard let it = PhotoIndex.shared.item(id) else { return nil }
        switch it.source {
        case .cloud(let e):
            let live = it.liveHash.flatMap { h in Ledger.shared.cloud.values.first { $0.hash == h }?.entryID }
            return Source(item: it, main: e, live: live)
        case .local(let lid):
            guard await BackupEngine.shared.backUpNow([lid]).contains(lid) else { return nil }
            return Ledger.shared.record(local: lid).map { Self.source(it, $0) }
        case .freed(let lid):
            return Ledger.shared.record(local: lid).map { Self.source(it, $0) }
        }
    }

    private static func source(_ it: CatalogItem, _ r: BackupRecord) -> Source {
        if let e = r.editedEntryID { return Source(item: it, main: e, live: nil) }
        return Source(item: it, main: r.entryID, live: r.liveEntryID)
    }

    private func place(_ s: Source, _ names: [String], in room: Room) async throws -> SharedManifest.Item {
        do {
            try await room.make(for: names)
            let main = try await copy(s.main, into: room)
            var live: Int64?
            if let l = s.live { live = try? await copy(l, into: room) }
            return note(s, main, live)
        } catch let e where e is NameTaken || !room.own && Self.refused(e) {
            // somebody else's folder: Drime may not copy across accounts – send the file itself
            return note(s, try await upload(s, into: room), nil)
        }
    }

    private static func refused(_ e: Error) -> Bool {
        if e is NameTaken { return true }
        if case SharingError.wrongFolder = e { return true }
        if case DrimeError.http(let c, _) = e { return [403, 404, 422].contains(c) }
        return false
    }

    private func note(_ s: Source, _ entry: Int64, _ live: Int64?) -> SharedManifest.Item {
        let ratio = s.item.asset.ratio
        return SharedManifest.Item(entry: entry, added: Date().timeIntervalSince1970, taken: s.item.taken.timeIntervalSince1970,
                                   offset: s.item.offset, ratio: ratio == 1 ? nil : ratio, durationMs: s.item.asset.durationMs, live: live)
    }

    /// One file at a time, so it is certain which copy belongs to which original.
    private func copy(_ entry: Int64, into room: Room) async throws -> Int64 {
        var found: [(id: Int64, parent: Int64?)] = []
        let made = try await api.duplicate([entry], into: room.folder.id)
        for c in made {
            var parent = c.parentId
            if parent == nil { parent = try await api.entry(c.id).parentId }
            found.append((id: c.id, parent: parent))
        }
        switch SharedSafety.check(sources: [entry], copies: found, folder: room.folder.id) {
        case .ok(let ids): room.added(made); return ids[0]
        case .elsewhere(let ids):
            // the copy landed somewhere else, maybe next to the original in the library: take it away again
            let stray = ids.filter { !Self.backupEntries.contains($0) }
            try? await api.trash(stray)
            throw SharingError.wrongFolder
        case .none: throw SharingError.wrongFolder
        }
    }

    /// Several people put files there, so this one gets a name that only its content has.
    private func upload(_ s: Source, into room: Room) async throws -> Int64 {
        let o = try await MediaSource.shared.namedOriginal(s.item.asset.id, edited: true)
        defer { if o.temporary { try? FileManager.default.removeItem(at: o.url) } }
        let mime = UTType(filenameExtension: (o.name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let known = try await Task.detached(priority: .userInitiated) { try BackupEngine.sha256(of: o.url) }.value
        let name = FileNames.own(safeFilename(o.name), sha: known.0)
        if let there = room.file(name, sha: known.0) { return there }
        let e = try await send(o.url, name: name, mime: mime, modified: s.item.taken, into: room.folder, known: known)
        room.added([e])
        return e.id
    }

    /// `known`: its SHA-256 and size, if they were read already
    func send(_ file: URL, name: String, mime: String, modified: Date, into folder: DrimeEntry, known: (String, Int64)? = nil) async throws -> DrimeEntry {
        let sha: String, size: Int64
        if let known { (sha, size) = known }
        else { (sha, size) = try await Task.detached(priority: .userInitiated) { try BackupEngine.sha256(of: file) }.value }
        let u = DrimeAPI.Upload(file: file, name: name, size: size, mime: mime, parentID: folder.id, sha256: sha,
                                lastModified: Int64(modified.timeIntervalSince1970 * 1000))
        if size >= DrimeAPI.multipartCutoff { return try await api.multipartUpload(u) { _ in } }
        let body = FileManager.default.temporaryDirectory.appendingPathComponent("shared-body-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: body) }
        var r = try api.directUploadRequest(u, body: body)
        r.httpBody = try Data(contentsOf: body)
        let (d, resp) = try await api.send(r, retries: 1)
        return try DrimeAPI.uploadResult(d, resp)
    }

    /// Entries of an own album the owner may take out; in other albums only what this account added.
    func removable(_ ids: [String], from id: String) -> [String] {
        guard let a = album(id) else { return [] }
        if a.mine { return ids }
        let mine = Set(a.rows.filter { $0.writer != nil && $0.writer == account }.map { Self.itemID($0.file.id) })
        return ids.filter(mine.contains)
    }

    /// Moves copies in the album to Drime's trash – never a file the backup relies on, never one outside the folder.
    func remove(_ ids: [String], from id: String) async throws {
        let me = try await user()
        guard let a = album(id) else { throw SharingError.unknownAlbum }
        let chosen = Set(removable(ids, from: id))
        let wanted = Set(a.rows.filter { chosen.contains(Self.itemID($0.file.id)) }.flatMap { [$0.file.id] + [$0.liveID].compactMap { $0 } })
        let now = try await api.children(of: a.folder)
        let present = Set(now.map(\.id))
        let gone = SharedSafety.removable(wanted, inFolder: present, backup: Self.backupEntries)
        try await api.trash(gone)
        if let mine = try? await ownNotes(now, me: me) {
            try? await write(mine.manifest.updated(adding: [], present: present.subtracting(gone)), to: a.folder, me: me, replacing: mine.files)
        }
        await reload(id)
    }

    // MARK: Notes

    /// This account's notes in the folder, all versions combined (two iPhones may have written at once).
    private func ownNotes(_ files: [DrimeEntry], me: Int64) async throws -> (manifest: SharedManifest, files: [Int64]) {
        let own = files.filter { !$0.isFolder && SharedManifest.isManifest($0.name, of: me) && ($0.fileSize ?? .max) <= SharedManifest.maxBytes }
        var read: [SharedManifest] = []
        var readIDs: [Int64] = []
        for f in own.sorted(by: { $0.id < $1.id }).suffix(SharedManifest.maxFiles) {
            if notes[f.id] == nil {
                if let m = SharedManifest.read(try await api.data(f.hash)), m.writer == me { notes[f.id] = m }
            }
            if let m = notes[f.id], m.writer == me { read.append(m); readIDs.append(f.id) }
        }
        guard read.allSatisfy({ $0.version <= SharedManifest.currentVersion }) else { throw SharingError.newerNotes }
        let items = SharedMerge.merge(read).values.map(\.item).sorted { $0.entry < $1.entry }
        return (SharedManifest(writer: me, writerName: Self.myName, items: items), readIDs)
    }

    /// Uploads the new notes, then moves the versions they replace to the trash (exactly those that were read).
    private func write(_ m: SharedManifest, to folder: DrimeEntry, me: Int64, replacing old: [Int64]) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("shared-notes-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try JSONEncoder().encode(m).write(to: file, options: .atomic)
        let e = try await send(file, name: SharedManifest.fileName(writer: me), mime: "application/json", modified: Date(), into: folder)
        notes[e.id] = m
        hasNotes.insert(folder.id)
        let stale = old.filter { $0 != e.id }
        if !stale.isEmpty { try? await api.trash(stale) }
    }

    private func reload(_ id: String) async {
        guard let a = albums.first(where: { $0.id == id }), let me = account else { return }
        if let fresh = try? await read(a.folder, mine: a.mine, me: me) {
            let whole = keepingOwn(fresh)
            change(id) { $0 = whole }
        }
        publish()
    }
}
