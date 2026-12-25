import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Slider input is measured in window coordinates. The track expands under
/// the finger, so only horizontal deltas after touch-down advance the movie.
///
/// With `from`, touching the bar does not move the movie (like the system's player): a drag carries the playhead on
/// from where it is, and only a quick tap jumps to the place that was tapped.
struct PlaybackInput {
    private let startX: CGFloat
    private let startY: CGFloat
    private let scale: CGFloat
    private var previousX: CGFloat
    private(set) var fraction: CGFloat
    private(set) var speed: CGFloat = 1
    /// Place on the track under the first touch: the target of a tap
    let tapped: CGFloat
    /// The finger has left the spot it came down on: a drag, not a tap
    private(set) var moved = false

    init(touch: CGPoint, track: CGRect, reversed: Bool, from current: CGFloat? = nil) {
        previousX = touch.x
        startX = touch.x
        startY = touch.y
        let width = max(track.width, 1)
        scale = (reversed ? -1 : 1) / width
        let position = (touch.x - track.minX) / width
        tapped = min(1, max(0, reversed ? 1 - position : position))
        fraction = current.map { min(1, max(0, $0)) } ?? tapped
    }

    mutating func move(to point: CGPoint) {
        if abs(point.x - startX) > 4 || abs(point.y - startY) > 12 { moved = true }
        switch abs(point.y - startY) {
        case ..<44: speed = 1
        case ..<88: speed = 0.5
        case ..<132: speed = 0.25
        default: speed = 0.1
        }
        fraction = min(1, max(0, fraction + (point.x - previousX) * scale * speed))
        previousX = point.x
    }

    /// Only an actual increase unmutes. A decrease above zero preserves a manual mute.
    static func muted(after volume: Float, from previous: Float, wasMuted: Bool) -> Bool {
        if volume == 0 { return true }
        return volume > previous ? false : wasMuted
    }
}

/// Which seek AVPlayer gets next while the playhead is dragged. AVPlayer drops a running seek for every new one, so
/// a stream of seeks shows no picture at all until the finger rests. Here one seek runs at a time and the newest
/// target follows it. Fast drags may land a little beside the target (cheap); as soon as the finger holds still, and
/// at the end, the same target is sought exactly – otherwise small, slow moves would not change the picture.
struct SeekChaser {
    struct Seek: Equatable {
        let ticket: Int
        let target: Double
        /// Seconds the picture may be off
        let tolerance: Double
    }
    private struct Wish { var target: Double; var exact: Bool }

    private var tickets = 0
    private var wish: Wish?
    private(set) var running: Seek?
    private var last: Double?

    var busy: Bool { running != nil }
    /// The target moved on since the running seek was started
    var outrun: Bool { running != nil && wish != nil && wish!.target != running!.target }

    /// Go to `target`. Returns the seek to start now, or nil while another one runs (`landed` returns it then).
    mutating func want(_ target: Double, exact: Bool, slack: Double = 0.25) -> Seek? {
        wish = Wish(target: target, exact: exact)
        return running == nil ? next(slack) : nil
    }

    /// The seek with this ticket has ended. Returns the next one, nil when the picture is where it should be.
    mutating func landed(_ ticket: Int, slack: Double = 0.25) -> Seek? {
        guard let done = running, done.ticket == ticket else { return nil }
        running = nil
        last = done.target
        guard let w = wish else { return nil }
        if w.target == done.target && done.tolerance == 0 { wish = nil; return nil }
        if w.target == done.target { wish = Wish(target: w.target, exact: true) }
        return next(slack)
    }

    /// The running seek hangs (a stream far from its buffer): forget it and go to the newest target.
    mutating func abandon(slack: Double = 0.25) -> Seek? {
        guard running != nil else { return nil }
        running = nil
        return wish == nil ? nil : next(slack)
    }

    /// Another movie, or none
    mutating func reset() { wish = nil; running = nil; last = nil; tickets += 1 }

    func isCurrent(_ ticket: Int) -> Bool { running?.ticket == ticket }

    private mutating func next(_ slack: Double) -> Seek? {
        guard let w = wish else { return nil }
        tickets += 1
        // half the step: never lands on the frame that is already shown
        let step = last.map { abs(w.target - $0) } ?? 0
        let s = Seek(ticket: tickets, target: w.target, tolerance: w.exact ? 0 : min(slack, step / 2))
        running = s
        return s
    }
}

/// Render transform about the screen centre, leaving UIKit zoom and paging at full size.
struct PageFit: Equatable {
    var scale: CGFloat = 1
    var offset: CGSize = .zero

    /// This transform followed by another one (both about the screen centre)
    func then(_ next: PageFit) -> PageFit {
        PageFit(scale: scale * next.scale, offset: CGSize(width: offset.width * next.scale + next.offset.width,
                                                          height: offset.height * next.scale + next.offset.height))
    }

    func apply(_ r: CGRect, in screen: CGSize) -> CGRect {
        let c = CGPoint(x: screen.width / 2, y: screen.height / 2)
        let mid = CGPoint(x: c.x + (r.midX - c.x) * scale + offset.width, y: c.y + (r.midY - c.y) * scale + offset.height)
        return CGRect(x: mid.x - r.width * scale / 2, y: mid.y - r.height * scale / 2, width: r.width * scale, height: r.height * scale)
    }

    /// The transform that puts a page resting at `rest` where a flying photo is right now (the photo fills its frame)
    static func placing(_ rest: CGRect, at frame: CGRect, in screen: CGSize) -> PageFit {
        guard rest.width > 0, rest.height > 0 else { return PageFit() }
        let k = max(frame.width / rest.width, frame.height / rest.height)
        let c = CGPoint(x: screen.width / 2, y: screen.height / 2)
        return PageFit(scale: k, offset: CGSize(width: frame.midX - c.x - k * (rest.midX - c.x),
                                                height: frame.midY - c.y - k * (rest.midY - c.y)))
    }
}

/// Pulling the photo down (or in from the left edge) to close it: it shrinks around the finger, so the spot that was
/// touched stays under it, and the grid shows through.
struct DismissDrag {
    let screen: CGSize
    /// Where the finger came down, and the transform the page had then (a photo caught in mid-flight)
    let start: CGPoint
    var base = PageFit()
    /// From the edge: sideways counts, too
    var edge = false

    func pull(_ t: CGSize) -> CGFloat { min(1, max(0, edge ? max(t.width, t.height) : t.height) / 400) }

    func transform(_ t: CGSize) -> PageFit {
        let k = base.scale * (1 - 0.3 * pull(t))
        let c = CGPoint(x: screen.width / 2, y: screen.height / 2)
        let q = CGPoint(x: (start.x - c.x - base.offset.width) / base.scale, y: (start.y - c.y - base.offset.height) / base.scale)
        return PageFit(scale: k, offset: CGSize(width: start.x + t.width - c.x - k * q.x, height: start.y + t.height - c.y - k * q.y))
    }

    func black(_ t: CGSize) -> CGFloat { max(0, 1 - pull(t) * 2.5) }

    /// Let go: close, or spring back? Moving back towards the start keeps the photo open, a flick closes it.
    func closes(_ t: CGSize, velocity v: CGPoint) -> Bool {
        if edge { return v.x > -100 && t.width + v.x * 0.2 > screen.width * 0.35 }
        return v.y > -100 && t.height > 10 && t.height + v.y * 0.15 > 110
    }
}

/// The photo and its info (swipe up): both are moved by one number, 0 closed … 1 open. The info lies below the photo, or
/// beside it where a window is wide enough for both.
struct InfoGeometry: Equatable {
    let screen: CGSize
    /// The photo at rest, and where it goes above (full width) or beside the info
    let rest: CGRect
    let photo: CGRect
    /// Top edge of the open info; beside the photo: 0
    let panel: CGFloat
    /// Width of the info beside the photo; nil: it lies below
    let side: CGFloat?
    /// On an iPad the info floats over the photo as a card, and the photo stays as it is
    let card: CGRect?

    /// - Parameter beside: room for the info at the right, with what the edge of the screen takes of it (nil: below the photo)
    init(screen: CGSize, safeTop: CGFloat, rest: CGRect, ratio: CGFloat, beside edge: CGFloat? = nil, card: CGRect? = nil) {
        self.screen = screen
        self.rest = rest
        self.card = card
        if let card {
            side = screen.width - card.minX
            panel = 0
            photo = rest
            return
        }
        if let edge {
            let w = Self.column(screen) + edge, room = max(1, screen.width - w)
            side = w
            panel = 0
            let fit = min(room, screen.height * max(ratio, 0.05))
            photo = CGRect(x: (room - fit) / 2, y: (screen.height - fit / max(ratio, 0.05)) / 2, width: fit, height: fit / max(ratio, 0.05))
            return
        }
        side = nil
        let h = screen.width / max(ratio, 0.05)
        panel = (screen.height * 0.5).rounded()
        // short photos sit centred above the info, tall ones slide up behind the top edge
        let y = safeTop + h <= panel ? safeTop + (panel - safeTop - h) / 2 : max(panel - h, min(safeTop, panel - h * 0.6))
        photo = CGRect(x: 0, y: y, width: screen.width, height: h)
    }

    /// The way the info goes = the way of the finger: its edge stays under it
    var travel: CGFloat { side == nil ? max(1, screen.height - panel) : 320 }

    /// The card only moves a little while it fades in
    private var slide: CGFloat? { card != nil ? 24 : side }

    /// Where the card is: under the buttons at the right (measured in Photos on iPad)
    static func card(in screen: CGSize, top: CGFloat, bottom: CGFloat, trailing: CGFloat) -> CGRect? {
        guard screen.width >= 700, screen.height >= 600 else { return nil }
        let w: CGFloat = 376, y = top + 100
        return CGRect(x: screen.width - trailing - 18 - w, y: y, width: w, height: min(620, screen.height - y - max(bottom, 20) - 60))
    }

    /// The column beside the photo, without the edge
    static func column(_ screen: CGSize) -> CGFloat { min(400, max(320, (screen.width * 0.34).rounded())) }
    /// Photo and info next to each other: the photo keeps at least half of the window
    static func fitsBeside(_ screen: CGSize) -> Bool { screen.width > screen.height && screen.width >= 2 * column(screen) && screen.height >= 480 }

    /// The open info
    var infoFrame: CGRect {
        if let card { return card }
        if let side { return CGRect(x: screen.width - side, y: 0, width: side, height: screen.height) }
        return CGRect(x: 0, y: panel, width: screen.width, height: max(0, screen.height - panel))
    }
    /// How far the info is away from there
    func infoOffset(_ p: CGFloat) -> CGSize {
        if let slide { return CGSize(width: (1 - p) * slide, height: 0) }
        return CGSize(width: 0, height: panelOffset(p))
    }
    func progress(infoOffset o: CGSize) -> CGFloat { slide.map { 1 - o.width / $0 } ?? progress(panelOffset: o.height) }

    func progress(from base: CGFloat, dragged dy: CGFloat) -> CGFloat {
        let p = base - dy / travel
        // a little give past the ends, like a scroll view
        if p > 1 { return 1 + (p - 1) * 0.2 }
        return max(0, p)
    }

    func panelOffset(_ p: CGFloat) -> CGFloat { (1 - p) * travel }

    func progress(panelOffset y: CGFloat) -> CGFloat { 1 - y / travel }

    func page(_ p: CGFloat) -> PageFit {
        guard p != 0, card == nil, rest.width > 0 else { return PageFit() }
        let w = rest.width + (photo.width - rest.width) * p
        let mid = CGPoint(x: rest.midX + (photo.midX - rest.midX) * p, y: rest.midY + (photo.midY - rest.midY) * p)
        let s = w / rest.width
        let c = CGPoint(x: screen.width / 2, y: screen.height / 2)
        return PageFit(scale: s, offset: CGSize(width: mid.x - c.x - s * (rest.midX - c.x), height: mid.y - c.y - s * (rest.midY - c.y)))
    }

    /// Detent after letting go at `p` with this vertical speed (points per second, down positive)
    func opens(at p: CGFloat, velocity vy: CGFloat) -> Bool {
        if vy < -300 { return true }
        if vy > 300 { return false }
        return p - vy * 0.15 / travel > 0.5
    }
}

enum SpringSpeed {
    /// The finger's speed as a spring wants it: 1 = the whole remaining way per second
    static func unit(_ v: CGFloat, over way: CGFloat) -> CGFloat {
        guard abs(way) > 1 else { return 0 }
        return min(30, max(-30, v / way))
    }
    /// The part of the finger's speed that points to the target
    static func unit(_ v: CGPoint, from a: CGPoint, to b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y, d = dx * dx + dy * dy
        guard d > 1 else { return 0 }
        return min(30, max(-30, (v.x * dx + v.y * dy) / d))
    }
}

/// Tilt of the iPhone → camera position of a spatial scene (−1 … 1 each way). Integrates the turn rate and lets it
/// leak away, so the scene drifts back to its centre in whatever position the iPhone is held.
struct TiltCamera {
    private(set) var x = 0.0
    private(set) var y = 0.0
    /// Radians that reach the end of the range, and how long the drift back takes
    var range = 0.32
    var leak = 2.6

    mutating func turn(rateX: Double, rateY: Double, dt: Double) {
        let dt = min(0.1, max(0, dt)), keep = exp(-dt / leak)
        // softer towards the ends instead of a hard stop
        x = max(-1, min(1, x * keep + rateY * dt / range * (1 - x * x * 0.6)))
        y = max(-1, min(1, y * keep + rateX * dt / range * (1 - y * y * 0.6)))
    }
}

/// Where the eye of a spatial scene is (−1 … 1 each way): the way the iPhone is tilted, the held finger, a little
/// look around right after the scene woke up, and a slow drift so it never looks frozen.
struct SpatialCamera {
    private(set) var x = 0.0
    private(set) var y = 0.0
    /// How far the light has come that wakes the scene, 0 … 1
    private(set) var sweep = 0.0
    private(set) var time = 0.0
    private var tilt = TiltCamera()
    private var fingerX = 0.0
    private var fingerY = 0.0
    /// Reduce Motion: nothing moves by itself or with the iPhone, only with the finger
    let still: Bool
    static let sweepTime = 1.5

    init(still: Bool) { self.still = still; if still { sweep = 1 } }

    /// - Parameters:
    ///   - rate: turn of the iPhone about the screen's x and y axis (radians per second)
    ///   - finger: way of the held finger, share of the photo's width (nil: not held)
    mutating func step(dt: Double, rate: (x: Double, y: Double) = (0, 0), finger: (x: Double, y: Double)?) {
        let dt = min(0.1, max(0, dt))
        time += dt
        // the near side of the photo follows the finger; let go, it swings back
        let k = 1 - exp(-dt * (finger == nil ? 5 : 16))
        fingerX += (max(-1, min(1, (finger?.x ?? 0) * 2.4)) - fingerX) * k
        fingerY += (max(-1, min(1, (finger?.y ?? 0) * 2.4)) - fingerY) * k
        var cx = fingerX, cy = fingerY
        if !still {
            let s = min(1, time / Self.sweepTime)
            sweep = s * s * (3 - 2 * s)
            tilt.turn(rateX: rate.x, rateY: rate.y, dt: dt)
            let since = max(0, time - 0.4), look = 0.7 * exp(-since / 1.5) * min(1, since / 0.5)
            let drift = 1 - exp(-since / 2.5), turn = 2 * Double.pi
            cx += tilt.x + look * sin(since * turn / 2.6) + drift * 0.16 * sin(since * turn / 7.5)
            cy += tilt.y + look * 0.35 * sin(since * turn / 2.1) + drift * 0.09 * sin(since * turn / 9.7)
        }
        x = max(-1, min(1, cx)); y = max(-1, min(1, cy))
    }
}

/// Use the same resting frame for the loaded media, the flight to/from the grid and the info transition.
struct ViewerFit {
    let screen: CGSize
    let top: CGFloat
    let bottom: CGFloat
    /// Ordinary portrait clips play beneath the scrubber in Photos. Only fit a clip
    /// between all the controls if it would extend into the bottom action buttons.
    var videoToolbarInset: CGFloat? = nil

    func transform(ratio: CGFloat) -> PageFit {
        let height = min(screen.height, screen.width / ratio)
        let margin = (screen.height - height) / 2
        if let videoToolbarInset, margin >= videoToolbarInset { return PageFit() }
        // Leave an ordinary photo exactly where it is if it already clears both bars.
        guard height > 0, bottom - top > 16, margin < top || margin < screen.height - bottom else { return PageFit() }
        let scale = min(1, (bottom - top - 16) / height)  // 8 pt clear of each bar
        return PageFit(scale: scale, offset: CGSize(width: 0, height: (top + bottom - screen.height) / 2))
    }

    func frame(ratio: CGFloat) -> CGRect {
        let fit = transform(ratio: ratio)
        let height = min(screen.height, screen.width / ratio) * fit.scale
        return CGRect(x: (screen.width - height * ratio) / 2, y: (screen.height - height) / 2 + fit.offset.height,
                      width: height * ratio, height: height)
    }
}
