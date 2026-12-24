#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// Apple's documentation counts face boxes from the top of the picture. Whether this iOS does is seen on the photos
/// themselves: a second detector (Vision) says where the faces are.
enum FaceBoxes {
    static func overlap(_ a: CGRect, _ b: CGRect) -> Double {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        let both = Double(i.width * i.height), all = Double(a.width * a.height + b.width * b.height) - both
        return all > 0 ? both / all : 0
    }
    static func flipped(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height) }

    /// 1: the box is right as it is, -1: upside down, 0: this one does not tell (in the middle, or no face seen there)
    static func vote(_ box: CGRect, seen: [CGRect]) -> Int {
        let up = seen.map { overlap(box, $0) }.max() ?? 0, down = seen.map { overlap(flipped(box), $0) }.max() ?? 0
        if up >= 0.25, down < 0.1 { return 1 }
        return down >= 0.25 && up < 0.1 ? -1 : 0
    }
    /// true: upside down; nil: not clear yet
    static func upsideDown(_ votes: [Int]) -> Bool? {
        let up = votes.filter { $0 > 0 }.count, down = votes.filter { $0 < 0 }.count
        guard up + down >= 6 else { return nil }
        return Double(down) >= 0.8 * Double(up + down) ? true : Double(up) >= 0.8 * Double(up + down) ? false : nil
    }
}

/// Apple's groups of faces (Media Intelligence, iOS 27) become the people of this app. Shown exactly as Apple made them,
/// also somebody seen only once; what was changed here by hand since – merged, moved, "Not this person" – outlives the
/// next grouping. No dependencies (scripts/check-people-groups.swift).
enum AppleGroups {
    struct Face {
        var id: String
        /// Apple's group; it may be another one after every grouping
        var group: String
        var person: String?
        var manual = false
        var rejected: [String] = []
    }

    /// Who each face belongs to now (only the faces that change; nil: nobody).
    static func assign(_ faces: [Face], newPerson: () -> String) -> [String: String?] {
        var groups: [String: [Face]] = [:]
        for f in faces { groups[f.group, default: []].append(f) }
        struct Vote { var group: String; var person: String; var count: Int; var size: Int }
        var votes: [Vote] = [], person: [String: String] = [:]
        for (g, list) in groups {
            var own: [String: Int] = [:], byHand: [String: Int] = [:]
            for f in list { if let p = f.person { if f.manual { byHand[p, default: 0] += 1 } else { own[p, default: 0] += 1 } } }
            // 1. merged by hand: stays with that person, and so does whoever Apple adds to this group, now and later. A few
            // faces moved by hand do not pull the rest of their group along.
            if let m = byHand.keys.first(where: { (byHand[$0]! + (own[$0] ?? 0)) * 2 > list.count }) { person[g] = m; continue }
            for (p, n) in own { votes.append(Vote(group: g, person: p, count: n, size: list.count)) }
        }
        votes.sort {
            if $0.count != $1.count { return $0.count > $1.count }
            if $0.size != $1.size { return $0.size > $1.size }
            return ($0.group, $0.person) < ($1.group, $1.person)
        }
        // 2. each person stays with the group that has most of their faces
        var taken = Set<String>()
        for v in votes where person[v.group] == nil && !taken.contains(v.person) { person[v.group] = v.person; taken.insert(v.person) }

        var out: [String: String?] = [:]
        for g in groups.keys.sorted() {
            let list = groups[g]!
            // 3. the others are somebody new – unless every face there was placed by hand
            guard let p = person[g] ?? (list.contains { !$0.manual } ? newPerson() : nil) else { continue }
            for f in list where !f.manual {
                let who: String? = f.rejected.contains(p) ? nil : p
                if f.person != who { out[f.id] = .some(who) }
            }
        }
        return out
    }

    /// Two people with names may turn out to be one group of Apple's. `names`: who has one.
    /// A name is never lost: somebody without one becomes (`rename`: old → new) the named person who joined them; two
    /// different names stay two people.
    static func keepNames(_ names: [String: String], _ faces: [Face], _ change: [String: String?]) -> (change: [String: String?], rename: [String: String]) {
        var change = change, rename: [String: String] = [:]
        var mine: [String: [Face]] = [:]
        for f in faces { if let p = f.person, names[p] != nil { mine[p, default: []].append(f) } }
        for (p, list) in mine.sorted(by: { ($1.value.count, $0.key) < ($0.value.count, $1.key) }) {
            guard list.allSatisfy({ !$0.manual && change[$0.id] != nil }) else { continue }      // still has photos
            var to: [String: Int] = [:]
            for f in list { if let q = change[f.id] ?? nil { to[q, default: 0] += 1 } }
            guard let q = to.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key else { continue }
            if names[q] == nil, rename[q] == nil { rename[q] = p }
            else if (names[q] ?? rename[q].flatMap { names[$0] }) != names[p] { for f in list { change[f.id] = nil } }
        }
        return (change, rename)
    }
}
