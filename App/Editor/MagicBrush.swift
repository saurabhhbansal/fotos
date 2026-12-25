#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// Clean Up: which thing a rough stroke means, and what in a photo is probably in the way.
/// No dependencies (scripts/check-ai.swift).
enum MagicBrush {
    /// How well a thing fits what was brushed; nil: it is not meant. Both as pictures of the same size, 0 = nothing there.
    /// A stroke may be rough: most of it on the thing is enough. A circle has to hold most of the thing.
    static func fit(stroke: [UInt8], thing: [UInt8], circled: Bool) -> Double? {
        guard stroke.count == thing.count, !stroke.isEmpty else { return nil }
        var a = 0, b = 0, both = 0
        for i in stroke.indices {
            let s = stroke[i] > 127, t = thing[i] > 127
            if s { a += 1 }; if t { b += 1 }; if s && t { both += 1 }
        }
        guard both > 0, Double(b) < 0.6 * Double(thing.count) else { return nil }     // not the photo itself
        let on = Double(both) / Double(a), covered = Double(both) / Double(b)
        // only a small part of something large was brushed: then that part is meant, not the whole
        guard circled ? covered >= 0.7 && on >= 0.15 : on >= 0.55 && covered >= 0.12 else { return nil }
        return on + covered
    }

    /// Up to `count` points along a line, evenly spread, none right at its ends (there a finger slips off).
    static func along(_ p: [CGPoint], count: Int) -> [CGPoint] {
        guard p.count > 2, count > 0 else { return p.isEmpty ? [] : [p[p.count / 2]] }
        let n = min(count, max(1, p.count - 2))
        return (0..<n).map { p[1 + Int((Double($0) + 0.5) / Double(n) * Double(p.count - 2))] }
    }

    /// People and things that are probably in the way: small, behind or at the edge of what the photo is about.
    /// Boxes in 0…1, y runs down; `area`: how much of the photo a thing really covers.
    static func distractions(people: [CGRect], things: [(box: CGRect, area: Double)]) -> (people: [Int], things: [Int]) {
        func size(_ r: CGRect) -> Double { Double(r.width * r.height) }
        func shared(_ a: CGRect, of b: CGRect) -> Double { let i = a.intersection(b); return i.isNull ? 0 : size(i) / max(size(b), 1e-9) }
        let main = people.indices.max { size(people[$0]) < size(people[$1]) }
        let largest = things.map(\.area).max() ?? 0
        var who: [Int] = []
        if let m = main {
            let star = people[m], tall = Double(star.height)
            if tall >= 0.25 {
                for i in people.indices where i != m {
                    let p = people[i], h = Double(p.height)
                    guard h < 0.6 * tall, shared(star, of: p) < 0.5 else { continue }
                    // a child stands on the same ground: only who is further back, cut off at the side or very small
                    let behind = p.maxY < star.maxY - 0.1 * star.height, cut = p.minX < 0.015 || p.maxX > 0.985
                    if behind || cut || h < 0.3 * tall { who.append(i) }
                }
            } else if largest > 0.05 {
                who = people.indices.filter { people[$0].height < 0.25 }         // the photo is about a thing
            } else if people.count > 2 {
                who = people.indices.filter { $0 != m && people[$0].height < 0.15 }
            }
        }
        let about = max(largest, main.map { people[$0].height >= 0.25 ? size(people[$0]) * 0.5 : 0 } ?? 0)
        let what = things.indices.filter { i in
            let t = things[i]
            return t.area > 0.0003 && t.area < 0.02 && t.area < 0.12 * about && !people.contains { shared($0, of: t.box) > 0.1 }
        }
        return (Array(who.sorted { size(people[$0]) > size(people[$1]) }.prefix(10)), Array(what.sorted { things[$0].area > things[$1].area }.prefix(5)))
    }
}

extension CleanStroke {
    /// Marks that lie apart are filled one by one: each gets a small part of the photo, and so a sharp filling.
    static func groups(_ strokes: [CleanStroke], in photo: CGSize) -> [[CleanStroke]] {
        var groups: [(box: CGRect, strokes: [CleanStroke])] = []
        for s in strokes {
            guard var b = box([s], in: photo) else { continue }
            var mine = [s]
            // one that touches two groups joins them
            while let i = groups.firstIndex(where: { near($0.box, b) }) { b = b.union(groups[i].box); mine = groups[i].strokes + mine; groups.remove(at: i) }
            groups.append((b, mine))
        }
        return groups.map(\.strokes)
    }
    private static func near(_ a: CGRect, _ b: CGRect) -> Bool {
        let d = 0.15 * min(max(a.width, a.height), max(b.width, b.height))
        return a.insetBy(dx: -d, dy: -d).intersects(b)
    }

    /// From a part of the photo (`part`: 0…1 of it) to the photo
    func out(of part: CGRect) -> CleanStroke {
        CleanStroke(points: points.map { CGPoint(x: part.minX + $0.x * part.width, y: part.minY + $0.y * part.height) }, width: width * Double(part.width), filled: filled)
    }
    /// … and into the part
    func into(_ part: CGRect) -> CleanStroke {
        CleanStroke(points: points.map { CGPoint(x: ($0.x - part.minX) / part.width, y: ($0.y - part.minY) / part.height) }, width: width / Double(part.width), filled: filled)
    }
}
