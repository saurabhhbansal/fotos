import Foundation

/// The agent folder in Drime (docs/mcp-format.md, sections 5 and 6): reads change files, writes the catalogue. Only
/// what differs is written, and only files of this folder are ever moved to the trash. Its own lists are deleted for good
/// once they are replaced (the owner said so); pictures, changes and everything else stay in the trash.
struct AgentDrive: Sendable {
    let folder: DrimeEntry
    /// Mobile data too: something hidden has to leave the catalogue
    var anyNetwork = false
    private var api: DrimeAPI { .shared }

    /// "AI Assistants" in the app's folder. Beside "Shared", outside "Camera uploads".
    static let folderName = "AI Assistants"
    static func ownFolder() async throws -> DrimeEntry {
        let api = DrimeAPI.shared
        return try await api.folder(named: folderName, in: try await api.ownAppFolder())
    }

    /// The folder's sub-folders are made at connecting, so the server can write into them.
    func prepare() async throws {
        _ = try await api.folder(named: AgentFormat.changesFolder, in: folder)
        _ = try await api.folder(named: AgentFormat.picturesFolder, in: folder)
    }

    // MARK: Changes

    /// Change files, oldest first.
    func changes() async throws -> [DrimeEntry] {
        let l = try await api.children(of: folder, type: "folder")
        guard let f = l.first(where: { $0.isFolder && $0.name == AgentFormat.changesFolder }) else { return [] }
        return try await api.children(of: f).filter { !$0.isFolder && $0.name.hasPrefix("chg_") }.sorted { $0.id < $1.id }
    }

    func read(_ e: DrimeEntry) async throws -> Result<AgentChange, AgentChange.Rejected> {
        let maxBytes = AgentFormat.maxChangeBytes
        let tooLarge = Result<AgentChange, AgentChange.Rejected>.failure(
            .init(id: AgentChange.id(fromFile: e.name), reason: "The change file is too large.")
        )
        // refused before it is downloaded when the server already reports an oversized file
        if let size = e.fileSize, size > Int64(maxBytes) { return tooLarge }
        var r = try await api.authorized(try api.downloadRequest(e.hash))
        var renewedOnce = false
        while true {
            try Task.checkCancellation()
            let (bytes, resp) = try await api.session.bytes(for: r)
            guard let h = resp as? HTTPURLResponse else {
                bytes.task.cancel()
                throw DrimeError.invalidResponse
            }
            if !(200..<300).contains(h.statusCode) {
                bytes.task.cancel()
                if !renewedOnce, let again = try await api.renewed(r, h.statusCode) {
                    renewedOnce = true
                    r = again
                    continue
                }
                throw DrimeAPI.failure(h.statusCode, Data())
            }
            if h.expectedContentLength > Int64(maxBytes) {
                bytes.task.cancel()
                return tooLarge
            }
            var d = Data()
            if h.expectedContentLength > 0 { d.reserveCapacity(Int(h.expectedContentLength)) }
            for try await b in bytes {
                if d.count >= maxBytes {
                    bytes.task.cancel()
                    return tooLarge
                }
                d.append(b)
            }
            do { return .success(try AgentChange.parse(d, file: e.name)) }
            catch let err as AgentChange.Rejected { return .failure(err) }
        }
    }

    func trash(_ entries: [Int64]) async throws {
        for start in stride(from: 0, to: entries.count, by: 200) { try await api.trash(Array(entries[start..<min(entries.count, start + 200)])) }
    }

    /// Lists that were replaced: deleted for good in a folder of this account. Not known whose it is: the trash is enough.
    private func discard(_ old: [DrimeEntry]) async throws {
        let lists = old.filter { AgentExport.erasable($0.name) }, ids = Set(lists.map(\.id))
        try await trash(old.map(\.id).filter { !ids.contains($0) })
        guard !lists.isEmpty else { return }
        guard await isMine() else { return try await trash(lists.map(\.id)) }
        for start in stride(from: 0, to: lists.count, by: 200) {
            try await api.eraseReplaced(Array(lists[start..<min(lists.count, start + 200)]), in: folder)
        }
    }

    /// Neither the folder nor the one it lies in was shared by somebody else.
    private func isMine() async -> Bool {
        guard let parent = folder.parentId, let others = try? await api.foldersSharedWithMe() else { return false }
        return !others.contains { [folder.id, parent].contains($0.entry.id) }
    }

    /// Everything the app and the server put here goes to the trash (files by name, then the two sub-folders).
    func removeAll() async throws {
        let l = try await api.children(of: folder)
        let files = AgentExport.stale(l.filter { !$0.isFolder }.map { ($0.id, $0.name) }, used: [])
            + l.filter { !$0.isFolder && $0.name.hasPrefix(AgentWriter.prefix) }.map(\.id)
        let folders = l.filter { $0.isFolder && [AgentFormat.changesFolder, AgentFormat.picturesFolder].contains($0.name) }.map(\.id)
        try await trash(files + folders)
    }

    // MARK: The phone that writes (section 8b)

    private func writers() async throws -> [DrimeEntry] {
        try await api.children(of: folder).filter { !$0.isFolder && $0.name.hasPrefix(AgentWriter.prefix) }
    }

    /// The current file is the newest. `entry`: to see later whether it is still the same.
    func writer() async throws -> (entry: Int64?, content: AgentWriter.Content) {
        guard let e = try await writers().max(by: { $0.id < $1.id }) else { return (nil, .missing) }
        if let size = e.fileSize, size > 10_000 { return (e.id, .unreadable) }
        return (e.id, AgentWriter.content(try await api.data(e.hash)))
    }

    func writerEntry() async throws -> Int64? { try await writers().map(\.id).max() }

    @discardableResult
    func write(writer: AgentWriter) async throws -> Int64 {
        let old = try await writers()
        let new = try await upload(try AgentCoding.encode(writer), AgentWriter.prefix + ".json", to: folder)
        try await trash(old.map(\.id).filter { $0 != new.id })
        return new.id
    }

    /// A folder of this account, directly in the app's folder: never one somebody else shared with it.
    static func isOwn(_ f: DrimeEntry) async throws -> Bool {
        let api = DrimeAPI.shared
        guard f.isFolder, let parent = f.parentId else { return false }
        let others = Set(try await api.foldersSharedWithMe().map(\.entry.id))
        guard !others.contains(f.id), !others.contains(parent) else { return false }
        for name in [AppFolder.name, AppFolder.before] {
            // the second name is found by the first as well ("Fotos App")
            let found = try await api.children(of: nil, type: "folder", query: name)
            if found.contains(where: { $0.id == parent && $0.isFolder && [AppFolder.name, AppFolder.before, AppFolder.spare].contains($0.name) }) { return true }
        }
        return false
    }

    /// The lists and pictures of this phone, but neither the folders the server writes into nor the changes that wait.
    func removeList() async throws {
        let l = try await api.children(of: folder)
        var gone = AgentExport.stale(l.filter { !$0.isFolder }.map { ($0.id, $0.name) }, used: [])
        if let pictures = l.first(where: { $0.isFolder && $0.name == AgentFormat.picturesFolder }) {
            gone += try await api.children(of: pictures).filter { !$0.isFolder && $0.name.hasSuffix(".bin") }.map(\.id)
        }
        try await trash(gone)
    }

    // MARK: Writing

    private func upload(_ d: Data, _ name: String, to parent: DrimeEntry) async throws -> DrimeEntry {
        guard Int64(d.count) < DrimeAPI.multipartCutoff else { throw DrimeError.tooLarge }
        let dir = FileManager.default.temporaryDirectory, id = UUID().uuidString
        let file = dir.appendingPathComponent("agents-\(id)"), body = dir.appendingPathComponent("agents-body-\(id)")
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: body) }
        try d.write(to: file)
        let u = DrimeAPI.Upload(file: file, name: name, size: Int64(d.count), mime: "application/octet-stream", parentID: parent.id,
                                sha256: AgentHash.hex(d), lastModified: Int64(Date().timeIntervalSince1970 * 1000))
        var r = try api.directUploadRequest(u, body: body)
        if anyNetwork { r.allowsCellularAccess = true; r.allowsExpensiveNetworkAccess = true; r.allowsConstrainedNetworkAccess = true }
        let (answer, resp) = try await URLSession.shared.upload(for: r, fromFile: body)
        return try DrimeAPI.uploadResult(answer, resp)
    }

    private static func pack(_ d: Data) throws -> Data { try (d as NSData).compressed(using: .zlib) as Data }

    func write(results: AgentResults) async throws {
        let old = try await api.children(of: folder).filter { !$0.isFolder && $0.name.hasPrefix(AgentFormat.resultsPrefix) }
        let new = try await upload(try AgentCoding.encode(results), AgentFormat.resultsPrefix + ".json", to: folder)
        try await discard(old.filter { $0.id != new.id })
    }

    struct Done: Sendable { var wrote: Bool; var fingerprint: String }

    /// Is it still this phone's turn? Asked before anything of the folder is replaced or cleared away.
    typealias Holds = @Sendable () async throws -> Bool

    /// Writes the catalogue: files whose content is new, then the index, then clears away what it no longer names.
    /// `fingerprint` (of the last index) unchanged: nothing is written.
    func export(_ s: AgentSnapshot, app: String, last: String?, newPictures: Bool, holds: Holds) async throws -> Done {
        let there = try await api.children(of: folder)
        var known = Dictionary(there.filter { !$0.isFolder }.map { ($0.name, $0) }, uniquingKeysWith: { a, b in a.id > b.id ? a : b })
        let first = !there.contains { $0.name.hasPrefix(AgentFormat.indexPrefix) }
        let pictureFolder = try await api.folder(named: AgentFormat.picturesFolder, in: folder)
        var pictures = try await self.pictures(s, in: pictureFolder)
        var done = Done(wrote: false, fingerprint: last ?? "")
        // the first pictures take a while: the list is there before them
        if newPictures, !pictures.missing.isEmpty, first {
            done = try await write(s, app: app, last: nil, pictures: pictures.hashes, known: &known, holds: holds)
        }
        if newPictures, !pictures.missing.isEmpty { try await add(&pictures, to: pictureFolder) }
        let final = try await write(s, app: app, last: first && !done.wrote ? nil : (done.wrote ? done.fingerprint : last), pictures: pictures.hashes,
                                    known: &known, holds: holds)
        if !pictures.stale.isEmpty { try await trash(pictures.stale) }
        return Done(wrote: done.wrote || final.wrote, fingerprint: final.fingerprint)
    }

    private func write(_ s: AgentSnapshot, app: String, last: String?, pictures: [String: String], known: inout [String: DrimeEntry],
                       holds: Holds) async throws -> Done {
        let slices = AgentExport.slices(s.items)
        var index = AgentExport.index(s, slices: slices, app: app)
        var used = Set<Int64>()
        func store(_ d: AgentExport.Draft?) async throws -> AgentIndex.File? {
            guard let d else { return nil }
            let packed = try Self.pack(d.json)
            // named by the content before packing, which another iOS version may do differently
            let name = d.prefix + AgentHash.short(d.json) + ".json.deflate"
            let entry: DrimeEntry
            if let e = known[name] { entry = e } else { entry = try await upload(packed, name, to: folder); known[name] = entry }
            used.insert(entry.id)
            return .init(name: name, hash: entry.hash, bytes: Int(entry.fileSize ?? Int64(packed.count)))
        }
        for slice in slices {
            try Task.checkCancellation()
            let d = try AgentExport.draft(slice, pictures: pictures, stored: s.stored)
            guard let items = try await store(d.items) else { continue }
            index.shards.append(.init(key: slice.key, from: slice.items.first?.taken ?? "", to: slice.items.last?.taken ?? "", count: slice.items.count,
                                      items: items, text: try await store(d.text), pictures: try await store(d.pictures),
                                      files: try await store(d.files)))
        }
        if !s.duplicates.isEmpty {
            index.duplicates = try await store(AgentExport.duplicates(s, slices: slices))
        }
        for f in try AgentExport.fits(s) {
            guard let file = try await store(f.draft) else { continue }
            index.fits = (index.fits ?? []) + [.init(key: f.key, file: file)]
            let who = Set(f.people)
            for n in index.people.indices where who.contains(index.people[n].id) { index.people[n].fit = f.key }
        }
        let print = try AgentExport.fingerprint(index)
        let current = known.values.filter { $0.name.hasPrefix(AgentFormat.indexPrefix) }.max { $0.id < $1.id }
        var wrote = false
        // the entry is part of the mark: an index another phone wrote meanwhile is not taken for ours
        var mark = current.map { "\(print) \($0.id)" }
        guard try await holds() else { throw CancellationError() }
        if mark == nil || mark != last {
            let e = try await upload(try Self.pack(try AgentCoding.encode(index)), AgentFormat.indexPrefix + ".json.deflate", to: folder)
            known[e.name] = e
            used.insert(e.id); wrote = true
            mark = "\(print) \(e.id)"
        } else if let current { used.insert(current.id) }
        if let r = known.values.filter({ $0.name.hasPrefix(AgentFormat.resultsPrefix) }).max(by: { $0.id < $1.id }) { used.insert(r.id) }
        // a fresh listing of this folder: nothing else can be among them
        let now = try await api.children(of: folder).filter { !$0.isFolder }
        let stale = AgentExport.stale(now.map { ($0.id, $0.name) }, used: used)
        guard try await holds() else { throw CancellationError() }
        try await discard(now.filter { stale.contains($0.id) })
        for (n, e) in known where stale.contains(e.id) { known[n] = nil }
        return Done(wrote: wrote, fingerprint: mark ?? "")
    }

    // MARK: Pictures

    private struct Pictures { var hashes: [String: String]; var missing: [(id: String, name: String)]; var stale: [Int64] }

    /// What is there for the newest items, what is missing, and what has to go. A picture's name carries the version of
    /// the photo in Drime, so an unchanged photo is never uploaded again.
    private func pictures(_ s: AgentSnapshot, in f: DrimeEntry) async throws -> Pictures {
        let there = try await api.children(of: f).filter { !$0.isFolder && $0.name.hasSuffix(".bin") }
        let versions = await Self.versions()
        let plan = AgentExport.pictures(s.items.map(\.id), versions: versions, limit: s.sharing.pictures, there: there.map { ($0.id, $0.name) })
        let hash = Dictionary(there.map { ($0.id, $0.hash) }, uniquingKeysWith: { a, _ in a })
        return Pictures(hashes: plan.keep.compactMapValues { hash[$0] }, missing: plan.missing, stale: plan.stale)
    }

    @MainActor private static func versions() -> [String: String] {
        var out: [String: String] = [:]
        for (id, it) in PhotoIndex.shared.items {
            guard let e = it.entryID else { continue }   // pictures only of what is backed up
            out[id] = "\(e)-\(Ledger.shared.record(asset: id)?.editedEntryID ?? 0)"
        }
        return out
    }

    private func add(_ p: inout Pictures, to f: DrimeEntry) async throws {
        for start in stride(from: 0, to: p.missing.count, by: 4) {
            try Task.checkCancellation()
            let part = p.missing[start..<min(p.missing.count, start + 4)]
            let made = await withTaskGroup(of: (String, String)?.self) { g in
                for x in part {
                    g.addTask {
                        guard let d = await AgentCenter.shared.picture(x.id, edge: 512, limit: 200_000),
                              let e = try? await upload(d, x.name, to: f) else { return nil }
                        return (x.id, e.hash)
                    }
                }
                var l: [(String, String)] = []
                for await r in g { if let r { l.append(r) } }
                return l
            }
            for (id, hash) in made { p.hashes[id] = hash }
            // Drime or the network refuses: the rest another time
            if made.isEmpty { return }
        }
    }
}
