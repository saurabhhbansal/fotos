import SwiftUI

/// The zoom of the photo on screen, for whoever shares the finger with it (paging, closing, the info)
@MainActor enum ViewerZoom {
    /// Larger than the screen: swipes belong to the photo
    static var zoomed = false
    /// Zoom view of the photo on screen (the closing flight starts from its frame)
    static weak var current: ZoomArea?
    /// The photo is held: the finger's way belongs to it, not to paging or closing
    static var holding = false
    /// Size of the photo under a pinch that closes it (1 = none)
    static var pinch: CGFloat = 1
    /// From this size on it counts as zoomed
    static let slack: CGFloat = 1.01
}

/// Holding the photo, with the way the finger has gone since
enum ZoomHold { case began, moved(CGSize), ended }

/// A photo or video that can be pinched, moved and double tapped as in Photos. `picture` is laid out at the size it has when it
/// fits the screen. Works with a scroll view of UIKit's, which brings the momentum and the give at the edges.
struct PhotoZoom<Picture: View>: UIViewRepresentable {
    /// Width to height of what is loaded; the fit follows it
    let ratio: CGFloat
    /// Width of the original in pixels, once it is there: one can zoom in until they are seen one by one
    var pixels: CGFloat = 0
    /// The page on screen. A page that is left goes back to its fit.
    let active: Bool
    @Binding var scale: CGFloat
    let actions: ZoomArea.Actions
    @ViewBuilder let picture: () -> Picture

    func makeCoordinator() -> UIHostingController<Picture> {
        let host = UIHostingController(rootView: picture())
        host.view.backgroundColor = .clear
        host.safeAreaRegions = []
        return host
    }

    func makeUIView(context: Context) -> ZoomArea { ZoomArea(canvas: context.coordinator.view) }

    func updateUIView(_ area: ZoomArea, context: Context) {
        context.coordinator.rootView = picture()
        area.actions = actions
        area.scaled = { if scale != $0 { scale = $0 } }
        area.show(ratio: max(0.05, ratio), pixels: pixels)
        if active { ViewerZoom.current = area } else { area.reset() }
    }

    static func dismantleUIView(_ area: ZoomArea, coordinator: UIHostingController<Picture>) {
        if ViewerZoom.current === area {
            ViewerZoom.holding = false
            ViewerZoom.pinch = 1
            ViewerZoom.zoomed = false
            ViewerZoom.current = nil
        }
    }
}

final class ZoomArea: UIScrollView, UIScrollViewDelegate {
    struct Actions {
        var tap: () -> Void = {}
        /// Held for a quarter second. nil: nothing to hold
        var hold: ((ZoomHold) -> Void)?
        /// Pinched well below its fit
        var close: (() -> Void)?
    }
    var actions = Actions()
    /// Tells the size when it passes from fitted to zoomed or back, and when a zoom ends
    var scaled: (CGFloat) -> Void = { _ in }

    /// What is zoomed; at 1 it has the size of the fitted photo
    let canvas: UIView
    private var ratio: CGFloat = 1
    private var pixels: CGFloat = 0
    /// The size the photo was fitted into
    private var fitted: CGSize?
    private var atLimit = false
    private var holdStart = CGPoint.zero
    private let judge = HoldJudge()

    private var isZoomed: Bool { zoomScale > ViewerZoom.slack }

    init(canvas: UIView) {
        self.canvas = canvas
        super.init(frame: .zero)
        delegate = self
        judge.holds = { [weak self] in self?.actions.hold != nil && !ViewerZoom.zoomed }
        addSubview(canvas)
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        isScrollEnabled = false      // fitted, every swipe belongs to the viewer: turning the page, closing, the info

        let twice = UITapGestureRecognizer(target: self, action: #selector(tappedTwice))
        twice.numberOfTapsRequired = 2
        let once = UITapGestureRecognizer(target: self, action: #selector(tapped))
        once.require(toFail: twice)
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held))
        hold.minimumPressDuration = 0.25      // swipes and taps don't start anything
        hold.delegate = judge
        [twice, once, hold].forEach(addGestureRecognizer)
        pinchGestureRecognizer?.addTarget(self, action: #selector(pinched))
    }
    required init?(coder: NSCoder) { nil }

    // MARK: Fit

    /// A new ratio (the preview arrived and corrects the catalog's) fits anew; what is only rounded differently from one
    /// picture to the next must not take away somebody's zoom.
    func show(ratio new: CGFloat, pixels: CGFloat) {
        if abs(new - ratio) > new * 0.01 { ratio = new; fit() }
        if pixels != self.pixels { self.pixels = pixels; limit() }
    }

    /// Back to the fitted photo
    func reset() {
        if isZoomed { setZoomScale(1, animated: false) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if fitted != bounds.size { fit() }        // first layout, turned, another window
    }

    private func fit() {
        let room = bounds.size
        guard room.width > 0, room.height > 0 else { return }
        fitted = room
        zoomScale = 1
        let width = min(room.width, room.height * ratio)
        contentSize = CGSize(width: width, height: width / ratio)
        canvas.frame = CGRect(origin: .zero, size: contentSize)
        isScrollEnabled = false
        limit()
        centre()
        // insets alone do not move the content: start centred (else it sat at the top until the first scroll)
        contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
    }

    /// Zoom at which the fitted photo fills the whole area (> 1 for panoramas and for landscape photos in portrait)
    private var filling: CGFloat {
        let photo = canvas.bounds.size
        return photo.width > 0 && photo.height > 0 ? max(bounds.width / photo.width, bounds.height / photo.height) : 1
    }

    /// Five times, more for a large original (until one of its pixels is one of the screen's) and for a panorama (twice of
    /// what fills the screen), but never more than twenty.
    private func limit() {
        guard canvas.bounds.width > 0 else { return }
        let sharp = pixels / canvas.bounds.width / max(1, traitCollection.displayScale)
        maximumZoomScale = min([5, sharp, 2 * filling].max()!, 20)
    }

    /// Whatever the photo leaves free lies evenly on both sides.
    private func centre() {
        let across = max(0, bounds.width - contentSize.width) / 2, down = max(0, bounds.height - contentSize.height) / 2
        contentInset = UIEdgeInsets(top: down, left: across, bottom: down, right: across)
    }

    // MARK: Zooming

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centre()
        // SwiftUI hears of it only when that changes something: it would draw the page anew with every step
        if isScrollEnabled != isZoomed { isScrollEnabled = isZoomed; scaled(zoomScale) }
        ViewerZoom.zoomed = isZoomed
        // the end of the zoom, once per pinch
        if zoomScale > maximumZoomScale, !atLimit { atLimit = true; Haptics.soft() }
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        atLimit = false
        ViewerZoom.zoomed = isZoomed
        scaled(scale)
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        // the scroll view may have started its bounce back by the time the pinch ends: keep the last size
        if g.state == .changed { ViewerZoom.pinch = min(1, zoomScale) }
        guard g.state == .ended || g.state == .cancelled || g.state == .failed else { return }
        if g.state == .ended, ViewerZoom.pinch < 0.82 { actions.close?() }
        ViewerZoom.pinch = 1
    }

    // MARK: Taps and holding

    @objc private func tapped() { actions.tap() }

    /// In on the spot that was tapped, or all the way out. A panorama at least until it fills the screen's height.
    @objc private func tappedTwice(_ g: UITapGestureRecognizer) {
        guard !isZoomed else { return setZoomScale(1, animated: true) }
        let spot = g.location(in: canvas), factor = min(max(3, filling), maximumZoomScale)
        let part = CGRect(origin: spot, size: .zero).insetBy(dx: -bounds.width / factor / 2, dy: -bounds.height / factor / 2)
        zoom(to: part, animated: true)
    }

    @objc private func held(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: nil)
        switch g.state {
        case .began: holdStart = p; ViewerZoom.holding = true; actions.hold?(.began)
        case .changed: actions.hold?(.moved(CGSize(width: p.x - holdStart.x, height: p.y - holdStart.y)))
        case .ended, .cancelled, .failed: ViewerZoom.holding = false; actions.hold?(.ended)
        default: break
        }
    }

    /// For the holding alone (the scroll view decides about its own gestures)
    private final class HoldJudge: NSObject, UIGestureRecognizerDelegate {
        var holds: () -> Bool = { false }
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { holds() }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
