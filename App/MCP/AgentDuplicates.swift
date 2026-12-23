import Foundation

/// Duplicate groups for the agent: byte-identical files, and near-identical pictures taken in the same moment.
/// Only suggestions – nothing is removed without the owner.
enum AgentDuplicates {
    struct Candidate: Sendable {
        var id: String
        var taken: Date
        var video: Bool
        var sha: String?
        var pixels: Int
        var bytes: Int64
        var favorite: Bool
        var caption: Bool
        var albums: Int
        var onPhone: Bool
        var backedUp: Bool
        var live: Bool
    }

    /// Pictures at most this far apart in time are compared …
    static let window: TimeInterval = 120
    /// … with this many followers, and must look this much alike (cosine of the MobileCLIP vectors).
    static let neighbours = 12
    static let alike: Float = 0.985

    /// `similarity` returns nil when one of the two was not analysed yet.
    static func groups(_ all: [Candidate], similarity: (String, String) -> Float?) -> [AgentDuplicateGroup] {
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [AgentDuplicateGroup] = []
        // identical: the same bytes, shown in the same size (one of them may be cropped)
        var bySHA: [String: [Candidate]] = [:]
        for c in all { if let s = c.sha { bySHA["\(s) \(c.pixels)", default: []].append(c) } }
        var shown = Set<String>()     // members of an identical group other than its keeper
        for (_, l) in bySHA.sorted(by: { $0.key < $1.key }) where l.count > 1 {
            let (keep, why) = keeper(l)
            out.append(AgentDuplicateGroup(kind: "identical", keep: keep, reason: why, items: l.map(\.id).sorted(), bytes: extra(l, keep)))
            shown.formUnion(l.map(\.id).filter { $0 != keep })
        }
        // similar: neighbours in time, chained (a – b – c), one representative per identical group
        let photos = all.filter { !$0.video && !shown.contains($0.id) }.sorted { ($0.taken, $0.id) < ($1.taken, $1.id) }
        var parent: [String: String] = [:]
        func root(_ x: String) -> String { var r = x; while let p = parent[r], p != r { r = p }; return r }
        for (i, a) in photos.enumerated() {
            for b in photos[(i + 1)...].prefix(neighbours) {
                guard b.taken.timeIntervalSince(a.taken) <= window else { break }
                guard let s = similarity(a.id, b.id), s >= alike else { continue }
                let x = root(a.id), y = root(b.id)
                if x != y { parent[y] = x; parent[x] = x }
            }
        }
        var sets: [String: [String]] = [:]
        for id in parent.keys { sets[root(id), default: []].append(id) }
        for l in sets.values.map({ $0.sorted() }).sorted(by: { $0[0] < $1[0] }) where l.count > 1 {
            let members = l.compactMap { byID[$0] }
            let (keep, why) = keeper(members)
            out.append(AgentDuplicateGroup(kind: "similar", keep: keep, reason: why, items: l, bytes: extra(members, keep)))
        }
        return out
    }

    private static func extra(_ l: [Candidate], _ keep: String) -> Int64 { l.reduce(0) { $0 + ($1.id == keep ? 0 : $1.bytes) } }

    /// The copy worth keeping, and what decided it.
    static func keeper(_ l: [Candidate]) -> (id: String, reason: String) {
        let rules: [(String, (Candidate) -> Double)] = [
            ("is a favourite", { $0.favorite ? 1 : 0 }),
            ("has a caption", { $0.caption ? 1 : 0 }),
            ("is in more albums", { Double($0.albums) }),
            ("has the higher resolution", { Double($0.pixels) }),
            ("is a Live Photo", { $0.live ? 1 : 0 }),
            ("is backed up", { $0.backedUp ? 1 : 0 }),
            ("is on the iPhone", { $0.onPhone ? 1 : 0 }),
            ("is the larger file", { Double($0.bytes) }),
        ]
        var left = l
        var reason: String?
        for (name, value) in rules where left.count > 1 {
            let best = left.map(value).max() ?? 0
            let top = left.filter { value($0) == best }
            if top.count < left.count { reason = reason ?? name; left = top }
        }
        let pick = left.min { ($0.taken, $0.id) < ($1.taken, $1.id) }
        return (pick?.id ?? "", reason ?? "was taken first")
    }

    /// Cosine of two stored picture vectors (4-byte Float scale, then one signed byte per value).
    static func cosine(_ a: Data, _ b: Data) -> Float? {
        guard a.count == b.count, a.count > 4 else { return nil }
        let n = a.count - 4
        return a.withUnsafeBytes { x in
            b.withUnsafeBytes { y in
                var sum: Int32 = 0
                for i in 0..<n {
                    sum &+= Int32(Int8(bitPattern: x[4 + i])) * Int32(Int8(bitPattern: y[4 + i]))
                }
                let sa = x.loadUnaligned(fromByteOffset: 0, as: Float.self), sb = y.loadUnaligned(fromByteOffset: 0, as: Float.self)
                return Float(sum) * sa * sb
            }
        }
    }
}
