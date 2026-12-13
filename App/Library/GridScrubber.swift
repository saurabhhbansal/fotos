import UIKit

/// Month bubble next to the system scroll indicator, as in Photos. The indicator itself is the native one
/// (`showsVerticalScrollIndicator`): it can be grabbed, dragged and flicked – a flick throws the grid all the way
/// to the top or the newest row, which a hand-built thumb cannot reproduce. This view only shows the month and
/// year of the top row beside it while the grid moves fast or the indicator is held; it never takes touches.
/// Lives inside the scroll view and moves with it.
@MainActor
final class GridScrubber: UIView {
    weak var scrollView: UIScrollView?
    /// Text for the bubble (month and year of the top visible row)
    var label: (() -> String?)?
    /// The indicator was grabbed / let go (pause videos and offline loading meanwhile)
    var onDrag: ((Bool) -> Void)?

    private let bubble = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    private let text = UILabel()
    private let haptic = UISelectionFeedbackGenerator()
    private(set) var dragging = false
    private var hideWork: DispatchWorkItem?
    private var lastText = ""
    private var lastOffset: CGFloat = 0
    private var lastTime: CFTimeInterval = 0
    private var fastUntil: CFTimeInterval = 0

    private let bubbleHeight: CGFloat = 34

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        bubble.layer.cornerRadius = bubbleHeight / 2
        bubble.layer.cornerCurve = .continuous
        bubble.clipsToBounds = true
        bubble.alpha = 0
        text.font = .systemFont(ofSize: 15, weight: .semibold)
        text.textColor = .label
        bubble.contentView.addSubview(text)
        addSubview(bubble)
        isAccessibilityElement = false
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Only for long grids (several screens), like the system's own fast scrolling.
    private var useful: Bool {
        guard let sv = scrollView else { return false }
        let range = sv.contentSize.height + sv.adjustedContentInset.top + sv.adjustedContentInset.bottom - sv.bounds.height
        return range > sv.bounds.height * 3
    }

    // Use our visible range for positioning. UIKit may replace or animate its
    // private indicator view mid-scroll, causing the label to jump.
    /// On every scroll and layout: follow the visible area and show the bubble while the grid moves fast or the
    /// indicator is held.
    func update(scrolling: Bool) {
        guard let sv = scrollView else { return }
        frame = CGRect(x: 0, y: sv.contentOffset.y, width: sv.bounds.width, height: sv.bounds.height)
        sv.bringSubviewToFront(self)

        guard useful else { hide(now: true); return }
        let now = CACurrentMediaTime()
        if scrolling {
            let dt = now - lastTime
            if dt > 0 && dt < 0.2 && abs(sv.contentOffset.y - lastOffset) / CGFloat(dt) > 2200 {
                fastUntil = now + 0.22
            }
            lastOffset = sv.contentOffset.y; lastTime = now
        }
        // Native indicator tracking changes the offset without a content pan.
        let grabbed = scrolling && sv.isTracking && !sv.isDragging && !sv.isDecelerating
        if grabbed != dragging, scrolling {
            dragging = grabbed
            if grabbed { haptic.prepare() }
            onDrag?(grabbed)
        }
        guard scrolling, grabbed || now < fastUntil else { return }
        guard let value = label?(), !value.isEmpty else { hide(now: true); return }
        layoutBubble(value)
        show()
    }

    private func show() {
        hideWork?.cancel()
        if bubble.alpha < 1 { UIView.animate(withDuration: 0.12, delay: 0, options: .beginFromCurrentState) { self.bubble.alpha = 1 } }
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.dragging {
                self.dragging = false
                self.onDrag?(false)
            }
            self.hide(now: false)
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
    }

    private func hide(now: Bool) {
        hideWork?.cancel()
        lastText = ""
        guard bubble.alpha > 0 else { return }
        if now { bubble.alpha = 0 } else { UIView.animate(withDuration: 0.3) { self.bubble.alpha = 0 } }
    }

    private func layoutBubble(_ value: String) {
        guard let sv = scrollView else { return }
        if value != lastText {
            if !lastText.isEmpty && dragging { haptic.selectionChanged() }
            lastText = value; text.text = value
            text.textAlignment = .center
        }
        let width = min(max(0, bounds.width - 44), max(132, ceil(text.intrinsicContentSize.width) + 28))
        let top = max(sv.safeAreaInsets.top, sv.verticalScrollIndicatorInsets.top)
        let bottom = max(sv.safeAreaInsets.bottom, sv.verticalScrollIndicatorInsets.bottom)
        let travel = max(0, bounds.height - top - bottom - bubbleHeight)
        let range = max(1, sv.contentSize.height + sv.adjustedContentInset.top + sv.adjustedContentInset.bottom - bounds.height)
        let progress = min(1, max(0, (sv.contentOffset.y + sv.adjustedContentInset.top) / range))
        let x = sv.effectiveUserInterfaceLayoutDirection == .rightToLeft ? 20 : bounds.width - width - 20
        bubble.frame = CGRect(x: x, y: (top + progress * travel).rounded(), width: width, height: bubbleHeight)
        text.frame = bubble.bounds.insetBy(dx: 10, dy: 0)
    }
}
