import UIKit

/// Month bubble next to the system scroll indicator, as in Photos. The indicator itself is the native one
/// (`showsVerticalScrollIndicator`): it can be grabbed, dragged and flicked – a flick throws the grid all the way
/// to the top or the newest row, which a hand-built thumb cannot reproduce. This view only shows the month and
/// year of the top row beside it while the grid moves fast or the indicator is held; it never takes touches.
/// Lives inside the scroll view, over the part of it that is visible.
final class MonthBubble: UIView {
    /// What it says now: month and year of the top visible row
    var text: () -> String? = { nil }
    /// The indicator was grabbed (true) or let go
    var held: (Bool) -> Void = { _ in }

    private unowned let grid: UIScrollView
    private let glass = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    private let label = UILabel()
    private static let height: CGFloat = 34

    private var grabbed = false
    /// The last scroll event, to tell the speed
    private var last: (y: CGFloat, at: CFTimeInterval) = (0, 0)
    private var fastUntil: CFTimeInterval = 0

    init(on grid: UIScrollView) {
        self.grid = grid
        super.init(frame: grid.bounds)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        label.textAlignment = .center
        label.font = .systemFont(ofSize: 15, weight: .semibold)
        glass.contentView.addSubview(label)
        glass.layer.cornerRadius = Self.height / 2
        glass.layer.cornerCurve = .continuous
        glass.clipsToBounds = true
        glass.alpha = 0
        addSubview(glass)
        grid.addSubview(self)
    }
    required init?(coder: NSCoder) { nil }

    /// Stays over the visible part, and goes where the grid is too short for it.
    func follow() {
        frame = grid.bounds
        grid.bringSubviewToFront(self)
        if !long { leave(slowly: false) }
    }

    /// Several screens, as with the system's own fast scrolling
    private var long: Bool {
        let inset = grid.adjustedContentInset, content = inset.top + grid.contentSize.height + inset.bottom
        return content > 4 * grid.bounds.height
    }

    func scrolled() {
        follow()
        guard long else { return }
        let now = CACurrentMediaTime(), y = grid.contentOffset.y, passed = now - last.at
        if passed > 0, passed < 0.2, abs(y - last.y) / passed > 2200 { fastUntil = now + 0.22 }
        last = (y, now)
        // Native indicator tracking changes the offset without a content pan.
        grab(grid.isTracking && !grid.isDragging && !grid.isDecelerating)
        guard grabbed || now < fastUntil else { return }
        if let month = text(), !month.isEmpty { say(month) } else { leave(slowly: false) }
    }

    private func grab(_ now: Bool) {
        guard now != grabbed else { return }
        grabbed = now
        if now { Haptics.light() }      // the indicator is in hand
        held(now)
    }

    private func say(_ month: String) {
        if month != label.text {
            if grabbed, label.text != nil { Haptics.selection() }
            label.text = month
        }
        place()
        if glass.alpha < 1 {
            UIView.animate(withDuration: 0.12, delay: 0, options: .beginFromCurrentState) { [glass] in glass.alpha = 1 }
        }
        // half a second without a scroll: it stands still
        NSObject.cancelPreviousPerformRequests(withTarget: self)
        perform(#selector(stoodStill), with: nil, afterDelay: 0.5, inModes: [.common])
    }

    @objc private func stoodStill() {
        grab(false)
        leave(slowly: true)
    }

    private func leave(slowly: Bool) {
        NSObject.cancelPreviousPerformRequests(withTarget: self)
        label.text = nil
        UIView.animate(withDuration: slowly ? 0.3 : 0) { [glass] in glass.alpha = 0 }
    }

    /// Beside the indicator, wherever that is. Worked out from our own numbers: UIKit may replace or animate its private
    /// indicator view while scrolling, and the bubble would jump.
    private func place() {
        let track = grid.verticalScrollIndicatorInsets, inset = grid.adjustedContentInset
        let middle = GridIndicator.center(height: bounds.height, top: track.top, bottom: track.bottom,
                                          contentHeight: grid.contentSize.height + inset.top + inset.bottom,
                                          offset: grid.contentOffset.y + inset.top)
        let room = max(0, bounds.width - track.right - 44), width = min(room, max(132, label.intrinsicContentSize.width.rounded(.up) + 28))
        let mirrored = grid.effectiveUserInterfaceLayoutDirection == .rightToLeft
        glass.frame = CGRect(x: mirrored ? 20 : bounds.width - track.right - width - 20, y: (middle - Self.height / 2).rounded(),
                             width: width, height: Self.height)
        label.frame = glass.bounds.insetBy(dx: 10, dy: 0)
    }
}
