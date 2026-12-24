import Foundation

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
            // 1. merged by hand: stays with that person, and so does whoever Apple adds to this group. A few faces moved by
            // hand do not pull the rest of their group along.
            if let m = byHand.first(where: { $0.value * 2 > list.count }) { person[g] = m.key; continue }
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
}
