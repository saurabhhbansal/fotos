import SwiftUI
import UIKit
import CoreImage

/// Crop like Photos: drag corners and edges, move and pinch the photo below the frame. The picture is rendered once
/// (colours only); tilt, perspective, turns and zoom are a layer transform, so it all follows the finger at full rate.
///
/// The same view does Extend (the frame may leave the photo) and Reframe (the frame stays, one finger tilts the photo below
/// it, two move, zoom and turn it). What lies beyond the photo is its own blurred surroundings.
struct CropCanvas: UIViewRepresentable {
    enum Style { case crop, extend, reframe }
    var style = Style.crop
    /// Extend and Reframe: there is a service that can fill what the photo leaves free
    var free = false
    let image: UIImage
    let state: EditState
    let size: CGSize
    /// Fixed width / height of the frame
    let ratio: Double?
    /// The tilt or perspective dial is moving: show a fine grid
    let dialing: Bool
    /// Without the frame's lines and without touch: the picture stands in until the finished one is there
    var idle = false
    let onEditing: (Bool) -> Void
    let onCrop: (CropFrame) -> Void
    /// Reframe: perspective, turn and frame together
    var onDraft: (EditState) -> Void = { _ in }

    func makeUIView(context: Context) -> CropView { CropView(style: style) }
    func updateUIView(_ v: CropView, context: Context) {
        v.free = free; v.onDraft = onDraft; v.onEditing = onEditing; v.onCrop = onCrop; v.ratio = ratio; v.dialing = dialing
        v.idle = idle
        v.show(image, state, size)
    }
    static func dismantleUIView(_ v: CropView, coordinator: ()) { v.stop() }
}

final class CropView: UIView, UIGestureRecognizerDelegate {
    var onEditing: (Bool) -> Void = { _ in }
    var onCrop: (CropFrame) -> Void = { _ in }
    var onDraft: (EditState) -> Void = { _ in }
    var free = false
    let style: CropCanvas.Style
    private let alive = Alive("CropView")
    var ratio: Double?
    var idle = false {
        didSet {
            guard idle != oldValue else { return }
            isUserInteractionEnabled = !idle
            for l in [border, corners] { l.opacity = idle ? 0 : 1 }
        }
    }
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
    /// The frame's own window on the photo. Outside only `ghost` shows, and only while something moves: behind the whole
    /// page lies the blurred photo, which nothing may cover.
    private let window_ = CALayer(), ghost = CALayer()
    /// Extend and Reframe: the photo's blurred surroundings below it, twice its size
    private let glow = CALayer(), edges = CALayer()
    private var image: UIImage?
    private let grid = CAShapeLayer(), border = CAShapeLayer(), corners = CAShapeLayer()
    private var state = EditState()
    private var photo = CGSize.zero
    private var space = CropSpace(width: 1, height: 1)
    private var pose: Pose?
    private var laid = CGSize.zero

    init(style: CropCanvas.Style) {
        self.style = style
        super.init(frame: .zero)
        clipsToBounds = true; backgroundColor = .clear
        window_.masksToBounds = true
        for l in [picture, ghost, glow, edges] {
            l.contentsGravity = .resize; l.allowsEdgeAntialiasing = true; l.minificationFilter = .trilinear
        }
        ghost.opacity = 0
        layer.addSublayer(ghost); layer.addSublayer(window_)
        if style != .crop { window_.addSublayer(glow); edges.contents = Self.softEdges }
        window_.addSublayer(picture)
        for l in [grid, border, corners] { l.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull()]; layer.addSublayer(l) }
        for l in [grid, border, corners] { l.fillColor = nil; l.strokeColor = UIColor.white.cgColor }
        grid.lineWidth = 0.7; grid.opacity = 0
        border.isHidden = style == .reframe; corners.isHidden = style == .reframe
        border.lineWidth = 1; corners.lineWidth = 3.5
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned)); pan.maximumNumberOfTouches = 1
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
        pan.delegate = self; pinch.delegate = self
        addGestureRecognizer(pan); addGestureRecognizer(pinch)
        if style == .reframe {
            let turn = UIRotationGestureRecognizer(target: self, action: #selector(turned)), move = UIPanGestureRecognizer(target: self, action: #selector(moved))
            move.minimumNumberOfTouches = 2; move.maximumNumberOfTouches = 2
            for g in [turn, move] { g.delegate = self; addGestureRecognizer(g) }
            twoFingers = (pinch, turn, move)
        }
        isAccessibilityElement = true; accessibilityTraits = .image; accessibilityIdentifier = style == .crop ? "editor.crop" : style == .extend ? "editor.extend" : "editor.reframe"
        accessibilityLabel = style == .crop ? String(localized: "Zuschneiden") : style == .extend ? "Extend" : "Reframe"
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Behind the page while cropping a video, and until the blurred photo is there
    static let back = UIColor { $0.userInterfaceStyle == .light ? .secondarySystemBackground : UIColor(white: 0.11, alpha: 1) }

    /// White, see-through towards the edges
    private static let softEdges: CGImage? = {
        let n = 128, soft = 0.09
        var px = [UInt8](repeating: 0, count: n * n * 4)
        func ramp(_ i: Int) -> Double { let t = min(1, Double(min(i, n - 1 - i)) / (Double(n) * soft)); return t * t * (3 - 2 * t) }
        for y in 0..<n { for x in 0..<n {
            let v = UInt8(255 * ramp(x) * ramp(y))
            for k in 0..<4 { px[(y * n + x) * 4 + k] = v }
        } }
        return px.withUnsafeMutableBytes { b in
            CGContext(data: b.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
    }()

    // MARK: State

    private var room: CGRect {
        switch style {
        case .crop: bounds.insetBy(dx: 22, dy: 10)
        case .extend: bounds.insetBy(dx: 52, dy: 62)       // leaves a way for the finger to pull the frame outwards
        case .reframe: bounds
        }
    }
    /// As far as the finger may take the frame
    private var reach: CGRect { style == .extend ? bounds.insetBy(dx: 12, dy: 12) : room.insetBy(dx: -10, dy: -10) }
    private func limits(_ s: EditState) -> CropSpace { s.cropSpace(photo, margin: style != .crop && free ? 0.5 : 0) }

    /// The frame as large as it fits, in the middle.
    private func resting(_ f: CropFrame) -> Pose {
        let r = room, z = min(Double(r.width) / (2 * f.a), Double(r.height) / (2 * f.b))
        return Pose(frame: f, center: CGPoint(x: r.midX, y: r.midY), w: 2 * f.a * z, h: 2 * f.b * z, zoom: z)
    }

    func show(_ image: UIImage, _ s: EditState, _ size: CGSize) {
        if self.image !== image {
            self.image = image
            CATransaction.begin(); CATransaction.setDisableActions(true)
            picture.contents = image.cgImage; ghost.contents = image.cgImage
            if style != .crop { glow.contents = SoftPicture.make(image, margin: 0.5)?.cgImage }
            CATransaction.commit()
        }
        let old = state, resized = size != photo
        guard resized || old.crop != s.crop || old.angle != s.angle || old.mirrored != s.mirrored || old.straighten != s.straighten
                || old.perspV != s.perspV || old.perspH != s.perspH else { return }
        guard touch == nil else { return }          // the finger has the frame; its result comes back afterwards
        guard size.width > 0, size.height > 0 else { return }       // not known yet: there is no frame to lay
        state = s; photo = size; space = limits(s)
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
        if style == .reframe { accessibilityValue = "Vertical \(Int((state.perspV * 100).rounded())), horizontal \(Int((state.perspH * 100).rounded()))" }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let r = CGRect(x: p.center.x - CGFloat(p.w / 2), y: p.center.y - CGFloat(p.h / 2), width: CGFloat(p.w), height: CGFloat(p.h))
        window_.frame = r
        // photo → turned and mirrored → perspective → frame's centre to 0/0 → tilt → screen
        var t = CATransform3DMakeRotation(CGFloat(state.angle % 360) * .pi / 180, 0, 0, 1)
        if state.mirrored { t = CATransform3DConcat(t, CATransform3DMakeScale(-1, 1, 1)) }
        var warp = CATransform3DIdentity
        warp.m14 = CGFloat(space.kx); warp.m24 = CGFloat(space.ky)
        t = CATransform3DConcat(t, warp)
        t = CATransform3DConcat(t, CATransform3DMakeTranslation(-CGFloat(p.frame.center.x), -CGFloat(p.frame.center.y), 0))
        t = CATransform3DConcat(t, CATransform3DMakeRotation(CGFloat(p.frame.turn + p.spin), 0, 0, 1))
        t = CATransform3DConcat(t, CATransform3DMakeScale(CGFloat(p.zoom * p.fold), CGFloat(p.zoom), 1))
        for (l, size, at) in [(picture, photo, CGPoint(x: r.width / 2, y: r.height / 2)), (ghost, photo, p.center),
                              (glow, CGSize(width: photo.width * 2, height: photo.height * 2), CGPoint(x: r.width / 2, y: r.height / 2))] {
            l.transform = CATransform3DIdentity
            l.bounds = CGRect(origin: .zero, size: size)
            l.position = at
            l.transform = t
        }
        if style != .crop {
            // the photo dissolves into its surroundings only where there are some
            let over = state.cropSpace(photo).beyond(p.frame).contains { $0 > 1 }
            edges.frame = CGRect(origin: .zero, size: photo)
            if over != (picture.mask != nil) { picture.mask = over ? edges : nil }
        }
        border.path = UIBezierPath(rect: r).cgPath
        let lines = UIBezierPath(), n = dialing && style == .crop ? 9 : 3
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
        ghost.opacity = active && style == .crop ? 0.4 : 0
        grid.opacity = active && style != .extend ? 0.5 : 0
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
        if style == .reframe {
            state.straighten = pose.frame.turn * 180 / .pi
            onDraft(state)
        } else { onCrop(pose.frame) }
        onEditing(false)
        decorate()
        // like Photos: after a short pause the new frame fills the screen again
        guard style != .reframe else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.touch == nil, let now = self.pose else { return }
            self.animate(now, self.resting(self.state.cropFrame(self.photo)))
        }
        settle = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: w)
    }

    /// Screen distance → distance on the photo
    private func onPhoto(_ dx: Double, _ dy: Double, _ p: Pose) -> CropPoint { (p.frame.u * dx + p.frame.v * dy) * (1 / p.zoom) }

    // MARK: Reframe

    private var twoFingers: (pinch: UIPinchGestureRecognizer, turn: UIRotationGestureRecognizer, move: UIPanGestureRecognizer)?
    /// Perspective when the finger came down
    private var tiltFrom = (v: 0.0, h: 0.0)

    private func tilt(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            tiltFrom = (state.perspV, state.perspH)
            if begin() { tilted(g) }
        case .changed: tilted(g)
        case .ended: tilted(g); finish()       // a quick flick may come without a step in between
        case .cancelled, .failed: finish()
        default: break
        }
    }
    private func tilted(_ g: UIPanGestureRecognizer) {
        guard let t = touch, bounds.width > 0 else { return }
        let d = g.translation(in: self), way = Double(min(bounds.width, bounds.height)) * 0.7
        func value(_ from: Double, _ d: CGFloat) -> Double { (min(1, max(-1, from + Double(d) / way)) * 100).rounded() / 100 }
        let v = value(tiltFrom.v, -d.y), h = value(tiltFrom.h, d.x)
        if (v == 0) != (state.perspV == 0) || (h == 0) != (state.perspH == 0) { Haptics.light() }
        state.perspV = v; state.perspH = h
        space = limits(state)
        var p = t.start
        p.frame = space.fit(p.frame); p.zoom = p.w / (2 * p.frame.a)
        set(p)
    }
    @objc private func turned(_ g: UIRotationGestureRecognizer) { together(g) }
    @objc private func moved(_ g: UIPanGestureRecognizer) { together(g) }
    /// Two fingers move, zoom and turn at once.
    private func together(_ g: UIGestureRecognizer) {
        guard let (pinch, turn, move) = twoFingers else { return }
        func on(_ g: UIGestureRecognizer) -> Bool { g.state == .began || g.state == .changed }
        switch g.state {
        case .began: if touch == nil { _ = begin() }
        case .changed:
            guard let t = touch else { return }
            let p = t.start, d = on(move) ? move.translation(in: self) : .zero
            var f = p.frame.scaled(1 / min(6, max(0.3, on(pinch) ? Double(pinch.scale) : 1)))
            f.turn += on(turn) ? Double(turn.rotation) : 0
            if abs(f.turn) < 0.015 { f.turn = 0 }
            f.center = p.frame.center - onPhoto(Double(d.x), Double(d.y), p)
            var q = p
            q.frame = space.fit(f); q.zoom = p.w / (2 * q.frame.a)
            set(q)
        case .ended, .cancelled, .failed: if ![pinch, turn, move].contains(where: { $0 !== g && on($0) }) { finish() }
        default: break
        }
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        if style == .reframe { return tilt(g) }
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
        let p = t.start, r = reach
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
        if style == .reframe { return together(g) }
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

/// A tiny blurred copy of a photo, stretched over everything behind it: costs nothing while it is on screen.
enum SoftPicture {
    private static let context = CIContext(options: [.cacheIntermediates: false])
    /// margin: how much of its surroundings is made up, as part of its sides
    static func make(_ image: UIImage, margin: CGFloat = 0) -> UIImage? {
        guard let cg = image.cgImage, cg.width > 0, cg.height > 0 else { return nil }
        let k = 96 / CGFloat(max(cg.width, cg.height))
        let small = CIImage(cgImage: cg).transformed(by: CGAffineTransform(scaleX: k, y: k), highQualityDownsample: true)
        let e = CGRect(x: 0, y: 0, width: max(1, (CGFloat(cg.width) * k).rounded(.down)), height: max(1, (CGFloat(cg.height) * k).rounded(.down)))
        let soft = small.cropped(to: e).clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 5])
        return context.createCGImage(soft, from: e.insetBy(dx: -e.width * margin, dy: -e.height * margin)).map { UIImage(cgImage: $0) }
    }
}
