import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Compile alongside ViewerFit.swift, LibraryScrollState.swift and ShareProgress.swift. Runs without a simulator.
@main
enum CheckViewer {
    struct Dice: RandomNumberGenerator {
        var s: UInt64
        mutating func next() -> UInt64 { s &+= 0x9E3779B97F4A7C15; var z = s; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; return z ^ (z >> 31) }
    }
    static func captions() {
        typealias W = (text: String, start: Double, end: Double)
        precondition(CaptionLine.split([]).isEmpty && CaptionLine.split([("  ", 0, 1), ("", 1, 2)]).isEmpty)
        let two = CaptionLine.split([("This is the first sentence of it.", 0, 2), (" Second", 2.1, 2.5), (" one", 5, 5.5)])
        precondition(two.map(\.text) == ["This is the first sentence of it.", "Second", "one"], "\(two)")
        precondition(CaptionLine.at(1, in: two) == "This is the first sentence of it." && CaptionLine.at(4.5, in: two) == nil && CaptionLine.at(-1, in: two) == nil)
        var d = Dice(s: 7)
        let words = ["a", "the", " house", "!", " नमस्ते।", " 好的。", " \n", "", " supercalifragilisticexpialidocious", " 👨‍👩‍👧"]
        for _ in 0..<2000 {
            var t = 0.0, all: [W] = []
            for _ in 0..<Int.random(in: 0...80, using: &d) {
                let s = t + Double.random(in: 0...2, using: &d) * (Bool.random(using: &d) ? 0 : 1), e = s + Double.random(in: 0...1, using: &d)
                all.append((words.randomElement(using: &d)!, s, e)); t = e
            }
            let lines = CaptionLine.split(all)
            func bare(_ s: String) -> String { String(s.unicodeScalars.filter { !$0.properties.isWhitespace }) }
            precondition(bare(lines.map(\.text).joined()) == bare(all.map(\.text).joined()), "no word is lost or doubled")
            precondition(lines.allSatisfy { $0.text.count <= 110 && $0.end > $0.start } && zip(lines, lines.dropFirst()).allSatisfy { $0.start <= $1.start }, "in order, short enough")
        }
    }

    @MainActor static func main() {
        captions()
        func close(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a-b) < 0.0001 }
        var n = 0
        for size in [CGSize(width: 375, height: 667), CGSize(width: 390, height: 844), CGSize(width: 428, height: 926), CGSize(width: 768, height: 1024)] {
            for ratio: CGFloat in [0.05, 0.3, size.width / size.height, 9.0 / 16, 2.0 / 3, 3.0 / 4, 1.0, 1.5, 3, 9] {
                let full = ViewerFit(screen: size, top: 0, bottom: size.height)
                let rect = full.frame(ratio: ratio)
                precondition(close(rect.width, size.width) || close(rect.height, size.height))
                precondition(close(rect.midX, size.width/2) && close(rect.midY, size.height/2))
                precondition(full.transform(ratio: ratio) == PageFit())
                for (top, gap): (CGFloat, CGFloat) in [(111, 134), (111, 182), (153, 134), (111, 84)] {
                    let fit = ViewerFit(screen: size, top: top, bottom: size.height - gap)
                    let target = fit.frame(ratio: ratio)
                    let x = fit.transform(ratio: ratio)
                    precondition(target.minY + 0.0001 >= fit.top && target.maxY - 0.0001 <= fit.bottom)
                    precondition(target.width <= size.width + 0.0001 && close(target.width/target.height,ratio))
                    precondition(close(rect.width * x.scale, target.width) && close(rect.height * x.scale, target.height))
                    precondition(close(rect.midY + x.offset.height, target.midY) && close(rect.midX + x.offset.width, target.midX))
                    if rect.minY >= fit.top && rect.maxY <= fit.bottom { precondition(target == rect) }
                    n += 1
                }
            }
        }
        let phone = CGSize(width: 402, height: 874)
        let video = ViewerFit(screen: phone, top: 108, bottom: 700, videoToolbarInset: 76)
        precondition(video.transform(ratio: 9.0/16) == PageFit())
        precondition(video.frame(ratio: 402.0/874).maxY <= video.bottom)
        print("Passed", n, "viewer geometry checks and two video checks")
        for height: CGFloat in [667, 874, 1024] {
            for pages: CGFloat in [5, 200] {
                let range = height * (pages - 1)
                func center(_ offset: CGFloat) -> CGFloat {
                    GridIndicator.center(height: height, top: 120, bottom: 95, contentHeight: height * pages, offset: offset)
                }
                let half = max(36, (height - 215) / pages) / 2
                precondition(close(center(-50), 120 + half))
                precondition(close(center(range / 2), (120 + height - 95) / 2))
                precondition(close(center(range + 50), height - 95 - half))
            }
        }
        var grid = LibraryScrollState()
        func scroll(_ distance: CGFloat, _ pull: CGFloat, travel: CGFloat = 800, dragging: Bool = false, tabs: Bool, end: Bool) {
            grid.update(distance: distance, travel: travel, pull: pull, height: phone.height, dragging: dragging)
            precondition(grid.showTabs == tabs && grid.atEnd == end)
        }
        scroll(-20, -20, tabs: true, end: true)
        scroll(490, 490, dragging: true, tabs: false, end: false)
        scroll(0, 0, tabs: true, end: true)
        scroll(32, 32, dragging: true, tabs: true, end: false)
        scroll(32, 32, tabs: true, end: false)
        scroll(78, 46, tabs: true, end: false)
        scroll(300, 40, dragging: true, tabs: true, end: false)
        scroll(155, 77, dragging: true, tabs: false, end: false)
        scroll(155, 77, tabs: false, end: false)
        scroll(10, -145, tabs: false, end: false)
        scroll(1, -9, tabs: true, end: true)
        scroll(270, 15, tabs: false, end: false)
        scroll(0, 0, tabs: true, end: true)
        scroll(50, 50, travel: 50, tabs: false, end: false)
        scroll(35, 35, travel: 0, tabs: true, end: true)
        precondition(!grid.canScroll)
        print("Passed library scroll checks")

        let track = CGRect(x: 20, y: 300, width: 200, height: 40)
        for direction: CGFloat in [-1, 1] {
            for reversed in [false, true] {
                var input = PlaybackInput(touch: CGPoint(x: 120, y: 320), track: track, reversed: reversed)
                let sign: CGFloat = reversed ? -1 : 1
                var expected: CGFloat = 0.5
                var x: CGFloat = 120
                for (distance, speed): (CGFloat, CGFloat) in [(0, 1), (50, 0.5), (100, 0.25), (140, 0.1), (0, 1)] {
                    let y = 320 + distance * direction
                    input.move(to: CGPoint(x: x, y: y))
                    precondition(close(input.fraction, expected) && close(input.speed, speed))
                    x += 20
                    input.move(to: CGPoint(x: x, y: y))
                    expected += speed * 0.1 * sign
                    precondition(close(input.fraction, expected))
                }
                input.move(to: CGPoint(x: 450, y: 320))
                precondition(input.fraction == (reversed ? 0 : 1))
                input.move(to: CGPoint(x: -100, y: 320))
                precondition(input.fraction == (reversed ? 1 : 0))
            }
        }
        // Touching the bar leaves the movie where it is; only a tap goes to the tapped place
        var held = PlaybackInput(touch: CGPoint(x: 180, y: 320), track: track, reversed: false, from: 0.25)
        precondition(held.fraction == 0.25 && close(held.tapped, 0.8) && !held.moved)
        held.move(to: CGPoint(x: 182, y: 321))
        precondition(!held.moved)
        held.move(to: CGPoint(x: 200, y: 320))
        precondition(held.moved && close(held.fraction, 0.35))
        for muted in [true, false] {
            precondition(!PlaybackInput.muted(after: 0.6, from: 0.5, wasMuted: muted))
            precondition(!PlaybackInput.muted(after: 0.1, from: 0, wasMuted: muted))
            precondition(PlaybackInput.muted(after: 0.4, from: 0.5, wasMuted: muted) == muted)
            precondition(PlaybackInput.muted(after: 0.5, from: 0.5, wasMuted: muted) == muted)
            precondition(PlaybackInput.muted(after: 0, from: 0.1, wasMuted: muted))
        }
        print("Passed variable speed scrubbing and volume change checks")

        checkSeeks()
        checkStage()
        checkBeside()
        checkTilt()

        let progress = ShareProgress(total: 2)
        progress.received(.nan, for: 0)
        precondition(progress.value == nil)
        progress.received(0.5, for: 1)
        progress.received(0.2, for: 1)
        progress.received(0.25, for: 0)
        precondition(progress.value == 0.75)
        progress.finished(1)
        progress.received(1, for: 1)
        progress.finished(1)
        precondition(progress.done == 1 && progress.value == 1.25)
        progress.received(1, for: 0)
        precondition(progress.value == 1.99) // validation still pending
        progress.finished(0)
        precondition(progress.done == 2 && progress.value == 2)
        let cancelled = ShareProgress(total: 1)
        cancelled.cancelling = true
        cancelled.received(0.5, for: 0)
        precondition(cancelled.value == nil)
        print("Passed concurrent share progress, cancellation and late callback checks")
    }

    /// One seek at a time, always on to the newest target, exact once the finger holds still.
    static func checkSeeks() {
        var c = SeekChaser()
        let first = c.want(1, exact: false)!
        for t in stride(from: 1.1, through: 5, by: 0.1) { precondition(c.want(t, exact: false) == nil) }
        precondition(c.outrun)
        let second = c.landed(first.ticket)!
        precondition(abs(second.target - 5) < 0.001 && second.tolerance > 0 && second.tolerance <= 0.25)
        precondition(c.landed(first.ticket) == nil && c.busy)        // a late callback of an older seek is ignored
        let hold = c.landed(second.ticket)!
        precondition(hold.target == second.target && hold.tolerance == 0)
        precondition(c.landed(hold.ticket) == nil && !c.busy)
        // a tiny move must be allowed less slack than the move itself, or the same frame comes back
        let tiny = c.want(second.target + 0.04, exact: false)!
        precondition(tiny.tolerance <= 0.0201)
        // released while a loose seek hangs: dropped, then straight and exactly to the release position
        precondition(c.want(2, exact: true) == nil && c.outrun)
        let end = c.abandon()!
        precondition(end.target == 2 && end.tolerance == 0 && c.landed(tiny.ticket) == nil && c.isCurrent(end.ticket))
        precondition(c.landed(end.ticket) == nil && !c.busy && c.abandon() == nil)
        let old = c.want(3, exact: true)!
        c.reset()
        precondition(!c.busy && c.landed(old.ticket) == nil)
        let new = c.want(3, exact: true)!
        precondition(new.ticket != old.ticket)
        print("Passed seek coalescing checks")
    }

    /// iPad and open iPhone Duo: the info stands beside the photo
    static func checkBeside() {
        for size in [CGSize(width: 375, height: 667), CGSize(width: 874, height: 402), CGSize(width: 1024, height: 1366), CGSize(width: 620, height: 1366)] {
            precondition(!InfoGeometry.fitsBeside(size))
        }
        for size in [CGSize(width: 1180, height: 820), CGSize(width: 1366, height: 1024), CGSize(width: 1032, height: 752)] {
            precondition(InfoGeometry.fitsBeside(size))
            for ratio: CGFloat in [0.46, 0.75, 1, 4.0 / 3, 3] {
                let rest = ViewerFit(screen: size, top: 0, bottom: size.height).frame(ratio: ratio)
                let g = InfoGeometry(screen: size, safeTop: 24, rest: rest, ratio: ratio, beside: 20)
                let shown = g.page(1).apply(rest, in: size)
                precondition(g.page(0) == PageFit() && abs(shown.width - g.photo.width) < 0.01 && abs(shown.midX - g.photo.midX) < 0.01)
                // whole and beside each other
                precondition(shown.minX > -0.01 && shown.maxX < g.infoFrame.minX + 0.01 && shown.minY > -0.01 && shown.maxY < size.height + 0.01)
                precondition(g.photo.width >= 1 && g.infoFrame.minX >= size.width / 2 - 21 && abs(g.infoFrame.maxX - size.width) < 0.01)
                // closed: gone past the edge; a caught movement goes on from where it is
                precondition(g.infoOffset(0).width == g.side && g.infoOffset(1) == .zero)
                for p: CGFloat in [0, 0.4, 1] { precondition(abs(g.progress(infoOffset: g.infoOffset(p)) - p) < 0.001) }
                precondition(g.opens(at: 0.6, velocity: 0) && !g.opens(at: 0.4, velocity: 0))
            }
        }
        // iPad: the info floats as a card and the photo stays where it is
        precondition(InfoGeometry.card(in: CGSize(width: 402, height: 874), top: 62, bottom: 34, trailing: 0) == nil)
        for size in [CGSize(width: 744, height: 1133), CGSize(width: 1133, height: 744), CGSize(width: 1032, height: 1376), CGSize(width: 1376, height: 1032)] {
            let card = InfoGeometry.card(in: size, top: 32, bottom: 20, trailing: 0)!
            precondition(card.minX > size.width * 0.45 && card.maxX < size.width && card.height > 450 && card.maxY < size.height - 60)
            let rest = ViewerFit(screen: size, top: 0, bottom: size.height).frame(ratio: 1.5)
            let g = InfoGeometry(screen: size, safeTop: 24, rest: rest, ratio: 1.5, card: card)
            precondition(g.infoFrame == card && g.photo == rest && g.page(1) == PageFit() && g.infoOffset(1) == .zero)
            for p: CGFloat in [0, 0.4, 1] { precondition(abs(g.progress(infoOffset: g.infoOffset(p)) - p) < 0.001) }
        }
        print("Passed info beside the photo checks")
    }

    static func checkStage() {
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.001 }
        func near(_ a: CGRect, _ b: CGRect) -> Bool { near(a.minX, b.minX) && near(a.minY, b.minY) && near(a.width, b.width) && near(a.height, b.height) }
        for size in [CGSize(width: 375, height: 667), CGSize(width: 402, height: 874), CGSize(width: 440, height: 956)] {
            for ratio: CGFloat in [0.46, 9.0 / 16, 0.75, 1, 4.0 / 3, 3] {
                let rest = ViewerFit(screen: size, top: 106, bottom: size.height - 126).frame(ratio: ratio)
                let g = InfoGeometry(screen: size, safeTop: 62, rest: rest, ratio: ratio)
                precondition(g.page(0) == PageFit() && near(g.page(1).apply(rest, in: size), g.photo))
                // the photo never leaves a gap to the info, its edge follows the finger one to one
                precondition(g.photo.maxY >= g.panel - 0.001 || g.photo.minY >= 62 - 0.001)
                precondition(near(g.panelOffset(g.progress(from: 0, dragged: -120)), g.travel - 120))
                precondition(near(g.panelOffset(g.progress(from: 1, dragged: 90)), 90))
                for p: CGFloat in [0, 0.3, 1] { precondition(near(g.progress(panelOffset: g.panelOffset(p)), p)) }
                precondition(g.progress(from: 0, dragged: 50) == 0)
                let over = g.progress(from: 1, dragged: -100)
                precondition(over > 1 && over < 1.1)
                // detents: a flick decides, else the half the info is heading for
                precondition(g.opens(at: 0.05, velocity: -400) && !g.opens(at: 0.95, velocity: 400))
                precondition(g.opens(at: 0.6, velocity: 0) && !g.opens(at: 0.4, velocity: 0) && g.opens(at: 0.45, velocity: -250))

                let start = CGPoint(x: 90, y: size.height * 0.6)
                for edge in [false, true] {
                    let d = DismissDrag(screen: size, start: start, edge: edge)
                    precondition(near(d.transform(.zero).scale, 1) && near(d.transform(.zero).offset.width, 0))
                    precondition(d.black(.zero) == 1 && d.black(CGSize(width: 0, height: 200)) == 0)
                    let t = CGSize(width: 60, height: 220)
                    // the touched spot of the photo stays under the finger
                    let spot = d.transform(t).apply(CGRect(x: start.x, y: start.y, width: 0, height: 0), in: size)
                    precondition(near(spot.minX, start.x + 60) && near(spot.minY, start.y + 220))
                }
                let down = DismissDrag(screen: size, start: start)
                precondition(down.closes(CGSize(width: 0, height: 130), velocity: .zero))
                precondition(down.closes(CGSize(width: 0, height: 40), velocity: CGPoint(x: 0, y: 900)))
                precondition(!down.closes(CGSize(width: 0, height: 50), velocity: .zero))
                precondition(!down.closes(CGSize(width: 0, height: 300), velocity: CGPoint(x: 0, y: -400)))
                let side = DismissDrag(screen: size, start: CGPoint(x: 2, y: 300), edge: true)
                precondition(side.closes(CGSize(width: size.width * 0.5, height: 0), velocity: .zero))
                precondition(side.closes(CGSize(width: 40, height: 0), velocity: CGPoint(x: 900, y: 0)))
                precondition(!side.closes(CGSize(width: 40, height: 0), velocity: .zero))

                // caught in mid-flight: the page takes over exactly where the photo is, and stays under the finger
                let flying = CGRect(x: 120, y: 260, width: rest.width * 0.5, height: rest.height * 0.5)
                let base = PageFit.placing(rest, at: flying, in: size)
                precondition(near(base.apply(rest, in: size), flying))
                let caught = DismissDrag(screen: size, start: CGPoint(x: 150, y: 300), base: base)
                precondition(near(caught.transform(.zero).apply(rest, in: size), flying))
                let a = PageFit(scale: 1.2, offset: CGSize(width: 5, height: -40)), b = PageFit(scale: 0.8, offset: CGSize(width: 30, height: 90))
                precondition(near(a.then(b).apply(rest, in: size), b.apply(a.apply(rest, in: size), in: size)))
            }
        }
        precondition(SpringSpeed.unit(-800, over: -400) == 2 && SpringSpeed.unit(500, over: 0) == 0)
        precondition(SpringSpeed.unit(CGPoint(x: 0, y: 600), from: .zero, to: CGPoint(x: 0, y: 300)) == 2)
        precondition(SpringSpeed.unit(CGPoint(x: 500, y: 0), from: .zero, to: CGPoint(x: 0, y: 300)) == 0)
        print("Passed info detent, dismissal and mid-flight checks")
    }

    static func checkTilt() {
        var c = TiltCamera()
        for _ in 0..<30 { c.turn(rateX: 0, rateY: 0.4, dt: 1.0 / 60) }
        precondition(c.x > 0.4 && c.x <= 1 && c.y == 0)
        for _ in 0..<600 { c.turn(rateX: 0, rateY: 9, dt: 1.0 / 60) }
        precondition(c.x <= 1)
        for _ in 0..<900 { c.turn(rateX: 0, rateY: 0, dt: 1.0 / 60) }
        precondition(abs(c.x) < 0.02)

        // a scene wakes up once, looks around, then only drifts; the held finger moves it and lets it swing back
        var s = SpatialCamera(still: false), before = 0.0, most = 0.0
        for i in 0..<600 {
            s.step(dt: 1.0 / 60, finger: nil)
            precondition(s.sweep >= before && abs(s.x) <= 1 && abs(s.y) <= 1)
            before = s.sweep
            if i > 24 && i < 180 { most = max(most, abs(s.x)) }
        }
        precondition(s.sweep == 1 && most > 0.3 && abs(s.x) < 0.25)
        for _ in 0..<60 { s.step(dt: 1.0 / 60, finger: (0.5, 0)) }
        precondition(s.x > 0.8)
        for _ in 0..<180 { s.step(dt: 1.0 / 60, finger: nil) }
        precondition(abs(s.x) < 0.25)
        // Reduce Motion: there at once, and only the finger moves it
        var r = SpatialCamera(still: true)
        for _ in 0..<120 { r.step(dt: 1.0 / 60, rate: (3, 3), finger: nil); precondition(r.sweep == 1 && r.x == 0 && r.y == 0) }
        for _ in 0..<60 { r.step(dt: 1.0 / 60, finger: (-0.5, 0.2)) }
        precondition(r.x < -0.9 && r.y > 0.3)
        print("Passed tilt and spatial camera checks")
        // the mosaic: every item has its place, none lies on another, and a row knows its items
        for cols in 3...11 {
            for count in 0..<140 {
                let m = Mosaic(cols: cols, count: count)
                var taken = Set<Int>()
                for i in 0..<count {
                    let p = m.place(i)
                    for x in p.col..<p.col + p.span {
                        for y in p.row..<p.row + p.span {
                            precondition(x < cols && y < m.rows && taken.insert(y * cols + x).inserted, "\(cols) \(count) \(i)")
                            precondition(m.items(y...y)!.contains(i))
                        }
                    }
                }
                precondition(taken.isEmpty || taken.max()! / cols == m.rows - 1)
            }
        }
        precondition(Mosaic(cols: 3, count: 12).place(0).span == 2 && Mosaic(cols: 3, count: 2).place(0).span == 1)
        print("Passed mosaic checks")
    }
}
