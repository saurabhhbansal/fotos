import SwiftUI
import UIKit

/// Ist das gerade gezeigte Foto gezoomt? (setzt `ZoomScroll`) – dann gehört Wischen dem Foto, nicht dem Schließen.
@MainActor enum ViewerZoom {
    static var zoomed = false
    /// Zoom view of the photo on screen (the closing flight starts from its frame)
    static weak var current: ZoomScrollView?
    /// The photo is held: the finger's way belongs to it, not to paging or closing
    static var holding = false
    /// Size of the photo under a pinch that closes it (1 = none)
    static var pinch: CGFloat = 1
}

/// Holding the photo, with the way the finger has gone since
enum ZoomHold { case began, moved(CGSize), ended }

/// Zoom für die Einzelansicht wie in Apple Fotos (GitHub #52). Bewusst UIKit: nur eine `UIScrollView` zoomt am
/// Fingerpunkt, schiebt mit Schwung und federt am Rand zurück; SwiftUIs `MagnifyGesture` fühlte sich nicht so an
/// und wurde vom Zoom-Übergang als „Schließen“ gedeutet.
///
/// - Inhalt hat die Größe des eingepassten Fotos und liegt mittig, solange er kleiner als die Fläche ist.
///   The fit follows `ratio` (the loaded picture's real aspect ratio), so nothing is squished – also after rotating.
/// - Ungezoomt ist das Schieben aus: seitlich blättert die TabView, nach unten schließt der Zoom-Übergang.
/// - Gezoomt schiebt man in jede Richtung; am Rand übernimmt das Blättern.
/// - Doppeltippen zoomt 3× an die getippte Stelle, nochmal → ganz heraus. Einmal tippen: Leisten ein/aus.
struct ZoomScroll<Content: View>: UIViewRepresentable {
    /// Seitenverhältnis des Fotos (Breite / Höhe)
    let ratio: CGFloat
    /// Pixelbreite des geladenen Originals (0 = unbekannt): erlaubt Zoom bis zur echten Pixelgröße
    var pixelWidth: CGFloat = 0
    @Binding var scale: CGFloat
    /// The photo is held (Live Photo plays, a spatial scene follows the finger): begins after a quarter second, so
    /// swipes and taps don't start anything
    var onHold: ((ZoomHold) -> Void)? = nil
    /// Pinched together below its fitted size: back to the grid, like Photos
    var onPinchClose: (() -> Void)? = nil
    /// gerade gezeigte Seite – beim Weiterblättern springt der Zoom zurück (wie in Fotos)
    var active = true
    let onTap: () -> Void
    @ViewBuilder let content: () -> Content

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ZoomScrollView {
        let v = ZoomScrollView()
        let host = UIHostingController(rootView: content())
        host.view.backgroundColor = .clear
        host.safeAreaRegions = []
        v.addSubview(host.view)
        v.zoomView = host.view
        context.coordinator.host = host
        v.ratio = max(0.05, ratio)
        v.pixelWidth = pixelWidth
        v.delegate = context.coordinator

        let double = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        double.numberOfTapsRequired = 2
        v.addGestureRecognizer(double)
        let single = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.singleTap(_:)))
        single.require(toFail: double)
        v.addGestureRecognizer(single)
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.25
        hold.delegate = context.coordinator
        v.addGestureRecognizer(hold)
        v.pinchGestureRecognizer?.addTarget(context.coordinator, action: #selector(Coordinator.pinched(_:)))
        if active { ViewerZoom.current = v }
        return v
    }

    func updateUIView(_ v: ZoomScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.host?.rootView = content()
        let r = max(0.05, ratio)
        // a new ratio (the preview arrived and corrects the catalog's) refits; rounding differences between
        // preview and original (< 1 %) must not reset a zoom in progress
        if abs(v.ratio - r) > r * 0.01 { v.ratio = r; v.relayout() }
        if v.pixelWidth != pixelWidth { v.pixelWidth = pixelWidth; v.updateMaxZoom() }
        if active { ViewerZoom.current = v }
        else if v.zoomScale > 1.01 { v.setZoomScale(1, animated: false) }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var parent: ZoomScroll
        var host: UIHostingController<Content>?
        private var atLimit = false
        init(_ p: ZoomScroll) { parent = p }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { (scrollView as? ZoomScrollView)?.zoomView }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard let v = scrollView as? ZoomScrollView else { return }
            v.center()
            v.isScrollEnabled = v.zoomScale > 1.01
            ViewerZoom.zoomed = v.zoomScale > 1.01
            // the end of the zoom, once per pinch
            if v.zoomScale > v.maximumZoomScale, !atLimit { atLimit = true; Haptics.soft() }
            // SwiftUI nur beim Überschreiten der Schwelle informieren (sonst bei jedem Zoomschritt neu zeichnen)
            let s = v.zoomScale
            if (s > 1.01) != (parent.scale > 1.01) { parent.scale = s }
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            atLimit = false
            parent.scale = scale
            ViewerZoom.zoomed = scale > 1.01
        }

        private var holdStart = CGPoint.zero
        @objc func hold(_ g: UILongPressGestureRecognizer) {
            let p = g.location(in: nil)
            switch g.state {
            case .began: holdStart = p; ViewerZoom.holding = true; parent.onHold?(.began)
            case .changed: parent.onHold?(.moved(CGSize(width: p.x - holdStart.x, height: p.y - holdStart.y)))
            case .ended, .cancelled, .failed: ViewerZoom.holding = false; parent.onHold?(.ended)
            default: break
            }
        }
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            !(g is UILongPressGestureRecognizer) || (parent.onHold != nil && !ViewerZoom.zoomed)
        }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool { true }

        @objc func pinched(_ g: UIPinchGestureRecognizer) {
            guard let v = g.view as? ZoomScrollView else { return }
            // the scroll view may have started its bounce back by the time the pinch ends: keep the last size
            if g.state == .changed { ViewerZoom.pinch = min(1, v.zoomScale) }
            guard g.state == .ended || g.state == .cancelled else { return }
            if g.state == .ended, ViewerZoom.pinch < 0.82, let close = parent.onPinchClose { close() }
            ViewerZoom.pinch = 1
        }

        @objc func singleTap(_ g: UITapGestureRecognizer) { parent.onTap() }

        @objc func doubleTap(_ g: UITapGestureRecognizer) {
            guard let v = g.view as? ZoomScrollView, let z = v.zoomView else { return }
            if v.zoomScale > 1.01 {
                v.setZoomScale(1, animated: true)
            } else {
                // Rechteck um den Tippunkt mit einem Drittel der Fläche → 3× genau dort
                // (a panorama at least until it fills the screen's height)
                let p = g.location(in: z)
                let target = min(max(3, v.fillScale), v.maximumZoomScale)
                let w = v.bounds.width / target, h = v.bounds.height / target
                v.zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
            }
        }
    }
}

final class ZoomScrollView: UIScrollView {
    var zoomView: UIView?
    var ratio: CGFloat = 1
    var pixelWidth: CGFloat = 0
    private var laidOutSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        minimumZoomScale = 1
        maximumZoomScale = 6
        bouncesZoom = true
        decelerationRate = .fast
        contentInsetAdjustmentBehavior = .never
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        isScrollEnabled = false          // ungezoomt: Blättern und Wischen zum Schließen gehören dem Viewer
        clipsToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        // nur bei neuer Größe (Drehen, erstes Anordnen) neu einpassen – nicht bei jedem Schiebe-/Zoomschritt
        if bounds.size != laidOutSize, bounds.width > 0, bounds.height > 0 { relayout() }
    }

    /// Foto in die Fläche einpassen (= Zoom 1), mittig.
    func relayout() {
        guard let z = zoomView, bounds.width > 0, bounds.height > 0 else { return }
        laidOutSize = bounds.size
        zoomScale = 1
        let fit: CGSize = bounds.width / bounds.height > ratio
            ? CGSize(width: bounds.height * ratio, height: bounds.height)
            : CGSize(width: bounds.width, height: bounds.width / ratio)
        z.frame = CGRect(origin: .zero, size: fit)
        contentSize = fit
        isScrollEnabled = false
        updateMaxZoom()
        center()
        // insets alone do not move the content: start centred (else it sat at the top until the first scroll)
        contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
    }

    /// Zoom at which the fitted photo fills the whole area (> 1 for panoramas and for landscape photos in portrait)
    var fillScale: CGFloat {
        guard let z = zoomView, z.bounds.width > 0, z.bounds.height > 0 else { return 1 }
        return max(bounds.width / z.bounds.width, bounds.height / z.bounds.height)
    }

    /// Mindestens 5×, bei großen Originalen bis zur echten Pixelgröße (höchstens 20×); panoramas at least to
    /// twice the zoom that fills the screen.
    func updateMaxZoom() {
        guard let z = zoomView, z.bounds.width > 0 else { return }
        let real = pixelWidth / (z.bounds.width * max(1, traitCollection.displayScale))
        maximumZoomScale = min(20, max(5, real, fillScale * 2))
    }

    /// Solange das Foto kleiner als die Fläche ist, liegt es in der Mitte.
    func center() {
        let dx = max(0, (bounds.width - contentSize.width) / 2)
        let dy = max(0, (bounds.height - contentSize.height) / 2)
        contentInset = UIEdgeInsets(top: dy, left: dx, bottom: dy, right: dx)
    }
}
