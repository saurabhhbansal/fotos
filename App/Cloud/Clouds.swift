import Foundation

/// The clouds this phone copies the library to, besides Drime, and what several devices need to know about them
/// (docs/devices-format.md, section 8). Without a connected cloud, and without another device that has one, nothing is
/// copied, written or held back. App side of `CloudSync`, which does the work.
@MainActor @Observable
final class Clouds {
    static let shared = Clouds()

    /// May one be connected? Not before the connections have been tried against the real services (docs/cloud-checks.md):
    /// so far only a test build that is told so.
    static var offered: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clouds.screen")
        #else
        false
        #endif
    }

    /// New fields must be Optional (it is read from disk).
    struct Connection: Codable, Equatable, Sendable, Identifiable {
        /// The `cloudId` in fotos-library.json
        var id: String
        var kind: String
        /// Koofr: the e-mail address. pCloud: the server of the account.
        var account: String
        /// Full, signed out or out of reach since then
        var failingSince: Double?
        /// The last time it was brought in step, and what stood then
        var lastRun: Double?
        var files: Int?
        var held: Int?
        var missing: Int?
        /// What ended that run early
        var trouble: String?
    }

    private(set) var connections: [Connection] = []
    private(set) var running = false
    /// A test puts a stand-in in a cloud's place.
    @ObservationIgnored var standIn: ((Connection) -> any CloudStore)?

    private let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Drime/clouds", isDirectory: true)
    private var connectionsFile: URL { dir.appendingPathComponent("connections.json") }
    private var logFile: URL { dir.appendingPathComponent("deletions.json") }
    private var listFile: URL { dir.appendingPathComponent("library.json") }
    /// The IDs of clouds being connected: a second try after a failed one must not make a second cloud
    private var joiningFile: URL { dir.appendingPathComponent("joining.json") }
    private func stateFile(_ id: String) -> URL { dir.appendingPathComponent("state-\(id).json") }
    private static func secretKey(_ id: String) -> String { "cloud-\(id)" }
    private static let listPath = "\(LocationRules.standard)/\(SharedLibrary.name)"

    private init() {
        connections = (try? Data(contentsOf: connectionsFile)).flatMap { try? JSONDecoder().decode([Connection].self, from: $0) } ?? []
    }

    /// The library is on more than Drime, as far as this phone has seen. Then deletions are written down for the others.
    private var shared: Bool { !connections.isEmpty || list.clouds.contains { $0.kind != "drime" && !$0.removed } }
    func has(_ cloud: String) -> Bool { connections.contains { $0.id == cloud } }
    func connection(_ kind: String) -> Connection? { connections.first { $0.kind == kind } }

    // MARK: Connecting

    /// `secret`: Koofr's app password, or pCloud's token. Other devices are told before the first copy is made.
    func connect(kind: String, account: String, secret: String, now: Double = Date().timeIntervalSince1970) async throws {
        let key = "\(kind)|\(account)"
        var joining = (try? Data(contentsOf: joiningFile)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        var c = Connection(id: joining[key] ?? UUID().uuidString.lowercased(), kind: kind, account: account)
        guard let store = store(c, secret: secret) else { throw CloudError.signedOut }
        _ = try await store.files()     // the sign-in works
        // the same cloud, connected on another device: its ID is in the list there
        let there = try await Self.list(on: store)
        if let known = there?.clouds.first(where: { $0.kind == kind && !$0.removed }) { c.id = known.id }
        guard let root = try await DrimeLayout.shared.findRoot() else { throw CloudError.notFound }
        var library = try await drimeList(in: root).list
        library.add(list)
        if let there { library.add(there) }
        if library.id == nil { library.add(SharedLibrary(id: UUID().uuidString.lowercased(), now: now)) }
        if !library.clouds.contains(where: { $0.kind == "drime" && !$0.removed }) {
            let drime = UUID().uuidString.lowercased()
            library.add(SharedLibrary.Cloud(id: drime, kind: "drime", now: now))
            if library.main == nil { library.setMain(drime, now: now) }
        }
        library.add(SharedLibrary.Cloud(id: c.id, kind: kind, now: now))
        joining[key] = c.id
        write(try JSONEncoder().encode(joining), to: joiningFile)
        // the cloud first: what only Drime names and no phone can check would hold originals for good
        try await Self.put(library, on: store)
        try await writeList(library, in: root)
        Keychain.set(secret, for: Self.secretKey(c.id))
        connections.removeAll { $0.id == c.id }
        connections.append(c)
        saveConnections()
        joining[key] = nil
        write((try? JSONEncoder().encode(joining)) ?? Data(), to: joiningFile)
    }

    /// Its files stay where they are.
    func remove(_ id: String, now: Double = Date().timeIntervalSince1970) async throws {
        guard let root = try await DrimeLayout.shared.findRoot() else { throw CloudError.notFound }
        var library = try await drimeList(in: root).list
        library.add(list)
        if var c = library.clouds.first(where: { $0.id == id }) { c.remove(now: now); library.add(c) }
        try await writeList(library, in: root)
        drop(id)
    }

    /// The account was disconnected: nothing of it stays.
    func forget() {
        connections.map(\.id).forEach(drop)
        try? FileManager.default.removeItem(at: dir)
    }
    private func drop(_ id: String) {
        Keychain.set(nil, for: Self.secretKey(id))
        try? FileManager.default.removeItem(at: stateFile(id))
        connections.removeAll { $0.id == id }
        saveConnections()
    }

    // MARK: Keeping them in step

    /// Asked for on the cloud's page, outside a backup
    func copyNow() async {
        DrimeAPI.shared.allowsCellular = !BackupEngine.shared.wifiOnly
        await sync(listedAt: (UserDefaults.standard.object(forKey: "backup.lastListing") as? Date)?.timeIntervalSince1970 ?? 0)
    }

    /// After a backup. `listedAt`: when Drime was listed last.
    func sync(listedAt: Double, makeWay: @Sendable () async -> Bool = { false }) async {
        guard !running, DrimeAPI.shared.isConnected else { return }
        running = true
        defer { running = false }
        do {
            guard let root = try await DrimeLayout.shared.findRoot() else { return }
            let found = try await drimeList(in: root)
            if connections.isEmpty {
                // no cloud of its own: what Drime says is all there is to know
                if !found.unread { replaceList(found.list) }
            } else {
                // what this phone knows and another device's writing lost is put back
                var library = found.list
                library.add(list)
                if library != found.list { try await writeList(library, in: root) } else { save(library) }
            }
            guard shared else { return }
            let files = CloudPhotos.files(listed())
            var log = try await deletions(in: root)
            var own = ownLog()
            let photos = Set(files.photos.map { CloudPhotos.photo(of: $0.id) })
            for photo in CloudPhotos.returned(log.states, listed: photos, listedAt: listedAt) {
                own.add(.restore, photo: photo, at: Date().timeIntervalSince1970)
            }
            save(own)
            log.add(own)
            try await publish(own, in: root)
            for c in connections where !Task.isCancelled { await run(c, files: files, log: log.states, makeWay: makeWay) }
        } catch {
            Log.note("clouds: Drime could not be asked, nothing was copied")
        }
    }

    private func run(_ c: Connection, files: CloudPhotos.Files, log: [String: DeletionLog.State], makeWay: @Sendable () async -> Bool) async {
        guard let store = store(c) else { return }
        var state = state(c.id)
        let fetch = files.fetch, file = stateFile(c.id)
        let photos = files.photos + CloudPhotos.gone(state.held, proven: state.proven, listed: files.photos, log: log)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let report = await CloudSync.run(store, photos: photos, log: CloudPhotos.states(log, for: photos), state: &state,
            source: { photo in
                let to = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-\(UUID().uuidString)")
                // not the cloud's fault: counted as a file that failed
                do { try await DrimeAPI.shared.download(fetch[photo.id] ?? "", to: to) } catch { throw CloudError.failed(-1) }
                return CloudSource(file: to, temporary: true)
            },
            hash: { try FileDigest.of($0) }, now: Date().timeIntervalSince1970,
            save: { s in try? JSONEncoder().encode(s).write(to: file, options: .atomic) }, makeWay: makeWay)
        guard let i = connections.firstIndex(where: { $0.id == c.id }) else { return }
        connections[i].lastRun = Date().timeIntervalSince1970
        connections[i].files = files.photos.count
        connections[i].held = files.photos.count { state.held[$0.id] != nil }
        connections[i].missing = state.disappeared.count
        connections[i].trouble = report.broken ? "broken" : report.stopped.map { "\($0)" }
        switch report.stopped {
        case nil: connections[i].failingSince = report.broken ? connections[i].failingSince ?? Date().timeIntervalSince1970 : nil
        case .offline?, .signedOut?, .full?: connections[i].failingSince = connections[i].failingSince ?? Date().timeIntervalSince1970
        default: break
        }
        saveConnections()
        Log.note("clouds: \(c.kind): \(report.copied) copied, \(report.trashed) to the trash, \(report.failed) failed\(report.broken ? ", too much missing" : "")")
    }

    /// What Drime holds of the library, file by file
    private func listed() -> [CloudPhotos.Listed] {
        let ledger = Ledger.shared
        var out: [CloudPhotos.Listed] = [], used = Set<Int64>()
        for r in ledger.records.values {
            // "only another form": Drime's file is not these bytes
            let original = r.alternateOnly == true ? nil : r.sha256
            for (entry, sha) in [(r.entryID, original), (r.liveEntryID ?? 0, nil), (r.editedEntryID ?? 0, nil)] {
                guard let item = ledger.cloud[entry] else { continue }
                used.insert(entry)
                out.append(Self.listed(item, photo: r.assetID, sha256: sha))
            }
        }
        // a photo's other files (RAW, the frames of a burst) are that photo's
        for r in ledger.records.values {
            for f in r.files ?? [] {
                guard let item = ledger.cloud[f.entry], used.insert(f.entry).inserted else { continue }
                out.append(Self.listed(item, photo: r.assetID, sha256: f.sha))
            }
        }
        for item in ledger.cloud.values where !used.contains(item.entryID) {
            out.append(Self.listed(item, photo: "drime-\(item.entryID)", sha256: nil))
        }
        return out
    }
    private static func listed(_ item: CloudItem, photo: String, sha256: String?) -> CloudPhotos.Listed {
        let path = [LocationRules.standard, item.folder, item.name].filter { !$0.isEmpty }.joined(separator: "/")
        return CloudPhotos.Listed(photo: photo, sha256: CloudPhotos.sha256(item.fileHash) ?? sha256, path: path, entry: item.hash)
    }

    // MARK: Freeing space

    /// Of these photos (local IDs) those whose originals must stay: a cloud of this phone has not proven to hold every file of
    /// it. Asked right before they are removed. Empty without a cloud.
    func holding(_ records: [BackupRecord], now: Double = Date().timeIntervalSince1970) async -> Set<String> {
        guard !connections.isEmpty, !records.isEmpty else { return [] }
        var clouds: [(connection: Connection, store: (any CloudStore)?, state: CloudState, files: [String: CloudFile]?)] = []
        for c in connections {
            let store = store(c)
            let files = try? await store?.files()
            clouds.append((c, store, state(c.id), files.map { Dictionary($0.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a }) }))
        }
        let entries = Dictionary(listed().map { ($0.entry, $0) }, uniquingKeysWith: { a, _ in a })
        let drime = Ledger.shared.cloud
        var held = Set<String>()
        for r in records {
            let mine = [r.entryID] + [r.liveEntryID, r.editedEntryID].compactMap { $0 } + (r.files ?? []).map(\.entry)
            let needed = CloudPhotos.needed(mine.map { drime[$0]?.hash }, in: entries)
            var copies: [CopyRules.Copy] = []
            for cloud in clouds {
                var proven = needed != nil
                for id in needed ?? [] where proven {
                    // asked of the cloud now: what lies there may have been changed since it was copied
                    guard let store = cloud.store, let h = cloud.state.held[id], let file = cloud.files?[h.path], let was = cloud.state.proven[h.path],
                          was.size == file.size, let told = try? await store.digest(of: file) else { proven = false; break }
                    // nil: the cloud tells no checksum (it was read back when it was copied)
                    proven = told.same(as: was) != false
                }
                let state: CopyRules.State = Keychain.get(Self.secretKey(cloud.connection.id)) == nil && standIn == nil ? .neverSignedIn
                    : cloud.files == nil || cloud.connection.failingSince != nil ? .failing(since: cloud.connection.failingSince ?? now) : .ready
                copies.append(CopyRules.Copy(state: state, proven: proven))
            }
            // Drime's copy is proven by Free Up Space and Hide themselves
            if !CopyRules.mayFree([CopyRules.Copy(state: .ready, proven: true)] + copies, now: now) { held.insert(r.localID) }
        }
        return held
    }

    // MARK: Deletions

    /// Deleted in the app: every cloud moves its copy to the trash.
    func deleted(_ photos: [String], now: Double = Date().timeIntervalSince1970) {
        guard shared, !photos.isEmpty else { return }
        var log = ownLog()
        for p in Set(photos) { log.add(.delete, photo: p, at: now) }
        save(log)
    }

    // MARK: Files here and in Drime

    private var list: SharedLibrary { (try? Data(contentsOf: listFile)).flatMap(SharedLibrary.read) ?? SharedLibrary() }
    private func state(_ id: String) -> CloudState {
        (try? Data(contentsOf: stateFile(id))).flatMap { try? JSONDecoder().decode(CloudState.self, from: $0) } ?? CloudState()
    }
    private func ownLog() -> DeletionLog { (try? Data(contentsOf: logFile)).flatMap(DeletionLog.read) ?? DeletionLog() }

    private func write(_ d: Data, to file: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? d.write(to: file, options: .atomic)
    }
    private func saveConnections() {
        if let d = try? JSONEncoder().encode(connections) { write(d, to: connectionsFile) }
    }
    private func save(_ log: DeletionLog) {
        if !log.entries.isEmpty, let d = try? log.data() { write(d, to: logFile) }
    }
    /// Only once there is more to remember than Drime
    private func save(_ library: SharedLibrary) {
        if library.clouds.contains(where: { $0.kind != "drime" }), let d = try? library.data() { write(d, to: listFile) }
    }

    private func replaceList(_ library: SharedLibrary) {
        if library.clouds.contains(where: { $0.kind != "drime" }) { save(library) }
        else { try? FileManager.default.removeItem(at: listFile) }
    }

    /// The lists of clouds in Drime, combined. `unread`: a copy could not be understood.
    private func drimeList(in root: DrimeEntry) async throws -> (list: SharedLibrary, unread: Bool) {
        var out = SharedLibrary(), unread = false
        for f in try await DrimeAPI.shared.children(of: root) where !f.isFolder && SharedLibrary.matches(f.name) {
            do {
                if let l = SharedLibrary.read(try await DrimeAPI.shared.data(f.hash)) { out.add(l) } else { unread = true }
            } catch DrimeError.http(404, _) {}
        }
        return (out, unread)
    }
    private func writeList(_ library: SharedLibrary, in root: DrimeEntry) async throws {
        try await Self.write(try library.data(), named: SharedLibrary.name, in: root, matching: SharedLibrary.matches)
        save(library)
    }

    /// Every device's deletions
    private func deletions(in root: DrimeEntry) async throws -> DeletionLog {
        var out = DeletionLog()
        for f in try await DrimeAPI.shared.children(of: root) where !f.isFolder && DeletionLog.matches(f.name) {
            do {
                if let l = DeletionLog.read(try await DrimeAPI.shared.data(f.hash)) { out.add(l) }
            } catch DrimeError.http(404, _) {}
        }
        return out
    }
    private func publish(_ log: DeletionLog, in root: DrimeEntry) async throws {
        guard !log.entries.isEmpty, let d = try? log.data(), let device = Devices.shared.id else { return }
        let sent = dir.appendingPathComponent("deletions-sent.json")
        guard (try? Data(contentsOf: sent)) != d else { return }
        let name = DeletionLog.name(of: device)
        try await Self.write(d, named: name, in: root) { $0.lowercased() == name.lowercased() }
        write(d, to: sent)
    }

    /// A shared file of Drime: the new one takes the place of the old one of its name. Numbered copies go once it is proven.
    private static func write(_ data: Data, named name: String, in root: DrimeEntry, matching: (String) -> Bool) async throws {
        let api = DrimeAPI.shared, tmp = FileManager.default.temporaryDirectory
        let file = tmp.appendingPathComponent("cloud-shared-\(UUID().uuidString)"), body = tmp.appendingPathComponent("cloud-shared-body-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: body) }
        try data.write(to: file, options: .atomic)
        let (sha, size) = try BackupEngine.sha256(of: file), session = api.accountSession
        let old = try await api.children(of: root).filter { !$0.isFolder && matching($0.name) }.map(\.id)
        let u = DrimeAPI.Upload(file: file, name: name, size: size, mime: "application/json", parentID: root.id, sha256: sha,
                                lastModified: Int64(Date().timeIntervalSince1970 * 1000), workspace: root.workspaceId ?? 0)
        var r = try api.directUploadRequest(u, body: body)
        r.httpBody = try Data(contentsOf: body)
        let (d, resp) = try await api.send(r, retries: 1)
        guard api.accountSession == session else { throw CancellationError() }
        let entry = try DrimeAPI.uploadResult(d, resp)
        guard try await api.verify(entry.id, sha256: sha) else { throw DrimeError.integrity }
        try? await api.trash(old.filter { $0 != entry.id })
    }

    // MARK: Files on a cloud

    private func store(_ c: Connection, secret: String? = nil) -> (any CloudStore)? {
        if let standIn { return standIn(c) }
        guard let secret = secret ?? Keychain.get(Self.secretKey(c.id)) else { return nil }
        var http = URLSessionHTTP()
        let config = URLSessionConfiguration.default
        config.allowsCellularAccess = DrimeAPI.shared.allowsCellular
        config.allowsExpensiveNetworkAccess = DrimeAPI.shared.allowsCellular
        http.session = URLSession(configuration: config)
        switch c.kind {
        case "koofr": return KoofrStore(email: c.account, appPassword: secret, http: http)
        case "pCloud": return PCloudStore(token: secret, host: c.account, http: http)
        default: return nil
        }
    }

    private static func list(on store: any CloudStore) async throws -> SharedLibrary? {
        guard let f = try await store.file(at: listPath) else { return nil }
        let to = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-list-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: to) }
        try await store.download(f, to: to)
        return SharedLibrary.read(try Data(contentsOf: to))
    }
    /// The one shared file of ours that is replaced there
    private static func put(_ library: SharedLibrary, on store: any CloudStore) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-list-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try library.data().write(to: file, options: .atomic)
        if let old = try await store.file(at: listPath) { try await store.purge(old) }
        _ = try await store.create(file, at: listPath)
    }
}
