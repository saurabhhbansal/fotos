import Foundation

/// Which large previews (1600 px, for full screen) the app keeps, without PhotoKit (checked on its own:
/// scripts/check-backup.swift).
///
/// - On the iPhone, or freed with its compressed copy in Photos: iOS draws the picture from there – a stored large
///   preview is a leftover and goes, once that file is proven to be in Photos.
/// - Freed or hidden without such a copy: the preview is the only picture usable offline – always kept.
/// - Only in Drime: a cache of what was opened, the longest unseen goes first beyond the owner's limit;
///   "Keep Large Previews Offline" keeps them all.
enum PreviewPolicy {
    enum Place: Equatable, Sendable {
        /// localIdentifier in Photos
        case onIPhone(String)
        case copyInPhotos(String)
        case onlyHere
        case inDrime
        /// Not in the library (deleted, or listed later): treated as cache
        case unknown
        var photosID: String? {
            switch self {
            case .onIPhone(let l), .copyInPhotos(let l): l
            case .onlyHere, .inDrime, .unknown: nil
            }
        }
        var isCache: Bool { self == .inDrime || self == .unknown }
    }
    struct Entry: Sendable { let id: String; let place: Place; let used: Date; let size: Int }

    /// Not touched for this long: hiding and freeing store a preview shortly before the item leaves Photos.
    static let settle: TimeInterval = 24 * 3600
    static let unknownAge: TimeInterval = 30 * 24 * 3600
    static let defaultGB = 2
    static let choices = [2, 10, 30]

    /// IDs whose large preview can go. `present`: localIdentifiers just seen in Photos; `limit` in bytes for the
    /// cache (nil = none).
    static func removable(_ entries: [Entry], present: Set<String>, limit: Int?, keepAll: Bool, now: Date) -> [String] {
        var out: [String] = []
        var cache: [Entry] = []
        for e in entries {
            let age = now.timeIntervalSince(e.used)
            if let lid = e.place.photosID {
                if present.contains(lid), age > settle { out.append(e.id) }
            } else if e.place == .unknown, age > unknownAge {
                out.append(e.id)
            } else if e.place.isCache {
                cache.append(e)
            }
        }
        if !keepAll, let limit { out += overflow(cache, limit: limit) }
        return out
    }

    /// Longest unseen first, down to 90 % (so that not every new preview starts a clean-up).
    static func overflow(_ cache: [Entry], limit: Int) -> [String] {
        var total = cache.reduce(0) { $0 + $1.size }
        guard total > limit else { return [] }
        let target = limit / 10 * 9
        var out: [String] = []
        for e in cache.sorted(by: { ($0.used, $0.id) < ($1.used, $1.id) }) {
            if total <= target { break }
            out.append(e.id); total -= e.size
        }
        return out
    }

    /// First limit for someone who never chose one: 2 GB, or the next size that holds what is stored already
    /// (0 = no limit) – an update never drops a preview of a photo that is only in Drime.
    static func startLimit(cached bytes: Int) -> Int {
        // a little room: at the edge the next preview would already push one out
        choices.first { bytes <= ($0 << 30) / 10 * 9 } ?? 0
    }
}
