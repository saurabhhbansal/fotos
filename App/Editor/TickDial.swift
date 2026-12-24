import SwiftUI
import UIKit

/// The ruler of Photos' editor. A real scroll view underneath, so it follows the finger 1:1, glides on after a flick
/// and stops softly at both ends. Ticks can be felt; 0 and the ends are firmer. Double tap goes back to the start value.
struct TickDial: UIViewRepresentable {
    @Binding var value: Double
    var scale = DialScale()
    var home: Double = 0
    var enabled = true
    /// Yellow at the start value, too: the light is on
    var lit = false
    var label = ""
    /// Before `text`: a trailing closure goes to the first closure parameter
    var onEditing: (Bool) -> Void = { _ in }
    /// Spoken value
    var text: (Double) -> String = { String(Int(($0 * 100).rounded())) }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> TickDialView {
        let v = TickDialView(scale)
        v.scroll.delegate = context.coordinator
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.reset))
        tap.numberOfTapsRequired = 2
        v.addGestureRecognizer(tap)
        v.isAccessibilityElement = true
        v.accessibilityTraits = .adjustable
        v.accessibilityIdentifier = "editor.dial"
        v.step = { [weak c = context.coordinator] in c?.step($0) }
        context.coordinator.view = v
        return v
    }
    func updateUIView(_ v: TickDialView, context: Context) {
        let c = context.coordinator
        c.parent = self
        if v.scale != scale { v.scale = scale }
        v.accessibilityLabel = label
        v.accessibilityValue = text(value)
        v.alpha = enabled || c.driving ? 1 : 0.45
        if !c.driving { v.show(value, home: home) }
        v.lit = lit
        v.paint(value, home: home)
    }
    static func dismantleUIView(_ v: TickDialView, coordinator: Coordinator) {
        // taken off the screen while still gliding: the gesture ends here
        if coordinator.driving { let end = coordinator.parent.onEditing; DispatchQueue.main.async { end(false) } }
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {
        var parent: TickDial
        weak var view: TickDialView?
        /// The finger (or its momentum) moves the ruler, not the app
        private(set) var driving = false
        private var last = 0.0
        init(_ p: TickDial) { parent = p; last = p.value }

        func scrollViewWillBeginDragging(_ s: UIScrollView) {
            last = parent.value; view?.gliding = nil
            if !driving { driving = true; parent.onEditing(true) }
        }
        func scrollViewDidScroll(_ s: UIScrollView) {
            guard driving, let view else { return }
            let v = view.scale.value(Double(s.contentOffset.x + s.contentInset.left))
            guard v != last else { return }
            switch view.scale.tick(from: last, to: v) {
            case .mark: Haptics.selection()
            case .stop: Haptics.rigid()
            case .none: break
            }
            last = v
            parent.value = v
            view.paint(v, home: parent.home)
        }
        func scrollViewWillEndDragging(_ s: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset t: UnsafeMutablePointer<CGPoint>) {
            guard let view else { return }
            t.pointee.x = CGFloat(view.scale.rest(Double(t.pointee.x + s.contentInset.left))) - s.contentInset.left
        }
        func scrollViewDidEndDragging(_ s: UIScrollView, willDecelerate: Bool) { if !willDecelerate { finish() } }
        func scrollViewDidEndDecelerating(_ s: UIScrollView) { finish() }
        func scrollViewDidEndScrollingAnimation(_ s: UIScrollView) { view?.gliding = nil }
        private func finish() {
            guard driving else { return }
            driving = false
            view?.show(last, home: parent.home)
            parent.onEditing(false)
        }

        @objc func reset() {
            guard parent.value != parent.home else { return }
            set(parent.home); Haptics.rigid()
        }
        func step(_ d: Double) { if let view { set(view.scale.clamp(((parent.value + d) * 100).rounded() / 100)) } }
        private func set(_ v: Double) {
            parent.onEditing(true); parent.value = v; last = v; parent.onEditing(false)
            view?.show(v, home: parent.home, animated: true)
        }
    }
}

final class TickDialView: UIView {
    var scale: DialScale { didSet { ruler.scale = scale; laid = .zero; setNeedsLayout() } }
    let scroll = UIScrollView()
    var step: (Double) -> Void = { _ in }
    var lit = false
    private let ruler: Ruler
    private let needle = UIView(), dot = UIView(), fade = CAGradientLayer()
    private var laid = CGSize.zero
    private var value = 0.0, home = 0.0
    /// Offset a running animation goes to
    var gliding: CGFloat?

    init(_ s: DialScale) {
        scale = s; ruler = Ruler(s)
        super.init(frame: .zero)
        scroll.showsHorizontalScrollIndicator = false; scroll.showsVerticalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true; scroll.decelerationRate = .fast
        scroll.contentInsetAdjustmentBehavior = .never; scroll.scrollsToTop = false
        ruler.addSubview(dot); scroll.addSubview(ruler); addSubview(scroll); addSubview(needle)
        dot.backgroundColor = UIColor(white: 0.6, alpha: 1); dot.layer.cornerRadius = 3
        needle.isUserInteractionEnabled = false; needle.layer.cornerRadius = 1
        fade.colors = [UIColor.clear, .black, .black, .clear].map(\.cgColor)
        fade.locations = [0, 0.12, 0.88, 1]
        fade.startPoint = CGPoint(x: 0, y: 0.5); fade.endPoint = CGPoint(x: 1, y: 0.5)
        layer.mask = fade
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard laid != bounds.size, bounds.width > 0 else { return }
        laid = bounds.size
        CATransaction.begin(); CATransaction.setDisableActions(true)
        fade.frame = bounds
        CATransaction.commit()
        scroll.frame = bounds
        let edge = Ruler.edge, length = CGFloat(scale.length)
        ruler.frame = CGRect(x: -edge, y: 0, width: length + 2 * edge, height: bounds.height)
        scroll.contentSize = CGSize(width: length, height: bounds.height)
        scroll.contentInset = UIEdgeInsets(top: 0, left: bounds.width / 2, bottom: 0, right: bounds.width / 2)
        needle.frame = CGRect(x: bounds.midX - 1, y: bounds.height - 6 - 27.4, width: 2, height: 27.4)
        show(value, home: home)
    }

    /// Puts the ruler on a value (not while the finger has it).
    func show(_ v: Double, home h: Double, animated: Bool = false) {
        value = v; home = h
        guard laid.width > 0 else { return }
        dot.frame = CGRect(x: Ruler.edge + CGFloat(scale.offset(h)) - 3, y: max(0, bounds.height - 34), width: 6, height: 6)
        let x = CGFloat(scale.offset(v)) - scroll.contentInset.left
        if let g = gliding, abs(g - x) < 0.3 { return }
        gliding = nil
        guard abs(scroll.contentOffset.x - x) > 0.3 else { return }
        if animated && window != nil { gliding = x }
        scroll.setContentOffset(CGPoint(x: x, y: 0), animated: gliding != nil)
    }
    /// White line at the start value, yellow once something is set
    func paint(_ v: Double, home h: Double) {
        value = v
        needle.backgroundColor = v == h && !lit ? .label : .systemYellow
        dot.isHidden = v == h
    }

    override func accessibilityIncrement() { step(scale.step) }
    override func accessibilityDecrement() { step(-scale.step) }

    /// All marks, drawn once
    private final class Ruler: UIView {
        static let edge: CGFloat = 4
        var scale: DialScale { didSet { setNeedsDisplay() } }
        init(_ s: DialScale) {
            scale = s
            super.init(frame: .zero)
            isOpaque = false; contentMode = .redraw; isUserInteractionEnabled = false
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        override func draw(_ rect: CGRect) {
            for i in scale.marks {
                let x = Self.edge + CGFloat(scale.offset(Double(i) * scale.step)), major = i % 10 == 0, h: CGFloat = 14
                UIColor.label.withAlphaComponent(major ? 0.75 : 0.42).setFill()
                UIBezierPath(roundedRect: CGRect(x: x - 1, y: bounds.height - 6 - h, width: 2, height: h), cornerRadius: 1).fill()
            }
        }
    }
}
