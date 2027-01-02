import Foundation

/// What Drime holds at this moment: read right before originals leave the iPhone, and when the search by content finds a file. A file counts
/// only if it is out of the trash together with every folder above it (`FolderTrail`). Each folder is asked about once for each of these.
@MainActor
final class DrimeNow {
    /// Files and folders the trash lists
    let trashed: Set<Int64>
    let read = Date()
    private let session = DrimeAPI.shared.accountSession, trashings = DrimeAPI.shared.trashings
    private var trail: FolderTrail
    private var asking: [Int64: Task<FolderTrail.Folder, Error>] = [:]
    /// The folder a file was in when Drime was last asked about it, for a photo proven a moment ago
    private static var places: [Int64: (folder: Int64?, workspace: Int64, at: Date)] = [:]

    private init(trashed: Set<Int64>) { self.trashed = trashed; trail = FolderTrail(trashed: trashed) }

    static func look() async throws -> DrimeNow {
        let session = DrimeAPI.shared.accountSession
        let all = try await DrimeAPI.within(120) { try await DrimeAPI.shared.inTrash() }
        guard DrimeAPI.shared.accountSession == session else { throw CancellationError() }
        let n = DrimeNow(trashed: Set(all.map(\.id)))
        last = n
        return n
    }

    /// The same one for twenty seconds (many photos one after the other), unless the app itself has put something into the trash since.
    static func recent() async throws -> DrimeNow {
        if let l = last, l.session == DrimeAPI.shared.accountSession, l.trashings == DrimeAPI.shared.trashings, Date().timeIntervalSince(l.read) < 20 { return l }
        return try await look()
    }
    /// (the self-test forgets it)
    static var last: DrimeNow?

    /// As Drime has just described it
    func holds(_ e: DrimeEntry) async throws -> Bool {
        guard !trashed.contains(e.id), e.deletedAt == nil else { return false }
        let space = e.workspaceId ?? 0
        Self.places[e.id] = (e.parentId, space, Date())
        return try await reachable(e.parentId, in: space)
    }

    /// The file, if it is there. nil: gone, or in the trash. (For a file somewhere in a deleted folder Drime answers 403, and neither the file nor
    /// the folders in between say that they are in the trash: live check, 2 January 2027.)
    func file(_ id: Int64) async throws -> DrimeEntry? {
        guard !trashed.contains(id) else { return nil }
        do {
            let e = try await DrimeAPI.shared.entry(id, workspace: Ledger.shared.cloud[id]?.workspace ?? 0)
            return try await holds(e) ? e : nil
        } catch let e where DrimeAPI.closed(e) { return nil }
    }

    /// Drime doesn't have this file any more, or only in the trash. Throws if it does not say so clearly.
    /// `workspace`: where it was. nil: not known, then every workspace of the library is asked.
    func isGone(_ id: Int64, workspace: Int64?) async throws -> Bool {
        if trashed.contains(id) { return true }
        let spaces = workspace.map { [$0] } ?? [0] + DrimeAPI.shared.workspaces.filter { $0 != 0 }
        for s in spaces {
            do { return try await !holds(try await DrimeAPI.shared.entry(id, workspace: s)) } catch let e where DrimeAPI.closed(e) {}
        }
        return true
    }

    /// Of a few minutes ago: nothing but its folders is asked about again.
    func stillHolds(_ id: Int64) async throws -> Bool {
        guard !trashed.contains(id) else { return false }
        guard let p = Self.places[id], Date().timeIntervalSince(p.at) < 1800 else { return try await file(id) != nil }
        return try await reachable(p.folder, in: p.workspace)
    }
    func stillHolds(_ ids: [Int64?]) async throws -> Bool {
        for id in ids.compactMap({ $0 }) { guard try await stillHolds(id) else { return false } }
        return true
    }

    /// To the trash. Drime may refuse a whole list for one file it does not have any more: then the others go without it.
    static func trash(_ files: [Int64]) async throws {
        for start in stride(from: 0, to: files.count, by: 200) {
            let some = Array(files[start..<min(files.count, start + 200)])
            do { try await DrimeAPI.shared.trash(some) } catch DrimeError.http(let code, let text) where [400, 403, 404, 422].contains(code) {
                let now = try await look()
                var there: [Int64] = []
                for f in some { if try await !now.isGone(f, workspace: Ledger.shared.cloud[f]?.workspace) { there.append(f) } }
                guard there.count < some.count else { throw DrimeError.http(code, text) }
                if !there.isEmpty { try await DrimeAPI.shared.trash(there) }
            }
        }
    }

    private func reachable(_ parent: Int64?, in workspace: Int64) async throws -> Bool {
        while true {
            switch trail.next(from: parent) {
            case .there: return true
            case .gone: return false
            case .ask(let id):
                let work = asking[id] ?? Task { try await Self.folder(id, in: workspace) }
                asking[id] = work
                defer { asking[id] = nil }
                trail.learn(id, try await work.value)
            }
        }
    }

    private static func folder(_ id: Int64, in workspace: Int64) async throws -> FolderTrail.Folder {
        do {
            let f = try await DrimeAPI.shared.entry(id, workspace: workspace)
            return f.isFolder && f.deletedAt == nil ? .inside(f.parentId) : .gone
        } catch let e where DrimeAPI.closed(e) { return .gone }
    }
}
