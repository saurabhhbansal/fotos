import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Position the date at the centre of the thumb, independent of the date label's height.
enum GridIndicator {
    static func center(height: CGFloat, top: CGFloat, bottom: CGFloat,
                       contentHeight: CGFloat, offset: CGFloat) -> CGFloat {
        let track = max(0, height - top - bottom)
        let range = max(1, contentHeight - height)
        let progress = min(1, max(0, offset / range))
        // UIKit supplies no public thumb frame. Approximate its minimum size on long grids.
        let thumb = min(track, max(36, track * height / max(1, contentHeight)))
        return top + thumb / 2 + progress * (track - thumb)
    }
}

/// The header changes on a small scroll. The tabs fold after a deliberate pull toward
/// older photos and stay folded until the grid settles back at the newest row.
struct LibraryScrollState: Equatable {
    private(set) var atEnd = true
    private(set) var showTabs = true
    private(set) var canScroll = false

    mutating func update(distance: CGFloat, travel: CGFloat, pull: CGFloat, height: CGFloat, dragging: Bool = false) {
        canScroll = travel > 16
        if !canScroll || distance < 2 {
            atEnd = true
            showTabs = true
        } else if distance > 16 {
            atEnd = false
            // Like Photos, the bar turns into the time scale while the finger is still moving,
            // as soon as the pull is clearly more than a nudge (about one row). Small adjustments
            // that add up, or a short grid reaching its top, settle at release instead.
            if pull >= 72 { showTabs = false; return }
            guard !dragging else { return }
            if distance >= min(travel - 1, height * 0.3) { showTabs = false }
        }
    }
}

/// The mosaic of a collection, in units of one tile: two rows with one large photo (at the left, then at the right) and small ones
/// beside it, then a row of small ones, and again. Worked out from the numbers alone, like the plain grid.
struct Mosaic {
    let cols: Int
    let count: Int
    /// items in the two rows with a large photo, and in one turn of three rows
    private var large: Int { 2 * (cols - 2) + 1 }
    private var turn: Int { large + cols }

    struct Place: Equatable { var col: Int, row: Int, span: Int }

    func place(_ i: Int) -> Place {
        let t = i / turn, r = i % turn, row = 3 * t
        // the last turn may be too short for a large photo: no holes
        if min(turn, count - t * turn) < large { return Place(col: r % cols, row: row + r / cols, span: 1) }
        if r >= large { return Place(col: r - large, row: row + 2, span: 1) }
        let left = t % 2 == 0, side = cols - 2
        if r == (left ? 0 : side) { return Place(col: left ? 0 : side, row: row, span: 2) }
        // the small ones in reading order: those beside the upper half first
        let k = left ? r - 1 : r < side ? r : r - 1
        return Place(col: k % side + (left ? 2 : 0), row: row + k / side, span: 1)
    }

    var rows: Int {
        let rest = count % turn
        return count / turn * 3 + (rest == 0 ? 0 : rest < large ? (rest + cols - 1) / cols : rest > large ? 3 : 2)
    }

    /// Every item that can reach into these rows
    func items(_ rows: ClosedRange<Int>) -> ClosedRange<Int>? {
        let lo = max(0, rows.lowerBound) / 3 * turn, hi = min(count - 1, (max(0, rows.upperBound) / 3 + 1) * turn - 1)
        return lo <= hi ? lo...hi : nil
    }
}
