import Foundation
import Accelerate

/// Agglomerative grouping of face vectors with average linkage, the pure mathematics of People:
/// the two most alike groups become one, again and again, while the average similarity over *all* pairs between them
/// is high enough. One lookalike can therefore never chain two people together, and two faces of the same photo are
/// never put in one group. The strongest pairs go first (so the first groups are the safest ones) and ties are
/// broken by position: the same faces always give the same groups, in whatever order they arrived.
enum FaceGrouping {
    /// A group: the sum of its (unit) vectors is all average linkage needs – the average over all pairs of a and b
    /// is sum(a)·sum(b) / (count(a)·count(b)).
    struct Group: Sendable {
        var members: [Int]
        var sum: [Float]
        var photos: Set<Int>
        var count: Int { members.count }
    }

    /// Links kept per face while the first groups form; later rounds compare whole groups, so none is missed.
    private static let linksPerFace = 24

    /// `photos`: the photo each face is in (any number per photo). `threshold`: average similarity needed.
    /// Two single faces need `pairExtra` more: one pair says less than an average.
    static func groups(_ vectors: [[Float]], photos: [Int], threshold: Float, pairExtra: Float = 0) -> [Group] {
        let n = vectors.count
        guard n > 0 else { return [] }
        var state = State(vectors: vectors, photos: photos, threshold: threshold, pairExtra: pairExtra)
        // 1. single faces: the closest ones of each
        var links: [(Int, Int)] = []
        eachRow(vectors, against: vectors) { i, row in
            var best: [(j: Int, s: Float)] = []
            for j in 0..<n {
                let s = row[j]
                guard s >= threshold, j != i, photos[j] != photos[i] else { continue }
                if best.count == linksPerFace, s <= best[linksPerFace - 1].s { continue }
                let at = best.firstIndex { $0.s < s } ?? best.count
                best.insert((j, s), at: at)
                if best.count > linksPerFace { best.removeLast() }
            }
            for b in best { links.append((min(i, b.j), max(i, b.j))) }
        }
        state.merge(links)
        // 2. whole groups against everything, until nothing changes
        for _ in 0..<4 {
            let ids = state.alive()
            let big = ids.filter { state.groups[$0].count > 1 }
            guard !big.isEmpty else { break }
            let counts = ids.map { Float(state.groups[$0].count) }
            var again: [(Int, Int)] = []
            eachRow(big.map { state.groups[$0].sum }, against: ids.map { state.groups[$0].sum }) { i, row in
                let a = big[i], na = Float(state.groups[a].count)
                for j in ids.indices where ids[j] != a && row[j] >= threshold * na * counts[j] {
                    again.append((min(a, ids[j]), max(a, ids[j])))
                }
            }
            if !state.merge(again) { break }
        }
        return state.alive().map { i in
            var g = state.groups[i]; g.members.sort(); return g
        }
    }

    static func average(_ a: [Float], _ na: Int, _ b: [Float], _ nb: Int) -> Float {
        guard a.count == b.count, na > 0, nb > 0 else { return -1 }
        return vDSP.dot(a, b) / Float(na * nb)
    }

    /// Calls back with the dot products of every row of `a` with all of `b` (Accelerate, in blocks).
    static func eachRow(_ a: [[Float]], against b: [[Float]], _ body: (Int, UnsafeBufferPointer<Float>) -> Void) {
        guard let d = a.first?.count, d > 0, !b.isEmpty else { return }
        let m = b.count
        var columns = [Float](repeating: 0, count: d * m)     // d × m
        columns.withUnsafeMutableBufferPointer { out in
            for (j, v) in b.enumerated() { v.withUnsafeBufferPointer { v in for k in 0..<d { out[k * m + j] = v[k] } } }
        }
        let block = max(1, min(256, 2_000_000 / m))
        var out = [Float](repeating: 0, count: min(block, a.count) * m)
        var start = 0
        while start < a.count {
            let end = min(start + block, a.count)
            let rows = Array(a[start..<end].joined())
            vDSP_mmul(rows, 1, columns, 1, &out, 1, vDSP_Length(end - start), vDSP_Length(m), vDSP_Length(d))
            out.withUnsafeBufferPointer { p in
                for i in start..<end { body(i, UnsafeBufferPointer(rebasing: p[((i - start) * m)..<((i - start + 1) * m)])) }
            }
            start = end
        }
    }

    // MARK: Merging

    private struct Candidate {
        let score: Float; let a: Int, b: Int; let va: Int, vb: Int
        func before(_ o: Candidate) -> Bool {
            score != o.score ? score > o.score : (a, b) < (o.a, o.b)
        }
    }

    private struct State {
        var groups: [Group]
        private var version: [Int]
        private var near: [Set<Int>]
        private var heap: [Candidate] = []
        let threshold: Float, pairExtra: Float

        init(vectors: [[Float]], photos: [Int], threshold: Float, pairExtra: Float) {
            groups = vectors.indices.map { Group(members: [$0], sum: vectors[$0], photos: [photos[$0]]) }
            version = Array(repeating: 0, count: vectors.count)
            near = Array(repeating: [], count: vectors.count)
            self.threshold = threshold; self.pairExtra = pairExtra
        }

        func alive() -> [Int] { groups.indices.filter { !groups[$0].members.isEmpty } }

        /// Merges along these links (and those that follow from them), best first. True if anything was merged.
        @discardableResult
        mutating func merge(_ links: [(Int, Int)]) -> Bool {
            heap.removeAll(keepingCapacity: true)
            for i in near.indices { near[i].removeAll() }
            for (a, b) in links where near[a].insert(b).inserted { near[b].insert(a); offer(a, b) }
            var any = false
            while let c = pop() {
                guard version[c.a] == c.va, version[c.b] == c.vb else { continue }
                // the bigger one takes the other in
                let (a, b) = groups[c.a].count >= groups[c.b].count ? (c.a, c.b) : (c.b, c.a)
                any = true
                groups[a].members += groups[b].members
                vDSP.add(groups[a].sum, groups[b].sum, result: &groups[a].sum)
                groups[a].photos.formUnion(groups[b].photos)
                groups[b] = Group(members: [], sum: [], photos: [])
                version[a] += 1; version[b] += 1
                let others = near[a].union(near[b]).subtracting([a, b])
                near[b] = []; near[a] = others
                for o in others { near[o].remove(b); near[o].insert(a); offer(min(a, o), max(a, o)) }
            }
            return any
        }

        private mutating func offer(_ a: Int, _ b: Int) {
            let g = groups[a], h = groups[b]
            let score = FaceGrouping.average(g.sum, g.count, h.sum, h.count)
            guard score >= threshold + (g.count == 1 && h.count == 1 ? pairExtra : 0),
                  g.photos.isDisjoint(with: h.photos) else { return }
            heap.append(Candidate(score: score, a: a, b: b, va: version[a], vb: version[b]))
            var i = heap.count - 1
            while i > 0, heap[i].before(heap[(i - 1) / 2]) { heap.swapAt(i, (i - 1) / 2); i = (i - 1) / 2 }
        }

        private mutating func pop() -> Candidate? {
            guard let first = heap.first else { return nil }
            let last = heap.removeLast()
            if !heap.isEmpty {
                heap[0] = last
                var i = 0
                while true {
                    var best = i
                    for c in [2 * i + 1, 2 * i + 2] where c < heap.count && heap[c].before(heap[best]) { best = c }
                    if best == i { break }
                    heap.swapAt(i, best); i = best
                }
            }
            return first
        }
    }
}
