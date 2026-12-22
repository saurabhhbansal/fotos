import Foundation

// Compile alongside App/Collections/SectionOrder.swift. Runs without a simulator.
@main
enum CheckCollections {
    static func main() {
        let known = ["a", "b", "c", "d", "e"]
        // first start: the default order
        expect(SectionOrder.all("", known: known) == known, "default order")
        // a section that an update brings goes after its neighbour, unknown names and doubles drop out
        expect(SectionOrder.all("e,x,b,b,a", known: known) == ["e", "b", "c", "d", "a"], "new sections")
        expect(SectionOrder.all("c,b", known: ["n", "b", "c"]) == ["c", "b", "n"], "new first section")
        // a move among the shown sections leaves the hidden ones where they are
        expect(SectionOrder.merge(["a", "b", "c", "d", "e"], shown: ["e", "a", "c"]) == ["e", "b", "a", "d", "c"], "merge")
        expect(SectionOrder.merge(known, shown: known.reversed()) == known.reversed(), "nothing hidden")
        expect(SectionOrder.merge(known, shown: []) == known, "nothing shown")
        // nothing is ever lost or doubled
        for _ in 0..<500 {
            let all = known.shuffled(), shown = Array(all.shuffled().prefix(Int.random(in: 0...5)))
            let out = SectionOrder.merge(all, shown: shown)
            expect(out.sorted() == known && out.filter(shown.contains) == shown, "random move")
        }
        print("Passed collections checks")
    }

    static func expect(_ ok: Bool, _ what: String, line: Int = #line) {
        guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
    }
}
