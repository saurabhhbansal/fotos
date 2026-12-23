import Foundation

/// How well the faces of each person's group hang together, for cleaning it up (AI assistants: `review_person`).
/// Only numbers leave this file, never a face vector. It changes nothing.
enum PeopleFit {
    /// Alike faces inside a group. Somebody who does not belong there is usually a look of their own.
    struct Look: Sendable, Equatable {
        var photos: Int
        /// Similarity to the biggest look (that one: 1)
        var fit: Float
        /// The other person this look resembles most, if anybody
        var near: String?, nearFit: Float?
        /// Photos, from the most typical one to the least
        var examples: [String]
    }
    struct Row: Sendable, Equatable {
        var asset: String
        /// Index in `looks`; nil: like none of them
        var look: Int?
        /// In the group: similarity to its biggest look. Missing ones: to the look they resemble. nil: nothing to compare
        var fit: Float?
        /// In the group: another person it resembles. Missing ones: the person it is with now
        var near: String?, nearFit: Float?
        /// Put or confirmed by hand
        var confirmed = false
    }
    struct Group: Sendable, Equatable {
        var looks: [Look] = []
        /// Worst first; those that cannot be compared at the end
        var inside: [Row] = []
        /// Photos elsewhere that may show this person, best first (compared with the looks that are surely theirs)
        var missing: [Row] = []
        /// People who may be the same person, most alike first
        var alike: [Alike] = []
    }
    struct Alike: Sendable, Equatable { var person: String; var fit: Float }

    /// Looks are cut finer than for grouping: here two people in one group should come apart.
    static let finer: Float = 0.08
    private static let maxFaces = 3_000, maxLooks = 20, maxMissing = 300, examples = 6

    /// `library`: the photos that may be seen. `people`: who may be seen; faces of `hidden` people are left out altogether,
    /// everybody else's count as nobody's.
    static func review(_ store: FaceStore = .shared, library: Set<String>, people: Set<String>, hidden: Set<String>,
                       model: FaceModel = .current) -> [String: Group] {
        let t = model.tuning
        var mine: [String: [FaceRecord]] = [:], free: [FaceRecord] = []
        for f in store.allFaces().sorted(by: { $0.id < $1.id }) where library.contains(f.asset) {
            if let p = f.person, people.contains(p) { mine[p, default: []].append(f) }
            else if let p = f.person, hidden.contains(p) { continue }
            else if usable(f, model) { free.append(f) }
        }
        let ids = mine.keys.sorted()

        // 1. the looks of everybody
        struct Center { var person: String; var look: Int; var count: Int; var mean: [Float] }
        var centers: [Center] = [], main: [String: (sum: [Float], count: Int, members: Set<String>)] = [:]
        var out: [String: Group] = [:], lookOf: [String: Int] = [:]
        for p in ids {
            var faces = mine[p]!.filter { usable($0, model) }
            if faces.count > maxFaces {
                faces = Array(faces.sorted {
                    let a = $0.face.coverScore, b = $1.face.coverScore
                    return a != b ? a > b : $0.id < $1.id
                }.prefix(maxFaces))
            }
            out[p] = Group()
            guard !faces.isEmpty else { continue }
            let groups = FaceGrouping.groups(faces.map { $0.face.embedding! }, photos: Array(faces.indices), threshold: t.link + finer)
                .sorted { $0.count != $1.count ? $0.count > $1.count : $0.members[0] < $1.members[0] }
            let kept = groups.enumerated().filter { $0.offset == 0 || $0.element.count >= 3 }.prefix(maxLooks).map(\.element)
            main[p] = (kept[0].sum, kept[0].count, Set(kept[0].members.map { faces[$0].id }))
            for (n, g) in kept.enumerated() {
                let mean = g.sum.map { $0 / Float(g.count) }
                centers.append(Center(person: p, look: n, count: g.count, mean: mean))
                for m in g.members { lookOf[faces[m].id] = n }
                let order = g.members.map { (faces[$0], PeopleClusterer.dot(faces[$0].face.embedding!, mean)) }
                    .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.id < $1.0.id }.map(\.0.asset)
                let some = min(examples, order.count)
                var shown: [String] = []
                for k in 0..<some {
                    let a = order[some == 1 ? 0 : k * (order.count - 1) / (some - 1)]
                    if !shown.contains(a) { shown.append(a) }
                }
                out[p]!.looks.append(Look(photos: 0, fit: n == 0 ? 1 : FaceGrouping.average(g.sum, g.count, kept[0].sum, kept[0].count), examples: shown))
            }
        }
        guard !centers.isEmpty else {
            for p in ids { out[p]!.inside = rows(mine[p]!.map { Row(asset: $0.asset, confirmed: $0.manual) }) }
            return out
        }
        let means = centers.map(\.mean)
        /// The best other person in a row of similarities
        func nearest(_ row: UnsafeBufferPointer<Float>, not p: String) -> (String, Float)? {
            var best: (String, Float)?
            for (n, c) in centers.enumerated() where c.person != p && row[n] >= t.suggest && row[n] > (best?.1 ?? -1) { best = (c.person, row[n]) }
            return best
        }
        FaceGrouping.eachRow(means, against: means) { i, row in
            guard let b = nearest(row, not: centers[i].person) else { return }
            out[centers[i].person]!.looks[centers[i].look].near = b.0
            out[centers[i].person]!.looks[centers[i].look].nearFit = b.1
        }

        /// Looks that speak for the person: the biggest one and those resembling it more than anybody else. A look of somebody
        /// put there by mistake must not call in the rest of theirs.
        let theirs = centers.map { c -> Bool in
            let l = out[c.person]!.looks[c.look]
            return c.look == 0 || (l.fit >= t.suggest && l.fit >= (l.nearFit ?? -1))
        }
        var alike: [String: [String: Float]] = [:]
        FaceGrouping.eachRow(means, against: means) { i, row in
            let p = centers[i].person
            for (n, c) in centers.enumerated() where theirs[i] && theirs[n] && c.person != p && row[n] >= t.suggest && row[n] > (alike[p]?[c.person] ?? -1) {
                alike[p, default: [:]][c.person] = row[n]
            }
        }

        // 2. every face in a group against all looks
        var missing: [String: [Row]] = [:]
        let photos = mine.mapValues { Set($0.map(\.asset)) }
        /// Offers a face to the people it resembles about as much as anybody. `own`: its similarity to the best look of the
        /// person it is with; `fit`: to their biggest one.
        func offer(_ f: FaceRecord, _ row: UnsafeBufferPointer<Float>, own: Float, fit: Float?) {
            guard !f.manual else { return }
            var best: [String: (Int, Float)] = [:], top = own
            for (n, c) in centers.enumerated() where theirs[n] && c.person != f.person && row[n] >= t.suggest {
                if row[n] > (best[c.person]?.1 ?? -1) { best[c.person] = (c.look, row[n]) }
                top = max(top, row[n])
            }
            for (p, b) in best where b.1 >= top - t.lead && !f.rejected.contains(p) && photos[p]?.contains(f.asset) != true {
                missing[p, default: []].append(Row(asset: f.asset, look: b.0, fit: b.1, near: f.person.flatMap { people.contains($0) ? $0 : nil }, nearFit: fit))
            }
        }
        for p in ids {
            let all = mine[p]!, faces = all.filter { usable($0, model) }
            var list = all.filter { !usable($0, model) }.map { Row(asset: $0.asset, confirmed: $0.manual) }
            FaceGrouping.eachRow(faces.map { $0.face.embedding! }, against: means) { i, row in
                let f = faces[i], v = f.face.embedding!, m = main[p]!
                var own: (Int, Float)?
                for (n, c) in centers.enumerated() where c.person == p {
                    // not compared with itself
                    let s = lookOf[f.id] != c.look ? row[n] : c.count == 1 ? -1 : (row[n] * Float(c.count) - PeopleClusterer.dot(v, v)) / Float(c.count - 1)
                    if s > (own?.1 ?? -1) { own = (c.look, s) }
                }
                let look = lookOf[f.id] ?? own.flatMap { $0.1 >= t.link ? $0.0 : nil }
                let inMain = m.members.contains(f.id), others = inMain ? m.count - 1 : m.count
                let fit = others == 0 ? nil : (PeopleClusterer.dot(v, m.sum) - (inMain ? PeopleClusterer.dot(v, v) : 0)) / Float(others)
                let near = nearest(row, not: p)
                list.append(Row(asset: f.asset, look: look, fit: fit, near: near?.0, nearFit: near?.1, confirmed: f.manual))
                offer(f, row, own: own?.1 ?? -1, fit: fit)
            }
            out[p]!.inside = rows(list)
        }
        FaceGrouping.eachRow(free.map { $0.face.embedding! }, against: means) { i, row in offer(free[i], row, own: -1, fit: nil) }

        for p in ids {
            for r in out[p]!.inside { if let l = r.look { out[p]!.looks[l].photos += 1 } }
            out[p]!.alike = Array((alike[p] ?? [:]).map { Alike(person: $0.key, fit: $0.value) }
                .sorted { $0.fit != $1.fit ? $0.fit > $1.fit : $0.person < $1.person }.prefix(10))
            var seen = Set<String>()
            out[p]!.missing = Array((missing[p] ?? []).sorted { $0.fit! != $1.fit! ? $0.fit! > $1.fit! : $0.asset < $1.asset }
                .filter { seen.insert($0.asset).inserted }.prefix(maxMissing))
        }
        return out
    }

    private static func usable(_ f: FaceRecord, _ model: FaceModel) -> Bool { f.face.comparable(model) && f.face.embedding != nil }

    /// Worst first, each photo once
    private static func rows(_ l: [Row]) -> [Row] {
        var seen = Set<String>()
        return l.sorted { a, b in
            switch (a.fit, b.fit) {
            case let (x?, y?): return x != y ? x < y : a.asset < b.asset
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.asset < b.asset
            }
        }.filter { seen.insert($0.asset).inserted }
    }
}
