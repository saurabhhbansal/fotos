import Foundation

// Which files a cloud has to hold, from what Drime lists (docs/devices-format.md, section 8).
// Foundation only – tested by scripts/check-clouds.swift.

enum CloudPhotos {
    /// One file of a photo as Drime lists it: a photo can have several (the motion of a Live Photo, an edit)
    struct Listed: Equatable, Sendable {
        /// The app's ID of the photo
        let photo: String
        /// nil: not known, so a copy of it could not be checked
        let sha256: String?
        /// Below Fotos' folder, the same on every cloud
        let path: String
        /// Drime's hash, to fetch the file with
        let entry: String
    }
    struct Files: Equatable, Sendable {
        var photos: [CloudPlan.Photo] = []
        /// File ID → Drime's hash
        var fetch: [String: String] = [:]
        /// Photos with a file whose checksum is not known
        var unknown = Set<String>()
    }

    /// A file is known by its photo and its content: an edit made again is a new file, not the old one gone.
    static func id(_ photo: String, _ sha256: String) -> String { "\(photo)#\(sha256.prefix(16))" }
    static func photo(of id: String) -> String { id.lastIndex(of: "#").map { String(id[..<$0]) } ?? id }

    /// A checksum as Drime tells it; nil where it is another kind
    static func sha256(_ s: String?) -> String? {
        guard let s, s.count == 64, s.allSatisfy(\.isHexDigit) else { return nil }
        return s.lowercased()
    }

    static func files(_ listed: [Listed]) -> Files {
        var out = Files()
        for l in listed {
            guard let sha = sha256(l.sha256) else { out.unknown.insert(l.photo); continue }
            let id = id(l.photo, sha)
            guard out.fetch[id] == nil else { continue }
            out.fetch[id] = l.entry
            out.photos.append(CloudPlan.Photo(id: id, sha256: sha, path: l.path))
        }
        out.photos.sort { $0.id < $1.id }
        return out
    }

    /// The files that have to be on a cloud before a photo's originals may go: their IDs, found by Drime's hashes of them.
    /// nil: one of them can't be checked (not in the listing, or without a checksum).
    static func needed(_ entries: [String?], in listed: [String: Listed]) -> [String]? {
        var out: [String] = []
        for e in entries {
            guard let e, let l = listed[e], let sha = sha256(l.sha256) else { return nil }
            out.append(id(l.photo, sha))
        }
        return out.isEmpty ? nil : out
    }

    /// The log speaks of photos, a cloud of files.
    static func states(_ log: [String: DeletionLog.State], for photos: [CloudPlan.Photo]) -> [String: DeletionLog.State] {
        Dictionary(photos.compactMap { p in log[photo(of: p.id)].map { (p.id, $0) } }, uniquingKeysWith: { a, _ in a })
    }

    /// Files of deleted photos that a cloud still holds: Drime lists them no longer, so they are known by what was copied there.
    static func gone(_ held: [String: CloudPlan.Held], proven: [String: FileDigest], listed: [CloudPlan.Photo],
                     log: [String: DeletionLog.State]) -> [CloudPlan.Photo] {
        let there = Set(listed.map(\.id))
        return held.compactMap { id, h -> CloudPlan.Photo? in
            guard !there.contains(id), let s = log[photo(of: id)], s.action != .restore, let sha = proven[h.path]?.sha256 else { return nil }
            return CloudPlan.Photo(id: id, sha256: sha, path: h.path)
        }.sorted { $0.id < $1.id }
    }

    /// Photos that Drime lists again after they were deleted: restored there, or added again. Only a listing made well after
    /// the deletion says so – an older one still shows what was just deleted.
    static func returned(_ log: [String: DeletionLog.State], listed: Set<String>, listedAt: Double) -> [String] {
        log.compactMap { photo, s in s.action != .restore && listedAt > s.at + 60 && listed.contains(photo) ? photo : nil }.sorted()
    }
}
