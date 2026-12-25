import SwiftUI
import UIKit.UIGestureRecognizerSubclass

// The swipe back from the left edge is the system's. Now and then iOS loses one: it drops a swipe that begins while the
// main thread is busy for 200 ms, and with the zoom it can follow the finger to the end without closing the page (seen once in
// 60 swipes). So the page watches along; when a clear swipe is over and the page is still there, it closes.

extension View {
    /// For a page of a navigation stack
    func surelySwipesBack() -> some View { modifier(BackSwipe()) }
}

private struct BackSwipe: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    func body(content: Content) -> some View { content.background { BackSwipeWatcher { dismiss() } } }
}

private struct BackSwipeWatcher: UIViewRepresentable {
    let close: () -> Void
    func makeUIView(context: Context) -> Watcher { Watcher() }
    func updateUIView(_ v: Watcher, context: Context) { v.close = close }

    final class Watcher: UIView {
        var close: (() -> Void)?
        private let swipe = EdgeSwipeObserver(target: nil, action: nil)
        private weak var page: UIViewController?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            isUserInteractionEnabled = false
            // the page: the controller that lies in the navigation controller itself
            var r: UIResponder? = self
            while let x = r {
                if let c = x as? UIViewController, c.parent is UINavigationController { page = c; break }
                r = x.next
            }
            guard let page, swipe.view !== page.view else { return }
            page.view.addGestureRecognizer(swipe)
            swipe.done = { [weak self] in self?.look(in: 0.8) }
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.environment["HR_DEAF_SWIPE"] == "1" { deafen(page) }
            #endif
        }

        private func onTop(_ page: UIViewController) -> UINavigationController? {
            guard let nav = page.navigationController, nav.topViewController === page, nav.viewControllers.count > 1,
                  page.viewIfLoaded?.window != nil, page.presentedViewController == nil, !page.navigationItem.hidesBackButton else { return nil }
            return nav
        }

        /// iOS gets its time; the page may be on its way out already.
        private func look(in seconds: Double, again: Bool = true) {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
                guard let self, let page = self.page, let nav = self.onTop(page), !self.swipe.touching else { return }
                if nav.transitionCoordinator != nil {
                    if again { self.look(in: 1, again: false) }
                    return
                }
                Log.note("swipe back: iOS left the page open, closed by the app")
                self.close?()
            }
        }

        #if DEBUG && targetEnvironment(simulator)
        /// For the test: iOS loses every swipe.
        private func deafen(_ page: UIViewController) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak page] in
                var v = page?.viewIfLoaded
                while let x = v {
                    for g in x.gestureRecognizers ?? [] where "\(type(of: g))".contains("ParallaxTransitionPan") { g.isEnabled = false }
                    v = x.superview
                }
            }
        }
        #endif
    }
}

/// Sees a finger that goes from the left edge over more than half of the page. Never recognises anything, so it is in nobody's way.
private final class EdgeSwipeObserver: UIGestureRecognizer {
    var done: (() -> Void)?
    private(set) var touching = false
    private var start: CGPoint?
    private var last: (at: CGPoint, time: TimeInterval) = (.zero, 0)
    private var speed: CGFloat = 0

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        touching = true
        guard start == nil, touches.count == 1, let t = touches.first, let w = view?.window else { start = nil; state = .failed; return }
        let p = t.location(in: w), left = view?.convert(CGPoint.zero, to: w).x ?? 0
        guard p.x - left < 30 else { state = .failed; return }
        start = p; last = (p, t.timestamp); speed = 0
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let t = touches.first, let w = view?.window, t.timestamp > last.time else { return }
        let p = t.location(in: w)
        speed = (p.x - last.at.x) / CGFloat(t.timestamp - last.time)
        last = (p, t.timestamp)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if let start, let t = touches.first, let w = view?.window {
            let p = t.location(in: w), dx = p.x - start.x, dy = abs(p.y - start.y)
            // taken back (moving left at the end) or mostly up and down: not meant as a swipe back
            if dx > (view?.bounds.width ?? w.bounds.width) * 0.5, dx > dy * 1.5, speed > -50 { done?() }
        }
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }

    override func reset() { super.reset(); start = nil; touching = false }

    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
}
