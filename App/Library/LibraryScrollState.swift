import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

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
            // Let the date follow the grid under the finger, but settle the bar
            // at release. Reversing a held drag shouldn't flash the time scale.
            guard !dragging else { return }
            // About one row in one gesture, or several small adjustments adding up.
            // A short grid should still reveal the controls when it reaches the top.
            if pull >= 72 || distance >= min(travel - 1, height * 0.3) { showTabs = false }
        }
    }
}
