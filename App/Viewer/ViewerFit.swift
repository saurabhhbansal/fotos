import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Slider input is measured in window coordinates. The track expands under
/// the finger, so only horizontal deltas after touch-down advance the movie.
struct PlaybackInput {
    private let startY: CGFloat
    private let scale: CGFloat
    private var previousX: CGFloat
    private(set) var fraction: CGFloat
    private(set) var speed: CGFloat = 1

    init(touch: CGPoint, track: CGRect, reversed: Bool) {
        previousX = touch.x
        startY = touch.y
        let width = max(track.width, 1)
        scale = (reversed ? -1 : 1) / width
        let position = (touch.x - track.minX) / width
        fraction = min(1, max(0, reversed ? 1 - position : position))
    }

    mutating func move(to point: CGPoint) {
        switch abs(point.y - startY) {
        case ..<44: speed = 1
        case ..<88: speed = 0.5
        case ..<132: speed = 0.25
        default: speed = 0.1
        }
        fraction = min(1, max(0, fraction + (point.x - previousX) * scale * speed))
        previousX = point.x
    }

    /// Only an actual increase unmutes. A decrease above zero preserves a manual mute.
    static func muted(after volume: Float, from previous: Float, wasMuted: Bool) -> Bool {
        if volume == 0 { return true }
        return volume > previous ? false : wasMuted
    }
}

/// Render transform about the screen centre, leaving UIKit zoom and paging at full size.
struct PageFit: Equatable {
    var scale: CGFloat = 1
    var offset: CGSize = .zero
}

/// Use the same resting frame for the loaded media, the flight to/from the grid and the info transition.
struct ViewerFit {
    let screen: CGSize
    let top: CGFloat
    let bottom: CGFloat
    /// Ordinary portrait clips play beneath the scrubber in Photos. Only fit a clip
    /// between all the controls if it would extend into the bottom action buttons.
    var videoToolbarInset: CGFloat? = nil

    func transform(ratio: CGFloat) -> PageFit {
        let height = min(screen.height, screen.width / ratio)
        let margin = (screen.height - height) / 2
        if let videoToolbarInset, margin >= videoToolbarInset { return PageFit() }
        // Leave an ordinary photo exactly where it is if it already clears both bars.
        guard height > 0, bottom - top > 16, margin < top || margin < screen.height - bottom else { return PageFit() }
        let scale = min(1, (bottom - top - 16) / height)  // 8 pt clear of each bar
        return PageFit(scale: scale, offset: CGSize(width: 0, height: (top + bottom - screen.height) / 2))
    }

    func frame(ratio: CGFloat) -> CGRect {
        let fit = transform(ratio: ratio)
        let height = min(screen.height, screen.width / ratio) * fit.scale
        return CGRect(x: (screen.width - height * ratio) / 2, y: (screen.height - height) / 2 + fit.offset.height,
                      width: height * ratio, height: height)
    }
}
