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
