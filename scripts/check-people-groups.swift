import Foundation

// swiftc App/Intelligence/AppleGroups.swift App/Drime/CaptionMerge.swift scripts/check-people-groups.swift && ./check-people-groups
typealias F = AppleGroups.Face
nonisolated(unsafe) var checks = 0, made = 0
func expect(_ ok: Bool, _ what: String) { checks += 1; if !ok { print("FAILED: \(what)"); exit(1) } }

/// Applies the answer like the app does
func group(_ faces: [F]) -> [F] {
    let change = AppleGroups.assign(faces) { made += 1; return "p\(made)" }
    return faces.map { f in var f = f; if let c = change[f.id] { f.person = c }; return f }
}
func people(_ f: [F]) -> [String: Set<String>] {
    var m: [String: Set<String>] = [:]
    for x in f { if let p = x.person { m[p, default: []].insert(x.id) } }
    return m
}

@main struct Check {
    static func main() {
        // from nothing: exactly Apple's groups, also of one face
        var a = [F(id: "1", group: "A"), F(id: "2", group: "A"), F(id: "3", group: "B"), F(id: "4", group: "C")]
        a = group(a)
        expect(Set(people(a).values) == [["1", "2"], ["3"], ["4"]], "raw groups")
        // the same again: nothing changes
        expect(AppleGroups.assign(a) { "x" }.isEmpty, "stable")
        // Apple names its groups anew: people stay
        let renamed = a.map { f in var f = f; f.group += "'"; return f }
        expect(AppleGroups.assign(renamed) { "x" }.isEmpty, "stable with other group ids")
        // a new face joins
        let more = group(a + [F(id: "5", group: "A")])
        expect(more.last!.person == a[0].person, "joins")
        // merged by hand (B into A): stays, also with a new face in B, and when Apple's B is the bigger one
        var m = a
        m[2].person = a[0].person; m[2].manual = true
        expect(AppleGroups.assign(m) { "x" }.isEmpty, "merge stays")
        let grown = group(m + [F(id: "6", group: "B")])
        // a single moved face is all of B before; the new face follows only when most of the group was merged
        expect(grown.last!.person != nil, "somebody")
        var big = (0..<9).map { F(id: "b\($0)", group: "B", person: "P", manual: true) } + [F(id: "a", group: "A", person: "P")]
        big.append(F(id: "new", group: "B"))
        let g2 = group(big)
        expect(Set(g2.compactMap(\.person)) == ["P"], "bigger merged group keeps the merge")
        // Apple splits a group: the bigger part keeps the person, the other is somebody new
        let split = group((0..<5).map { F(id: "s\($0)", group: $0 < 3 ? "A" : "B", person: "P") })
        expect(split[0].person == "P" && split[4].person != "P" && split[4].person != nil && split[3].person == split[4].person, "split")
        // Apple puts two together: the bigger one's person
        let join = group([F(id: "1", group: "A", person: "P"), F(id: "2", group: "A", person: "P"), F(id: "3", group: "A", person: "Q")])
        expect(people(join) == ["P": ["1", "2", "3"]], "join")
        // one face moved by hand does not pull the others along, and stays
        let moved = group([F(id: "1", group: "A", person: "Q", manual: true), F(id: "2", group: "A", person: "P"), F(id: "3", group: "A", person: "P")])
        expect(moved.map(\.person) == ["Q", "P", "P"], "moved face")
        // "Not this person" is never undone
        let no = group([F(id: "1", group: "A", person: "P"), F(id: "2", group: "A", person: nil, rejected: ["P"])])
        expect(no[1].person == nil, "rejected")

        // at random: nobody gets lost, by hand stays, the same input the same answer, no two untouched groups in one person
        var rng = SystemRandomNumberGenerator()
        for round in 0..<3000 {
            var faces = (0..<Int.random(in: 1...40, using: &rng)).map { F(id: "f\($0)", group: "g\(Int.random(in: 0...9, using: &rng))") }
            faces = group(faces)
            for _ in 0..<3 {
                for i in faces.indices {
                    switch Int.random(in: 0..<12, using: &rng) {
                    case 0: faces[i].group = "g\(Int.random(in: 0...12, using: &rng))"
                    case 1: faces[i].person = faces.randomElement()!.person ?? "P"; faces[i].manual = true
                    case 2: if let p = faces[i].person { faces[i].rejected.append(p); faces[i].person = nil; faces[i].manual = false }
                    default: break
                    }
                }
                let new = group(faces)
                for (o, n) in zip(faces, new) {
                    if o.manual { expect(n.person == o.person, "\(round): by hand stays") }
                    if let p = n.person, !n.manual { expect(!n.rejected.contains(p), "\(round): rejected") }
                    if !n.manual, n.rejected.isEmpty { expect(n.person != nil, "\(round): somebody") }
                }
                expect(AppleGroups.assign(new) { "again" }.isEmpty, "\(round): settled")
                faces = new
            }
        }
        // captions: here, in Photos, when they last agreed
        typealias C = CaptionMerge
        func c(_ h: String?, _ p: String?, _ b: String?) -> C { C.decide(here: h, inPhotos: p, base: b) }
        expect(c(nil, nil, nil) == .same && c("a", "a", nil) == .same && c("", nil, nil) == .same, "same captions")
        expect(c(nil, "a", nil) == .take("a"), "first seen in Photos")
        expect(c("a", nil, nil) == .write("a"), "written here before iOS 27")
        expect(c("a", "b", "a") == .take("b"), "changed in Photos")
        expect(c("b", "a", "a") == .write("b"), "changed here")
        expect(c("a", nil, "a") == .take(nil), "removed in Photos")
        expect(c(nil, "a", "a") == .write(nil), "removed here")
        expect(c("b", "c", "a") == .take("c"), "both changed: Photos")
        expect(c("b", nil, "a") == .write("b"), "removed there, new here: nothing is lost")
        // whatever happened, both are the same afterwards and nothing more is to do
        let some: [String?] = [nil, "", "a", "b", "c"]
        for h in some { for p in some { for b in some {
            var h2 = h, p2 = p
            switch c(h, p, b) { case .same: break; case .take(let t): h2 = t; case .write(let t): p2 = t }
            expect(C.text(h2) == C.text(p2) && c(h2, p2, p2) == .same, "captions agree")
        } } }

        // 60,000 faces in 9,000 groups in a moment
        let many = (0..<60_000).map { F(id: "\($0)", group: "\($0 % 9000)") }
        let t = Date(); _ = group(many); let took = Date().timeIntervalSince(t)
        expect(took < 5, "took \(took) s")
        print("people groups: \(checks) checks ok")
    }
}
