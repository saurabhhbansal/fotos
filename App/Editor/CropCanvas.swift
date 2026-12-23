import SwiftUI
import UIKit

/// Crop like Photos: drag corners and edges, move and pinch the photo below the frame. The picture is rendered once
/// (colours only); tilt, perspective, turns and zoom are a layer transform, so it all follows the finger at full rate.
struct CropCanvas: UIViewRepresentable {
    let image: UIImage
    let state: EditState
    let size: CGSize
    /// Fixed width / height of the frame
    let ratio: Double?
    /// The tilt or perspective dial is moving: show a fine grid
    let dialing: Bool
    let onEditing: (Bool) -> Void
    let onCrop: (CropFrame) -> Void

    func makeUIView(context: Context) -> CropView { CropView() }
    func updateUIView(_ v: CropView, context: Context) {
        v.onEditing = onEditing; v.onCrop = onCrop; v.ratio = ratio; v.dialing = dialing
        v.show(image, state, size)
    }
    static func dismantleUIView(_ v: CropView, coordinator: ()) { v.stop() }
}

final class CropView: UIView, UIGestureRecognizerDelegate {
    var onEditing: (Bool) -> Void = { _ in }
    var onCrop: (CropFrame) -> Void = { _ in }
    var ratio: Double?
    var dialing = false { didSet { if dialing != oldValue { decorate() } } }

    /// Everything that decides what is on screen; animations go from one to another.
    private struct Pose {
        var frame: CropFrame
        /// Frame on screen: centre and size; points per photo pixel
        var center: CGPoint, w: Double, h: Double, zoom: Double
        /// Leftover of a quarter turn (radians) and of mirroring (−1 … 1) while it animates
        var spin = 0.0, fold = 1.0
        static func between(_ a: Pose, _ b: Pose, _ t: Double) -> Pose {
            func mix(_ x: Double, _ y: Double) -> Double { x + (y - x) * t }
            var f = CropFrame.between(a.frame, b.frame, t); f.turn = mix(a.frame.turn, b.frame.turn)
            return Pose(frame: f, center: CGPoint(x: mix(Double(a.center.x), Double(b.center.x)), y: mix(Double(a.center.y), Double(b.center.y))),
                        w: mix(a.w, b.w), h: mix(a.h, b.h), zoom: mix(a.zoom, b.zoom), spin: mix(a.spin, b.spin), fold: mix(a.fold, b.fold))
        }
    }

    /// A plain layer. As an image view the photo stayed invisible here (seen on iOS 26.4; why is not known).
    private let picture = CALayer()
    private var image: UIImage?
    private let shade = CAShapeLayer(), grid = CAShapeLayer(), border = CAShapeLayer(), corners = CAShapeLayer()
    private var state = EditState()
    private var photo = CGSize.zero
    private var space = CropSpace(width: 1, height: 1)
    private var pose: Pose?
    private var laid = CGSize.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true; backgroundColor = .clear
        picture.contentsGravity = .resize
        picture.allowsEdgeAntialiasing = true; picture.minificationFilter = .trilinear
        layer.addSublayer(picture)
        for l in [shade, grid, border, corners] { l.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull()]; layer.addSublayer(l) }
        shade.fillRule = .evenOdd; shade.opacity = 0.78
        for l in [grid, border, corners] { l.fillColor = nil; l.strokeColor = UIColor.white.cgColor }
        grid.lineWidth = 0.7; grid.opacity = 0.35
        border.lineWidth = 1; corners.lineWidth = 3.5
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned)); pan.maximumNumberOfTouches = 1
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
        pan.delegate = self; pinch.delegate = self
        addGestureRecognizer(pan); addGestureRecognizer(pinch)
        tint(); registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (v: CropView, _) in v.tint() }
        isAccessibilityElement = true; accessibilityTraits = .image; accessibilityIdentifier = "editor.crop"
        accessibilityLabel = String(localized: "Zuschneiden")
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Around the frame: the same as behind the whole page, else the canvas shows as a box
    static let back = UIColor { $0.userInterfaceStyle == .light ? .secondarySystemBackground : UIColor(white: 0.08, alpha: 1) }
    private func tint() { shade.fillColor = Self.back.resolvedColor(with: traitCollection).cgColor }

    // MARK: State

    private var room: CGRect { bounds.insetBy(dx: 22, dy: 20) }

    /// The frame as large as it fits, in the middle.
    private func resting(_ f: CropFrame) -> Pose {
        let r = room, z = min(Double(r.width) / (2 * f.a), Double(r.height) / (2 * f.b))
        return Pose(frame: f, center: CGPoint(x: r.midX, y: r.midY), w: 2 * f.a * z, h: 2 * f.b * z, zoom: z)
    }

    func show(_ image: UIImage, _ s: EditState, _ size: CGSize) {
        if self.image !== image {
            self.image = image
            CATransaction.begin(); CATransaction.setDisableActions(true)
            picture.contents = image.cgImage
            CATransaction.commit()
        }
        let old = state, resized = size != photo
        guard resized || old.crop != s.crop || old.angle != s.angle || old.mirrored != s.mirrored || old.straighten != s.straighten
                || old.perspV != s.perspV || old.perspH != s.perspH else { return }
        guard touch == nil else { return }          // the finger has the frame; its result comes back afterwards
        state = s; photo = size; space = s.cropSpace(size)
        guard laid.width > 0 else { return }
        settle?.cancel(); settle = nil
        let to = resting(s.cropFrame(size))
        guard let now = pose, !resized else { return set(to) }
        var from = now
        let quarters = ((s.angle - old.angle) / 90 % 4 + 4) % 4
        if s.mirrored != old.mirrored {
            // seen from the mirrored photo, the picture on screen is the same one folded over
            from.fold = -1; from.frame = to.frame
        } else if quarters % 2 == 1 {
            // to the left on screen, for a mirrored photo the angle runs the other way
            let left = (quarters == 3) != s.mirrored
            from.spin = left ? .pi / 2 : -.pi / 2; from.frame = to.frame
        } else if dialing || s.straighten != old.straighten && abs(s.straighten - old.straighten) < 3 {
            return set(to)
        }
        animate(from, to)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laid, bounds.width > 60, bounds.height > 60 else { return }
        laid = bounds.size
        stopAnimation()
        if photo.width > 0 { set(resting(state.cropFrame(photo))) }
        decorate()
    }

    // MARK: Drawing

    private func set(_ p: Pose) {
        pose = p
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let l = picture
        l.transform = CATransform3DIdentity
        l.bounds = CGRect(origin: .zero, size: photo)
        l.position = p.center
        // photo → turned and mirrored → perspective → frame's centre to 0/0 → tilt → screen
        var t = CATransform3DMakeRotation(CGFloat(state.angle % 360) * .pi / 180, 0, 0, 1)
        if state.mirrored { t = CATransform3DConcat(t, CATransform3DMakeScale(-1, 1, 1)) }
        var warp = CATransform3DIdentity
        warp.m14 = CGFloat(space.kx); warp.m24 = CGFloat(space.ky)
        t = CATransform3DConcat(t, warp)
        t = CATransform3DConcat(t, CATransform3DMakeTranslation(-CGFloat(p.frame.center.x), -CGFloat(p.frame.center.y), 0))
        t = CATransform3DConcat(t, CATransform3DMakeRotation(CGFloat(p.frame.turn + p.spin), 0, 0, 1))
        t = CATransform3DConcat(t, CATransform3DMakeScale(CGFloat(p.zoom * p.fold), CGFloat(p.zoom), 1))
        l.transform = t

        let r = CGRect(x: p.center.x - CGFloat(p.w / 2), y: p.center.y - CGFloat(p.h / 2), width: CGFloat(p.w), height: CGFloat(p.h))
        let outside = UIBezierPath(rect: bounds); outside.append(UIBezierPath(rect: r))
        shade.path = outside.cgPath
        border.path = UIBezierPath(rect: r).cgPath
        let lines = UIBezierPath(), n = dialing ? 9 : 3
        for i in 1..<n {
            let k = CGFloat(i) / CGFloat(n), x = r.minX + r.width * k, y = r.minY + r.height * k
            lines.move(to: CGPoint(x: x, y: r.minY)); lines.addLine(to: CGPoint(x: x, y: r.maxY))
            lines.move(to: CGPoint(x: r.minX, y: y)); lines.addLine(to: CGPoint(x: r.maxX, y: y))
        }
        grid.path = lines.cgPath
        let grips = UIBezierPath(), o: CGFloat = 1.5, len = min(20, r.width / 3, r.height / 3)
        for (x, y, dx, dy) in [(r.minX - o, r.minY - o, 1.0, 1.0), (r.maxX + o, r.minY - o, -1.0, 1.0), (r.minX - o, r.maxY + o, 1.0, -1.0), (r.maxX + o, r.maxY + o, -1.0, -1.0)] as [(CGFloat, CGFloat, CGFloat, CGFloat)] {
            grips.move(to: CGPoint(x: x + dx * len, y: y)); grips.addLine(to: CGPoint(x: x, y: y)); grips.addLine(to: CGPoint(x: x, y: y + dy * len))
        }
        if r.width > 90, r.height > 90 {        // edge grips
            for y in [r.minY - o, r.maxY + o] { grips.move(to: CGPoint(x: r.midX - 11, y: y)); grips.addLine(to: CGPoint(x: r.midX + 11, y: y)) }
            for x in [r.minX - o, r.maxX + o] { grips.move(to: CGPoint(x: x, y: r.midY - 11)); grips.addLine(to: CGPoint(x: x, y: r.midY + 11)) }
        }
        corners.path = grips.cgPath
        CATransaction.commit()
    }

    /// While something moves, more of the photo shines through and the grid is there.
    private func decorate() {
        let active = dialing || touch != nil
        CATransaction.begin(); CATransaction.setAnimationDuration(0.2)
        shade.opacity = active ? 0.5 : 0.78
        grid.opacity = active ? 0.5 : 0.35
        CATransaction.commit()
        if let pose { set(pose) }
    }

    // MARK: Animation

    private var link: CADisplayLink?
    private var run: (from: Pose, to: Pose, start: CFTimeInterval)?
    private let length = 0.35

    private func animate(_ from: Pose, _ to: Pose) {
        stopAnimation()
        if UIAccessibility.isReduceMotionEnabled || window == nil { return set(to) }
        run = (from, to, CACurrentMediaTime())
        set(from)
        let l = CADisplayLink(target: self, selector: #selector(frameStep))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
    }
    @objc private func frameStep() {
        guard let run else { return stopAnimation() }
        let t = min(1, (CACurrentMediaTime() - run.start) / length)
        set(.between(run.from, run.to, 1 - pow(1 - t, 3)))
        if t >= 1 { stopAnimation() }
    }
    private func stopAnimation() { link?.invalidate(); link = nil; run = nil }
    func stop() {
        stopAnimation(); settle?.cancel()
        if touch != nil { touch = nil; let end = onEditing; DispatchQueue.main.async { end(false) } }
    }

    // MARK: Touch

    private struct Touch {
        var x = CropSpace.Edge.none, y = CropSpace.Edge.none
        var start: Pose
        var stopped = false
    }
    private var touch: Touch?
    private var settle: DispatchWorkItem?

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool {
        g.view === self && o.view === self
    }

    private func begin(_ x: CropSpace.Edge = .none, _ y: CropSpace.Edge = .none) -> Bool {
        settle?.cancel(); settle = nil
        if let run { set(run.to) }
        stopAnimation()
        guard let pose else { return false }
        let first = touch == nil
        touch = Touch(x: x, y: y, start: pose)
        if first { onEditing(true); decorate() }
        return true
    }
    private func finish() {
        guard touch != nil, let pose else { return }
        touch = nil
        state.setCropFrame(pose.frame, photo)       // the same value comes back through `show` and changes nothing
        onCrop(pose.frame); onEditing(false)
        decorate()
        // like Photos: after a short pause the new frame fills the screen again
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.touch == nil, let now = self.pose else { return }
            self.animate(now, self.resting(self.state.cropFrame(self.photo)))
        }
        settle = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: w)
    }

    /// Screen distance → distance on the photo
    private func onPhoto(_ dx: Double, _ dy: Double, _ p: Pose) -> CropPoint { (p.frame.u * dx + p.frame.v * dy) * (1 / p.zoom) }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        let d = g.translation(in: self)
        switch g.state {
        case .began:
            guard let p = pose else { return }
            let now = g.location(in: self), l = CGPoint(x: now.x - d.x, y: now.y - d.y)
            let r = CGRect(x: p.center.x - CGFloat(p.w / 2), y: p.center.y - CGFloat(p.h / 2), width: CGFloat(p.w), height: CGFloat(p.h))
            func grab(_ v: CGFloat, _ a: CGFloat, _ b: CGFloat) -> CropSpace.Edge {
                let reach = min(28, max(12, (b - a) / 4))
                return abs(v - a) < 28 && v < a + reach ? .near : abs(v - b) < 28 && v > b - reach ? .far : .none
            }
            let along = r.insetBy(dx: -28, dy: -28).contains(l)
            _ = begin(along ? grab(l.x, r.minX, r.maxX) : .none, along ? grab(l.y, r.minY, r.maxY) : .none)
        case .changed:
            guard var t = touch else { return }
            if t.x == .none && t.y == .none { move(t, d) } else { resize(&t, d); touch = t }
        case .ended, .cancelled, .failed:
            guard let t = touch, let p = pose else { return }
            if t.x == .none && t.y == .none {
                // a little momentum, then back onto the photo
                let v = g.velocity(in: self), glide = g.state == .ended ? 0.08 : 0
                var f = p.frame; f.center = f.center - onPhoto(Double(v.x) * glide, Double(v.y) * glide, p)
                var to = p; to.frame = space.fit(f)
                pose = to
                finish()
                settle?.cancel()
                animate(p, resting(to.frame))
            } else { finish() }
        default: break
        }
    }

    private func move(_ t: Touch, _ d: CGPoint) {
        var p = t.start
        p.frame.center = p.frame.center - onPhoto(Double(d.x), Double(d.y), p)
        let on = space.fit(p.frame)
        p.frame.center = on.center + (p.frame.center - on.center) * 0.25        // resists beyond the photo's edge
        set(p)
    }

    private func resize(_ t: inout Touch, _ d: CGPoint) {
        let p = t.start, r = room.insetBy(dx: -10, dy: -10)
        // the frame stays on the screen
        var dx = Double(d.x), dy = Double(d.y)
        let l = Double(p.center.x) - p.w / 2, top = Double(p.center.y) - p.h / 2
        if t.x == .near { dx = max(dx, Double(r.minX) - l) } else if t.x == .far { dx = min(dx, Double(r.maxX) - l - p.w) }
        if t.y == .near { dy = max(dy, Double(r.minY) - top) } else if t.y == .far { dy = min(dy, Double(r.maxY) - top - p.h) }
        let want = CropPoint(dx / p.zoom, dy / p.zoom), least = 56 / p.zoom
        let f = space.resize(p.frame, x: t.x, y: t.y, by: want, ratio: ratio, least: least)
        var q = p
        q.frame = f; q.w = 2 * f.a * p.zoom; q.h = 2 * f.b * p.zoom
        let c = f.center - p.frame.center
        q.center = CGPoint(x: p.center.x + CGFloat(c.dot(f.u) * p.zoom), y: p.center.y + CGFloat(c.dot(f.v) * p.zoom))
        // the photo's edge can be felt once
        let blocked = (t.x != .none && abs(f.a - p.frame.a) < abs(want.x) / 2 - 1) || (t.y != .none && abs(f.b - p.frame.b) < abs(want.y) / 2 - 1)
        if blocked && !t.stopped && ratio == nil { Haptics.light() }
        t.stopped = blocked
        set(q)
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began: _ = begin()
        case .changed:
            guard let t = touch else { return }
            let p = t.start, l = g.location(in: self)
            let least = max(space.width, space.height) / 40
            let k = min(max(0.2, Double(g.scale)), 2 * min(p.frame.a, p.frame.b) / least)
            // the point between the fingers stays where it is
            let fx = Double(l.x - p.center.x), fy = Double(l.y - p.center.y)
            var q = p
            q.frame = p.frame.scaled(1 / k)
            q.frame.center = p.frame.center + onPhoto(fx, fy, p) - onPhoto(fx, fy, p) * (1 / k)
            q.frame = space.fit(q.frame)
            q.zoom = p.w / (2 * q.frame.a)
            set(q)
        case .ended, .cancelled, .failed: finish()
        default: break
        }
    }
}
