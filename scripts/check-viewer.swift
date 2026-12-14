import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Compile alongside ViewerFit.swift, LibraryScrollState.swift and ShareProgress.swift. Runs without a simulator.
@main
enum CheckViewer {
    @MainActor static func main() {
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
        for muted in [true, false] {
            precondition(!PlaybackInput.muted(after: 0.6, from: 0.5, wasMuted: muted))
            precondition(!PlaybackInput.muted(after: 0.1, from: 0, wasMuted: muted))
            precondition(PlaybackInput.muted(after: 0.4, from: 0.5, wasMuted: muted) == muted)
            precondition(PlaybackInput.muted(after: 0.5, from: 0.5, wasMuted: muted) == muted)
            precondition(PlaybackInput.muted(after: 0, from: 0.1, wasMuted: muted))
        }
        print("Passed variable speed scrubbing and volume change checks")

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
}
