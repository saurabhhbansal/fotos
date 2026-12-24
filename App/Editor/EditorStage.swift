import SwiftUI
import UIKit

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
                EditPhotoView(image: comparing ? session.original ?? img : img, ready: session.ready, focusing: focusing,
                              marking: marking && session.ready && !session.cleaning, marks: session.shownMarks, working: session.cleaning,
                              onPress: { compare($0) }, onTap: { session.setFocus($0) },
                              onMark: { session.mark($0, width: $1, closed: $2) }, onThing: { session.mark(thingAt: $0, width: $1) })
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
    let marking: Bool
    let marks: [CleanStroke]
    let working: Bool
    let onPress: (Bool) -> Void
    let onTap: (CGPoint) -> Void
    let onMark: ([CGPoint], Double, Bool) -> Void
    let onThing: (CGPoint, Double) -> Void

    func makeUIView(context: Context) -> EditZoomView { EditZoomView() }
    func updateUIView(_ v: EditZoomView, context: Context) {
        v.onPress = onPress; v.onTap = onTap; v.focusing = focusing
        v.onMark = onMark; v.onThing = onThing; v.marking = marking
        v.show(image)
        v.show(marks: marks, working: working)
        v.picture.accessibilityIdentifier = ready ? "editor.ready" : "editor.loading"
    }
}

final class EditZoomView: UIScrollView, UIScrollViewDelegate {
    let picture = UIImageView()
    var onPress: (Bool) -> Void = { _ in }
    var onTap: (CGPoint) -> Void = { _ in }
    var focusing = false
    /// Points and width as parts of the picture; true = drawn around something
    var onMark: ([CGPoint], Double, Bool) -> Void = { _, _, _ in }
    var onThing: (CGPoint, Double) -> Void = { _, _ in }
    /// One finger marks, two move and zoom.
    var marking = false {
        didSet {
            guard marking != oldValue else { return }
            brush.isEnabled = marking; hold.isEnabled = !marking
            panGestureRecognizer.minimumNumberOfTouches = marking ? 2 : 1
            if !marking { line = []; drawMarks() }
        }
    }
    private let brush = UIPanGestureRecognizer(), hold = UILongPressGestureRecognizer()
    private let marked = CAShapeLayer()
    private var marks: [CleanStroke] = [], working = false
    /// The line being drawn, in points of the picture
    private var line: [CGPoint] = []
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
        mark.layer.borderColor = UIColor.systemYellow.cgColor; mark.layer.borderWidth = 1.5; mark.layer.cornerRadius = 4
        mark.alpha = 0; mark.isUserInteractionEnabled = false
        addSubview(mark)
        hold.addTarget(self, action: #selector(held)); hold.minimumPressDuration = 0.18
        brush.addTarget(self, action: #selector(brushed)); brush.maximumNumberOfTouches = 1; brush.isEnabled = false
        marked.fillColor = UIColor.white.withAlphaComponent(0.6).cgColor
        marked.shadowColor = UIColor.white.cgColor; marked.shadowOpacity = 0.9; marked.shadowRadius = 4; marked.shadowOffset = .zero
        picture.layer.addSublayer(marked)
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
    }
    private func center() {
        let x = max(0, (bounds.width - contentSize.width) / 2), y = max(0, (bounds.height - contentSize.height) / 2)
        contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { center() }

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

    func show(marks m: [CleanStroke], working w: Bool) {
        guard m != marks || w != working else { return }
        marks = m; working = w
        picture.accessibilityValue = m.isEmpty ? nil : "\(m.count) marked"
        drawMarks()
    }
    private func drawMarks() {
        let b = picture.bounds, all = CGMutablePath()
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
        CATransaction.begin(); CATransaction.setDisableActions(true)
        marked.frame = b; marked.path = working && marks.isEmpty ? CGPath(rect: b, transform: nil) : all
        marked.masksToBounds = false
        CATransaction.commit()
        if working, marked.animation(forKey: "work") == nil {
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 0.9; a.toValue = 0.25; a.duration = 0.8; a.autoreverses = true; a.repeatCount = .infinity
            a.isRemovedOnCompletion = false
            marked.add(a, forKey: "work")
        } else if !working { marked.removeAnimation(forKey: "work") }
    }
    @objc private func brushed(_ g: UIPanGestureRecognizer) {
        let b = picture.bounds, p = g.location(in: picture)
        guard b.width > 0, b.height > 0 else { return }
        switch g.state {
        case .began:
            let t = g.translation(in: picture)
            line = [CGPoint(x: p.x - t.x, y: p.y - t.y), p]      // where the finger came down
        case .changed:
            if let l = line.last, hypot(l.x - p.x, l.y - p.y) < 1.5 / zoomScale { return }
            line.append(p)
        case .ended:
            let l = line, w = brushWidth
            line = []
            if l.contains(where: { b.insetBy(dx: -w / 2, dy: -w / 2).contains($0) }) {
                onMark(l.map { CGPoint(x: $0.x / b.width, y: $0.y / b.height) }, Double(w / b.width), CleanStroke.closes(l, width: Double(w)))
            }
        default: line = []
        }
        drawMarks()
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        let p = g.location(in: picture), b = picture.bounds
        guard focusing || marking, b.contains(p), b.width > 0 else { return }
        if marking { Haptics.selection(); return onThing(CGPoint(x: p.x / b.width, y: p.y / b.height), Double(brushWidth / b.width)) }
        onTap(CGPoint(x: p.x / b.width, y: p.y / b.height))
        Haptics.selection()
        mark.bounds = CGRect(x: 0, y: 0, width: 75, height: 75); mark.center = g.location(in: self)
        mark.alpha = 1; mark.transform = CGAffineTransform(scaleX: 1.3, y: 1.3)
        UIView.animate(withDuration: 0.25) { self.mark.transform = .identity }
        UIView.animate(withDuration: 0.3, delay: 1.2, options: .beginFromCurrentState) { self.mark.alpha = 0 }
    }
}
