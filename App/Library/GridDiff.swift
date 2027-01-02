/// What changed between two states of a grid, small enough to show as photos going and coming: the tiles that stay slide to
/// their new places. Everything else (another filter or order, a month arriving at once) is simply shown anew.
struct GridDiff: Equatable {
    /// Places in the old list of what is gone
    let removed: [Int]
    /// Places in the new list of what is new
    let inserted: [Int]

    /// More than this at once is no change anybody could follow
    static let most = 500

    /// nil: nothing changed, too much did, or what stayed is in another order.
    static func between<Element, ID: Hashable>(_ old: [Element], _ new: [Element], id: (Element) -> ID) -> GridDiff? {
        // Most changes are at one place: only what lies between the equal start and end needs looking at
        var start = 0
        while start < old.count, start < new.count, id(old[start]) == id(new[start]) { start += 1 }
        var end = 0
        while end < old.count - start, end < new.count - start, id(old[old.count - 1 - end]) == id(new[new.count - 1 - end]) { end += 1 }
        let before = start..<(old.count - end), after = start..<(new.count - end)
        guard !before.isEmpty || !after.isEmpty, abs(before.count - after.count) <= most else { return nil }

        let was = Set(before.map { id(old[$0]) }), now = Set(after.map { id(new[$0]) })
        let removed = before.filter { !now.contains(id(old[$0])) }, inserted = after.filter { !was.contains(id(new[$0])) }
        guard removed.count + inserted.count <= most else { return nil }
        // one id twice in a list (a photo in two months while only one was reloaded): the numbers don't add up, and a grid
        // told to change by them would crash
        guard old.count - removed.count + inserted.count == new.count else { return nil }
        // what stays must keep its order, or this is a list sorted anew
        var kept = after.filter { was.contains(id(new[$0])) }.makeIterator()
        for i in before where now.contains(id(old[i])) {
            guard let j = kept.next(), id(old[i]) == id(new[j]) else { return nil }
        }
        return GridDiff(removed: removed, inserted: inserted)
    }

    /// Where the tile at `index` of the old list is in the new one. nil: it is gone.
    func place(of index: Int) -> Int? {
        var i = index
        for r in removed {
            if r == index { return nil }
            if r > index { break }
            i -= 1
        }
        for n in inserted {
            if n > i { break }
            i += 1
        }
        return i
    }
}
