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
            // Like Photos, the bar turns into the time scale while the finger is still moving,
            // as soon as the pull is clearly more than a nudge (about one row). Small adjustments
            // that add up, or a short grid reaching its top, settle at release instead.
            if pull >= 72 { showTabs = false; return }
            guard !dragging else { return }
            if distance >= min(travel - 1, height * 0.3) { showTabs = false }
        }
    }
}
