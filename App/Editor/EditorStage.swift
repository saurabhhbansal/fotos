import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// The picture area of the editor. A view of its own: a new preview redraws only this, not all the controls.
struct EditorStage: View {
    let session: EditSession
    /// Video tab: the player instead of the still picture
    let playing: Bool
    /// Portrait tab: tapping the photo sets the focus
    let focusing: Bool
    /// Clean Up: the finger marks
    let marking: Bool
    let ratio: Double?
    let dialing: Bool
    /// Crop tab. The crop view is on screen a moment longer, until the finished picture is there, and for Extend and Reframe
    var cropping = false
    @State private var comparing = false

    var body: some View {
        ZStack {
            if playing, let v = session.video, session.ready {
                PlayerSurface(player: v.player)
                    .background { if let img = session.preview { Image(uiImage: img).resizable().scaledToFit() } }     // until the first frame is there
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                    .onTapGesture { v.toggle() }
                    .accessibilityElement().accessibilityLabel(String(localized: "Video")).accessibilityIdentifier("editor.player")
            } else if session.cropShown, let img = session.flat {
                CropCanvas(image: img, state: session.state, size: session.photoSize, ratio: ratio, dialing: dialing, idle: !cropping,
                           onEditing: { session.interacting = $0 }, onCrop: { session.crop(to: $0) })
                    .transition(.opacity)
            } else if let img = session.preview {
                EditPhotoView(image: comparing ? session.original ?? img : img, ready: session.ready, focusing: focusing, focus: focusing ? session.shownFocus : nil,
                              marking: marking && session.ready && !session.cleaning, marks: session.shownMarks, offers: marking ? session.shownSuggestions : [], working: session.cleaning,
                              onPress: { compare($0) }, onTap: { session.setFocus($0) },
                              onMark: { session.brush($0, width: $1, closed: $2, seen: $3) }, onThing: { session.mark(thingAt: $0, width: $1, seen: $2) })
                    .overlay(alignment: .top) {
                        if comparing, session.original != nil {
                            Text(String(localized: "Original").uppercased()).font(.system(size: 12, weight: .semibold))
                                .padding(.horizontal, 10).frame(height: 26).glassEffect(.regular, in: .capsule).padding(.top, 10)
                                .allowsHitTesting(false)
                        }
                    }
            }
            if let e = session.error {
                ContentUnavailableView(e, systemImage: "exclamationmark.triangle")
            } else if session.saving {
                VStack(spacing: 10) { LoadingIndicator().tint(.primary); Text(String(localized: "Wird gesichert …")).font(.headline) }
                    .padding(24).glassEffect(.regular, in: .rect(cornerRadius: 22))
            } else if !session.ready {
                LoadingIndicator().tint(.primary)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: session.cropShown)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private func compare(_ on: Bool) {
        guard session.ready else { return }
        if on { Task { await session.loadOriginal() } }
        comparing = on
    }
}

/// The photo while adjusting: pinch and double tap to look closer, hold to see it without the colour changes.
private struct EditPhotoView: UIViewRepresentable {
    let image: UIImage
    let ready: Bool
    let focusing: Bool
    let focus: CGPoint?
    let marking: Bool
    let marks: [CleanStroke]
    let offers: [CleanStroke]
    let working: Bool
    let onPress: (Bool) -> Void
    let onTap: (CGPoint) -> Void
    let onMark: ([CGPoint], Double, Bool, CGRect) -> Void
    let onThing: (CGPoint, Double, CGRect) -> Void

    func makeUIView(context: Context) -> EditZoomView { EditZoomView() }
    func updateUIView(_ v: EditZoomView, context: Context) {
        v.onPress = onPress; v.onTap = onTap; v.focusing = focusing
        v.onMark = onMark; v.onThing = onThing; v.marking = marking
        v.show(image)
        v.focus = focus
        v.show(marks: marks, offers: offers, working: working)
        v.picture.accessibilityIdentifier = ready ? "editor.ready" : "editor.loading"
    }
}

final class EditZoomView: UIScrollView, UIScrollViewDelegate {
    let picture = UIImageView()
    var onPress: (Bool) -> Void = { _ in }
    var onTap: (CGPoint) -> Void = { _ in }
    var focusing = false
    /// Portrait: the yellow frame stays where it is sharp (0…1 of the picture)
    var focus: CGPoint? { didSet { if focus != oldValue { placeFocus() } } }
    private func placeFocus() {
        guard let f = focus, laid != .zero else { mark.alpha = 0; return }
        let b = picture.bounds
        mark.center = convert(CGPoint(x: f.x * b.width, y: f.y * b.height), from: picture)
        mark.alpha = 1
    }
    /// Points and width as parts of the picture; true = drawn around something; the part that is on screen
    var onMark: ([CGPoint], Double, Bool, CGRect) -> Void = { _, _, _, _ in }
    var onThing: (CGPoint, Double, CGRect) -> Void = { _, _, _ in }
    /// One finger marks, two move and zoom.
    var marking = false {
        didSet {
            guard marking != oldValue else { return }
            brush.isEnabled = marking; hold.isEnabled = !marking
            panGestureRecognizer.minimumNumberOfTouches = marking ? 2 : 1
            if !marking { line = []; drawMarks() }
        }
    }
    private let brush = BrushRecognizer(), hold = UILongPressGestureRecognizer()
    private let marked = CAShapeLayer()
    private let glow = GlowLayer()
    private var marks: [CleanStroke] = [], offers: [CleanStroke] = [], working = false
    /// The line being drawn, in points of the picture
    private var line: [CGPoint] = []
    /// Which time the finger came down for `line`
    private var lineTouch = 0
    /// As wide as a fingertip on the screen, finer when zoomed in
    private var brushWidth: CGFloat { 30 / max(1, zoomScale) }
    private let mark = UIView()
    private var laid = CGSize.zero, shape = CGSize.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1; maximumZoomScale = 5
        showsHorizontalScrollIndicator = false; showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never; scrollsToTop = false; decelerationRate = .fast
        picture.isAccessibilityElement = true; picture.accessibilityTraits = .image; picture.accessibilityLabel = "Photo"
        picture.layer.minificationFilter = .trilinear
        addSubview(picture)
        mark.layer.borderColor = UIColor.systemYellow.cgColor; mark.layer.borderWidth = 1
        mark.bounds = CGRect(x: 0, y: 0, width: 80, height: 80)
        // four short strokes inwards, like the Camera's
        for r in [CGRect(x: 39.5, y: 0, width: 1, height: 6), CGRect(x: 39.5, y: 74, width: 1, height: 6), CGRect(x: 0, y: 39.5, width: 6, height: 1), CGRect(x: 74, y: 39.5, width: 6, height: 1)] {
            let l = CALayer(); l.frame = r; l.backgroundColor = UIColor.systemYellow.cgColor; mark.layer.addSublayer(l)
        }
        mark.alpha = 0; mark.isUserInteractionEnabled = false
        addSubview(mark)
        hold.addTarget(self, action: #selector(held)); hold.minimumPressDuration = 0.18
        brush.addTarget(self, action: #selector(brushed)); brush.maximumNumberOfTouches = 1; brush.isEnabled = false
        marked.fillColor = UIColor.white.withAlphaComponent(0.6).cgColor
        marked.shadowColor = UIColor.white.cgColor; marked.shadowOpacity = 0.9; marked.shadowRadius = 4; marked.shadowOffset = .zero
        picture.layer.addSublayer(glow); picture.layer.addSublayer(marked)
        let twice = UITapGestureRecognizer(target: self, action: #selector(tappedTwice)); twice.numberOfTapsRequired = 2
        let once = UITapGestureRecognizer(target: self, action: #selector(tapped)); once.require(toFail: twice)
        for g in [hold, twice, once, brush] { addGestureRecognizer(g) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ image: UIImage) {
        guard picture.image !== image else { return }
        picture.image = image
        // the preview is smaller while a dial moves: only another shape needs a new layout
        let s = image.size
        if shape == .zero || abs(s.width / max(1, s.height) - shape.width / max(1, shape.height)) > 0.01 { shape = s; laid = .zero; setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard laid != bounds.size, bounds.width > 40, bounds.height > 20, shape.width > 0, shape.height > 0 else { return }
        laid = bounds.size
        zoomScale = 1
        let box = CGSize(width: bounds.width - 24, height: bounds.height)
        let k = min(box.width / shape.width, box.height / shape.height)
        picture.frame = CGRect(x: 0, y: 0, width: shape.width * k, height: shape.height * k)
        contentSize = picture.frame.size
        drawMarks()
        center(); contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
        placeFocus()
    }
    private func center() {
        let x = max(0, (bounds.width - contentSize.width) / 2), y = max(0, (bounds.height - contentSize.height) / 2)
        contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { center(); glow.show(zoom: zoomScale); if focus != nil { placeFocus() } }
    /// 0…1 of the picture
    private var seen: CGRect {
        let b = picture.bounds, r = convert(bounds, to: picture).intersection(b)
        return b.width > 0 && b.height > 0 && !r.isNull ? CGRect(x: r.minX / b.width, y: r.minY / b.height, width: r.width / b.width, height: r.height / b.height) : CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    @objc private func held(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began: onPress(true)
        case .ended, .cancelled, .failed: onPress(false)
        default: break
        }
    }
    @objc private func tappedTwice(_ g: UITapGestureRecognizer) {
        if zoomScale > 1.01 { setZoomScale(1, animated: true); return }
        let p = g.location(in: picture), w = bounds.width / 2.5, h = bounds.height / 2.5
        zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
    }
    // MARK: Clean Up

    func show(marks m: [CleanStroke], offers o: [CleanStroke], working w: Bool) {
        guard m != marks || o != offers || w != working else { return }
        marks = m; offers = o; working = w
        picture.accessibilityValue = m.isEmpty ? nil : "\(m.count) marked"
        picture.accessibilityHint = o.isEmpty ? nil : "\(o.count) suggested"
        drawMarks()
    }
    private func drawMarks() {
        let b = picture.bounds
        var all = CGMutablePath()
        func add(_ p: [CGPoint], _ width: CGFloat, _ filled: Bool) {
            guard let first = p.first else { return }
            let l = CGMutablePath()
            l.move(to: first)
            if p.count == 1 { l.addLine(to: CGPoint(x: first.x + 0.01, y: first.y)) }
            for q in p.dropFirst() { l.addLine(to: q) }
            if filled { l.closeSubpath() }
            // one shape without overlaps: the same light everywhere
            var shape = l.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 1).normalized()
            if filled { shape = shape.union(l.normalized()) }
            all.addPath(shape)
        }
        for m in marks { add(m.points.map { CGPoint(x: $0.x * b.width, y: $0.y * b.height) }, CGFloat(m.width) * b.width, m.filled == true) }
        add(line, brushWidth, false)
        let marksPath = all
        all = CGMutablePath()
        for m in offers { add(m.points.map { CGPoint(x: $0.x * b.width, y: $0.y * b.height) }, CGFloat(m.width) * b.width, m.filled == true) }
        // suggestions shimmer; what is being worked on, too
        glow.show(working ? marksPath : all, in: b, zoom: zoomScale)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        marked.frame = b; marked.path = working && marks.isEmpty ? CGPath(rect: b, transform: nil) : marksPath
        marked.masksToBounds = false
        CATransaction.commit()
        if working, marked.animation(forKey: "work") == nil {
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 0.9; a.toValue = 0.25; a.duration = 0.8; a.autoreverses = true; a.repeatCount = .infinity
            a.isRemovedOnCompletion = false
            marked.add(a, forKey: "work")
        } else if !working { marked.removeAnimation(forKey: "work") }
    }
    @objc private func brushed(_ g: BrushRecognizer) {
        let b = picture.bounds, p = g.location(in: picture)
        guard b.width > 0, b.height > 0 else { return }
        // After a short hang iOS may give a finger that was lifted and put down again as one movement: two marks, not a line between them
        if g.state == .changed || g.state == .ended, g.touch != lineTouch {
            finishLine()
            lineTouch = g.touch; line = [g.start(in: picture)]
            if g.state == .ended, hypot(p.x - line[0].x, p.y - line[0].y) < 10 / zoomScale {
                line = []; Haptics.selection()
                onThing(CGPoint(x: p.x / b.width, y: p.y / b.height), Double(brushWidth / b.width), seen)
                return drawMarks()
            }
            if g.state == .ended { line.append(p) }
        }
        switch g.state {
        case .began:
            let t = g.translation(in: picture)
            line = [CGPoint(x: p.x - t.x, y: p.y - t.y), p]      // where the finger came down
            lineTouch = g.touch
        case .changed:
            if let l = line.last, hypot(l.x - p.x, l.y - p.y) < 1.5 / zoomScale { return }
            line.append(p)
        case .ended: finishLine()
        default: line = []
        }
        drawMarks()
    }
    private func finishLine() {
        let b = picture.bounds, l = line, w = brushWidth
        line = []
        guard l.contains(where: { b.insetBy(dx: -w / 2, dy: -w / 2).contains($0) }) else { return }
        onMark(l.map { CGPoint(x: $0.x / b.width, y: $0.y / b.height) }, Double(w / b.width), CleanStroke.closes(l, width: Double(w)), seen)
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        let p = g.location(in: picture), b = picture.bounds
        guard focusing || marking, b.contains(p), b.width > 0 else { return }
        if marking { Haptics.selection(); return onThing(CGPoint(x: p.x / b.width, y: p.y / b.height), Double(brushWidth / b.width), seen) }
        onTap(CGPoint(x: p.x / b.width, y: p.y / b.height))
        Haptics.selection()
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        mark.transform = CGAffineTransform(scaleX: 1.35, y: 1.35)
        UIView.animate(withDuration: 0.25) { self.mark.transform = .identity }
    }
}

/// Counts how often the finger came down, also when iOS gives a lift and the next touch as one movement.
final class BrushRecognizer: UIPanGestureRecognizer {
    private(set) var touch = 0
    private var finger: ObjectIdentifier?, at = CGPoint.zero
    func start(in v: UIView) -> CGPoint { v.convert(at, from: nil) }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        // a second finger beside the first is not a new start
        if finger == nil, let t = touches.first { finger = ObjectIdentifier(t); at = t.location(in: nil); touch += 1 }
        super.touchesBegan(touches, with: event)
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if touches.contains(where: { ObjectIdentifier($0) == finger }) { finger = nil }
        super.touchesEnded(touches, with: event)
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        finger = nil
        super.touchesCancelled(touches, with: event)
    }
    override func reset() { finger = nil; super.reset() }
}

/// The moving colours around what Clean Up suggests, like Apple Intelligence: a soft edge that travels, a breath of it inside.
final class GlowLayer: CALayer {
    private let edge = CAGradientLayer(), inside = CAGradientLayer()
    private let line = CAShapeLayer(), halo = CAShapeLayer(), area = CAShapeLayer(), edges = CALayer()
    private var path: CGPath?

    override init() {
        super.init()
        let c = [UIColor(red: 1, green: 0.55, blue: 0.35, alpha: 1), UIColor(red: 1, green: 0.35, blue: 0.6, alpha: 1), UIColor(red: 0.74, green: 0.42, blue: 1, alpha: 1),
                 UIColor(red: 0.35, green: 0.6, blue: 1, alpha: 1), UIColor(red: 0.35, green: 0.88, blue: 0.86, alpha: 1), UIColor(red: 1, green: 0.8, blue: 0.4, alpha: 1)].map(\.cgColor)
        for g in [inside, edge] {
            // the colours twice over twice the size: moved by one size they look the same again
            g.colors = c + c + [c[0]]; g.startPoint = CGPoint(x: -1, y: -1); g.endPoint = CGPoint(x: 1, y: 1)
            addSublayer(g)
        }
        for l in [line, halo] { l.fillColor = nil; l.strokeColor = UIColor.black.cgColor; l.lineJoin = .round; edges.addSublayer(l) }
        halo.opacity = 0.35
        edge.mask = edges; inside.mask = area
        inside.opacity = 0.35; opacity = 0
    }
    override init(layer: Any) { super.init(layer: layer) }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(zoom: CGFloat) {
        guard path != nil else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        line.lineWidth = 2.5 / max(1, zoom); halo.lineWidth = 9 / max(1, zoom)
        CATransaction.commit()
    }
    func show(_ p: CGPath, in b: CGRect, zoom: CGFloat) {
        let was = path != nil
        path = p.isEmpty ? nil : p
        CATransaction.begin(); CATransaction.setDisableActions(true)
        frame = b
        for l in [edge, inside, edges, line, halo, area] { l.frame = b }
        if !p.isEmpty { for l in [line, halo, area] { l.path = p } }        // the old one fades out
        CATransaction.commit()
        show(zoom: zoom)
        opacity = p.isEmpty ? 0 : 1
        guard was != (path != nil) else { return }
        if path == nil { for g in [edge, inside] { g.removeAllAnimations() }; return }
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        for g in [edge, inside] {
            func run(_ key: String, _ from: Any, _ to: Any, _ time: Double, back: Bool = false) {
                let a = CABasicAnimation(keyPath: key)
                a.fromValue = from; a.toValue = to; a.duration = time; a.repeatCount = .infinity; a.autoreverses = back
                a.isRemovedOnCompletion = false
                g.add(a, forKey: key)
            }
            run("startPoint", CGPoint(x: -1, y: -1), CGPoint(x: 0, y: 0), 3)
            run("endPoint", CGPoint(x: 1, y: 1), CGPoint(x: 2, y: 2), 3)
            if g === inside { run("opacity", 0.18, 0.45, 1.3, back: true) }
        }
    }
}
