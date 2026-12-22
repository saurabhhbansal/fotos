import Foundation

/// The order of the sections on the Collections page. Pure logic, checked on Linux (scripts/check-collections.swift).
enum SectionOrder {
    /// The saved order. A section added in an update goes after its neighbour in the default order, not to the end;
    /// names this version does not know (and doubles) are left out.
    static func all(_ raw: String, known: [String]) -> [String] {
        var out: [String] = []
        for s in raw.split(separator: ",").map(String.init) where known.contains(s) && !out.contains(s) { out.append(s) }
        for (i, s) in known.enumerated() where !out.contains(s) {
            if i > 0, let j = out.firstIndex(of: known[i - 1]) { out.insert(s, at: j + 1) } else { out.append(s) }
        }
        return out
    }

    /// The page shows some of the sections (those with something in them, those switched on). After a move among the
    /// ones shown, the others keep their places in the saved order.
    static func merge(_ all: [String], shown: [String]) -> [String] {
        let moved = Set(shown)
        var next = shown.makeIterator()
        return all.map { moved.contains($0) ? (next.next() ?? $0) : $0 }
    }
}
