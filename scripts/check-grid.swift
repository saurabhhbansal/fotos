import Foundation

// Which tiles of a grid go and come when its photos change (App/Library/GridDiff.swift).
@main
enum CheckGrid {
    static func main() {
        var failed = 0
        func check(_ ok: Bool, _ what: String) { if !ok { failed += 1; print("FAILED: \(what)") } }
        func diff(_ old: [String], _ new: [String]) -> GridDiff? { GridDiff.between(old, new) { $0 } }
        func list(_ s: String) -> [String] { s.map(String.init) }

        check(diff(list("abcde"), list("abcde")) == nil, "nothing changed")
        check(diff(list("abcde"), list("abde")) == GridDiff(removed: [2], inserted: []), "one deleted")
        check(diff(list("abc"), list("abcd")) == GridDiff(removed: [], inserted: [3]), "a new one at the end")
        check(diff(list("abc"), list("xabc")) == GridDiff(removed: [], inserted: [0]), "a new one at the start")
        check(diff(list("abcdef"), list("acdxf")) == GridDiff(removed: [1, 4], inserted: [3]), "both at once")
        check(diff([], list("ab")) == GridDiff(removed: [], inserted: [0, 1]), "the first ones")
        check(diff(list("ab"), []) == GridDiff(removed: [0, 1], inserted: []), "the last ones gone")
        check(diff(list("abcd"), list("dcba")) == nil, "sorted anew")
        check(diff(list("abcd"), list("acbd")) == nil, "two changed places")

        // one id twice: whatever is said must add up, or the grid crashes
        check(diff(list("xb"), list("cxx")) == nil, "one id twice, one more than the numbers say")
        check(diff(list("axxb"), list("axb")) == GridDiff(removed: [2], inserted: []), "one of the two gone")
        var random = SystemRandomNumberGenerator(), wrong = 0
        for _ in 0..<20_000 {
            let a = (0..<Int.random(in: 0...6, using: &random)).map { _ in String(Int.random(in: 0...5, using: &random)) }
            let b = (0..<Int.random(in: 0...6, using: &random)).map { _ in String(Int.random(in: 0...5, using: &random)) }
            if let d = diff(a, b), a.count - d.removed.count + d.inserted.count != b.count { wrong += 1 }
        }
        check(wrong == 0, "\(wrong) changes of random lists don't add up")

        let many = (0..<2_000).map(String.init)
        check(diff(many, Array(many.dropFirst(GridDiff.most + 1))) == nil, "too much at once")
        check(diff(many, many.map { $0 + "x" }) == nil, "another list")

        // where every tile that stays ends up
        let old = list("abcdefg"), new = list("xacdyfgz")
        if let d = diff(old, new) {
            for (i, item) in old.enumerated() {
                check(d.place(of: i) == new.firstIndex(of: item), "place of \(item)")
            }
        } else { check(false, "a change with places") }

        print(failed == 0 ? "Grid changes: ok" : "\(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
