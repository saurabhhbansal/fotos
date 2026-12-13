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
    private var restingIndicatorWidth: CGFloat?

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

    /// The system's vertical indicator (a subview of the scroll view; read only for its frame).
    private var indicator: UIView? {
        guard let sv = scrollView else { return nil }
        return sv.subviews.last { v in
            v !== self && v.frame.height > v.frame.width * 2 && v.frame.width < 20
                && String(describing: type(of: v)).contains("ScrollIndicator")
        }
    }

    /// On every scroll and layout: follow the visible area and show the bubble while the grid moves fast or the
    /// indicator is held.
    func update(scrolling: Bool) {
        guard let sv = scrollView else { return }
        frame = CGRect(x: 0, y: sv.contentOffset.y, width: sv.bounds.width, height: sv.bounds.height)
        sv.bringSubviewToFront(self)

        let now = CACurrentMediaTime()
        let dt = now - lastTime
        let speed = dt > 0 && dt < 0.2 ? abs(sv.contentOffset.y - lastOffset) / CGFloat(dt) : 0
        lastOffset = sv.contentOffset.y; lastTime = now

        // The system indicator widens while it is held.
        let ind = indicator
        if let ind, !held(ind) { restingIndicatorWidth = min(restingIndicatorWidth ?? ind.frame.width, ind.frame.width) }
        let grabbed = ind.map(held) ?? false
        if grabbed != dragging {
            dragging = grabbed
            if grabbed { haptic.prepare() }
            onDrag?(grabbed)
        }

        guard useful else { hide(now: true); return }
        let fast = scrolling && speed > 1600
        if grabbed || fast || (bubble.alpha > 0 && scrolling) {
            layoutBubble(beside: ind)
            show()
        }
    }

    private func held(_ ind: UIView) -> Bool {
        guard let rest = restingIndicatorWidth else { return false }
        return ind.frame.width > rest + 1.5
    }

    private func show() {
        hideWork?.cancel()
        if bubble.alpha < 1, !(label?() ?? "").isEmpty { UIView.animate(withDuration: 0.15) { self.bubble.alpha = 1 } }
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.dragging || (self.scrollView?.isDecelerating ?? false) { self.show(); return }
            self.hide(now: false)
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: w)
    }

    private func hide(now: Bool) {
        hideWork?.cancel()
        lastText = ""
        guard bubble.alpha > 0 else { return }
        if now { bubble.alpha = 0 } else { UIView.animate(withDuration: 0.3) { self.bubble.alpha = 0 } }
    }

    private func layoutBubble(beside ind: UIView?) {
        guard let sv = scrollView else { return }
        let s = label?() ?? ""
        if s != lastText { if !lastText.isEmpty && !s.isEmpty && dragging { haptic.selectionChanged() }; lastText = s; text.text = s }
        text.sizeToFit()
        let size = CGSize(width: text.bounds.width + 28, height: bubbleHeight)
        text.frame = CGRect(x: 14, y: (size.height - text.bounds.height) / 2, width: text.bounds.width, height: text.bounds.height)
        // beside the system indicator; without one, where it would be for this scroll position
        let midY: CGFloat
        let rightEdge: CGFloat
        if let ind {
            midY = ind.frame.midY - sv.contentOffset.y
            rightEdge = ind.frame.minX
        } else {
            let top = sv.verticalScrollIndicatorInsets.top, bottom = sv.verticalScrollIndicatorInsets.bottom
            let range = max(1, sv.contentSize.height + sv.adjustedContentInset.top + sv.adjustedContentInset.bottom - sv.bounds.height)
            let p = min(1, max(0, (sv.contentOffset.y + sv.adjustedContentInset.top) / range))
            midY = top + p * max(0, sv.bounds.height - top - bottom)
            rightEdge = sv.bounds.width - 6
        }
        let y = min(max(midY - size.height / 2, sv.verticalScrollIndicatorInsets.top),
                    sv.bounds.height - sv.verticalScrollIndicatorInsets.bottom - size.height)
        bubble.frame = CGRect(x: rightEdge - 12 - size.width, y: y, width: size.width, height: size.height)
    }
}
