import Foundation

// What one cloud needs to be in step with the library (docs/devices-format.md, section 10).
// Foundation only – tested by scripts/check-clouds.swift against a stand-in.

enum CloudPlan {
    struct Photo: Equatable, Sendable {
        let id: String
        let sha256: String
        let path: String
    }
    /// This cloud was proven to hold the photo: where, and when that was seen last
    struct Held: Equatable, Sendable, Codable {
        let path: String
        let at: Double
    }
    enum Action: Equatable, Sendable {
        case copy(photo: String)
        case trash(photo: String, CloudFile)
        case restore(photo: String, CloudTrashed)
        case purge(photo: String, CloudFile)
        /// Gone from this cloud, and not by Fotos: the other copies stay, the owner decides
        case disappeared(photo: String)
    }
    struct Result: Equatable, Sendable {
        var actions: [Action] = []
        /// The photos that lie there now, and where
        var found: [String: String] = [:]
        /// Too much is missing at once to believe it: nothing is done with this cloud
        var broken = false
    }

    static let brokenFiles = 20
    static let brokenShare = 5      // a fifth

    /// `files`: what lies on the cloud (with their SHA-256 where known), `trashed`: what is in either trash there.
    /// A file that belongs to no photo of the library is never touched.
    static func make(_ photos: [Photo], log: [String: DeletionLog.State], files: [(file: CloudFile, sha256: String?)],
                     trashed: [(copy: CloudTrashed, sha256: String?)], held: [String: Held], now: Double) -> Result {
        // Each file is one photo's. The photos the library keeps take theirs first: one that was deleted gets only what is left over, so
        // it never takes a file that a twin (the same content) needs.
        var live: [String: CloudFile] = [:], gone: [String: CloudTrashed] = [:], taken = Set<String>()
        let atPath = Dictionary(files.map { ($0.file.path, $0) }, uniquingKeysWith: { a, _ in a })
        let byContent = Dictionary(grouping: files.filter { $0.sha256 != nil }, by: { $0.sha256! })
        func leaving(_ p: Photo) -> Bool { log[p.id].map { $0.action == .delete || $0.action == .purge } ?? false }
        let kept = photos.filter { !leaving($0) }, deleted = photos.filter(leaving)
        for group in [kept, deleted] {
            // where the photo was seen, then by content: at its own path before any other
            for p in group {
                guard let h = held[p.id], let f = atPath[h.path], f.sha256 ?? p.sha256 == p.sha256, taken.insert(f.file.id).inserted else { continue }
                live[p.id] = f.file
            }
            for p in group where live[p.id] == nil {
                if let f = atPath[p.path], f.sha256 == p.sha256, taken.insert(f.file.id).inserted { live[p.id] = f.file }
            }
            for p in group where live[p.id] == nil {
                if let f = byContent[p.sha256]?.first(where: { !taken.contains($0.file.id) }) { live[p.id] = f.file; taken.insert(f.file.id) }
            }
        }
        // In the trash: first by where the photo was (two with the same content must not swap), then by content. Those that may be brought
        // back come first, then the deleted ones (their copy must not look like a new twin's that went missing), then the rest.
        let seen = kept.filter { held[$0.id] != nil || log[$0.id] != nil }, new = kept.filter { held[$0.id] == nil && log[$0.id] == nil }
        for byPath in [true, false] {
            for p in seen + deleted + new where live[p.id] == nil && gone[p.id] == nil {
                let path = held[p.id]?.path ?? p.path
                let found = trashed.first { t in
                    !taken.contains(t.copy.file.id) && (byPath ? t.copy.path == path && t.sha256 ?? p.sha256 == p.sha256 : t.sha256 == p.sha256)
                }
                if let found { gone[p.id] = found.copy; taken.insert(found.copy.file.id) }
            }
        }

        var out = Result(), lost = 0
        out.found = live.mapValues(\.path)
        for p in photos {
            switch log[p.id]?.action {
            case .delete:
                if let f = live[p.id] { out.actions.append(.trash(photo: p.id, f)) }
                else if let t = gone[p.id], CloudFiles.expired(t, now: now) { out.actions.append(.purge(photo: p.id, t.file)) }
            case .purge:
                if let f = live[p.id] ?? gone[p.id]?.file { out.actions.append(.purge(photo: p.id, f)) }
            case .restore, nil:
                if live[p.id] != nil { continue }
                let restored = log[p.id].map { r in held[p.id].map { r.at > $0.at } ?? true } ?? false
                if restored, let t = gone[p.id] { out.actions.append(.restore(photo: p.id, t)) }
                else if restored || (held[p.id] == nil && gone[p.id] == nil) { out.actions.append(.copy(photo: p.id)) }
                else {
                    if held[p.id] != nil { lost += 1 }
                    out.actions.append(.disappeared(photo: p.id))
                }
            }
        }
        if lost >= brokenFiles, lost * brokenShare >= held.count { return Result(broken: true) }
        return out
    }
}
