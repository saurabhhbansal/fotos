import Foundation

// Brings one cloud in step with the library: does what `CloudPlan` says and remembers what is proven to be there.
// Foundation only – tested by scripts/check-clouds.swift against a stand-in.

/// What this phone knows of one cloud, kept between runs. New fields must be Optional (it is read from disk).
struct CloudState: Equatable, Sendable, Codable {
    /// Photo ID → where this cloud was proven to hold it
    var held: [String: CloudPlan.Held] = [:]
    /// Path → what was proven to lie there, so that it need not be asked or read again
    var proven: [String: FileDigest] = [:]
    /// Gone from this cloud outside Fotos, waiting for the owner to decide
    var disappeared: [String] = []
    /// Photos that could not be copied (or moved) the last time: they come after the others
    var failed: [String]? = nil
}

/// The original bytes of a photo: from this phone, or downloaded from another cloud
struct CloudSource: Sendable {
    let file: URL
    /// Removed after use
    let temporary: Bool
}

struct CloudSyncReport: Equatable, Sendable {
    var copied = 0, trashed = 0, restored = 0, purged = 0
    /// Photos that could not be copied this time
    var failed = 0
    /// The cloud itself: why the run ended early
    var stopped: CloudError?
    var broken = false
}

enum CloudSync {
    /// Photos failing one after another before a run is given up (those that failed before are tried last)
    static let patience = 10
    private static let saveEvery = 25

    static func run(_ store: any CloudStore, photos: [CloudPlan.Photo], log: [String: DeletionLog.State], state: inout CloudState,
                    source: @Sendable (CloudPlan.Photo) async throws -> CloudSource, hash: FileHasher, now: Double,
                    save: @Sendable (CloudState) async -> Void = { _ in },
                    makeWay: @Sendable () async -> Bool = { false }) async -> CloudSyncReport {
        var report = CloudSyncReport()
        let listed: [CloudFile], binned: [CloudTrashed]
        do {
            listed = try await store.files()
            binned = try await store.trashed()
        } catch {
            report.stopped = error as? CloudError ?? .offline
            return report
        }
        // The SHA-256 of a file is known where it was proven before and is still that long.
        func sha(_ f: CloudFile, _ path: String) -> String? { state.proven[path].flatMap { $0.size == f.size ? $0.sha256 : nil } }
        var files: [(file: CloudFile, sha256: String?)] = []
        var trashed = binned.map { (copy: $0, sha256: sha($0.file, $0.path)) }
        for f in listed {
            if let t = CloudFiles.inOwnTrash(f) { trashed.append((t, sha(f, t.path))) } else { files.append((f, sha(f, f.path))) }
        }
        let plan = CloudPlan.make(photos, log: log, files: files, trashed: trashed, held: state.held, now: now)
        guard !plan.broken else { report.broken = true; return report }

        let byID = Dictionary(photos.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for (id, path) in plan.found where state.held[id]?.path != path && byID[id].map({ state.proven[path]?.sha256 == $0.sha256 }) == true {
            state.held[id] = CloudPlan.Held(path: path, at: now)
        }
        // Files that are already some photo's: a second photo with the same content gets its own
        var claimed = Set(files.filter { Set(plan.found.values).contains($0.file.path) }.map(\.file.id))
        var missing: [String] = [], inRow = 0, done = 0, begun = false, cut = false
        var failed = Set(state.failed ?? [])
        // what failed before comes last: it must not stop the others every time
        let actions = plan.actions.filter { !failed.contains($0.photo) } + plan.actions.filter { failed.contains($0.photo) }
        for action in actions {
            if Task.isCancelled { break }
            // something else is waiting (new photos to back up): stop here, after at least one photo
            if begun, await makeWay() { cut = true; break }
            begun = true
            do {
                switch action {
                case .copy(let id):
                    guard let photo = byID[id] else { continue }
                    let s = try await source(photo)
                    defer { if s.temporary { try? FileManager.default.removeItem(at: s.file) } }
                    let digest = try hash(s.file)
                    // what was read must be the photo that was meant
                    guard digest.sha256 == photo.sha256 else { throw CloudError.integrity }
                    let made = try await CloudFiles.put(s.file, is: digest, at: photo.path, others: claimed, in: store, hash: hash)
                    claimed.insert(made.id)
                    state.proven[made.path] = digest
                    state.held[id] = CloudPlan.Held(path: made.path, at: now)
                    report.copied += 1
                case .trash(_, let file):
                    // (where it lay stays remembered, so that it is found again in the trash: to restore it, or to end it after 30 days)
                    try await CloudFiles.trash(file, in: store, now: now)
                    report.trashed += 1
                case .restore(let id, let t):
                    try await CloudFiles.restore(t, in: store)
                    state.held[id] = CloudPlan.Held(path: t.path, at: now)
                    report.restored += 1
                case .purge(let id, let file):
                    try await store.purge(file)
                    state.held[id] = nil
                    report.purged += 1
                case .disappeared(let id):
                    missing.append(id)
                    continue
                }
                inRow = 0; done += 1
                failed.remove(action.photo)
                if done % saveEvery == 0 { await save(state) }
            } catch let e as CloudError where e == .offline || e == .signedOut || e == .full {
                if e == .full { failed.insert(action.photo) }     // a smaller one may still fit
                report.stopped = e
                break
            } catch {
                report.failed += 1; inRow += 1
                failed.insert(action.photo)
                if inRow >= patience { report.stopped = error as? CloudError ?? .offline; break }
            }
        }
        if report.stopped == nil, !Task.isCancelled, !cut { state.disappeared = missing.sorted() }
        state.failed = failed.isEmpty ? nil : failed.sorted()
        await save(state)
        return report
    }
}
