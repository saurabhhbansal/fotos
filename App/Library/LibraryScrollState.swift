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
