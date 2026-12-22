import Foundation

/// The one place Vision (and the picture models that run with it) works: a queue of its own, one job after the other.
///
/// Vision's `perform` is synchronous and waits for its own Dispatch work. On Swift's shared thread pool (one thread per
/// core) two or three of them at once use up every thread while the work they wait for needs one – the app then freezes
/// for good. That happened when Collections checked its covers for text while new photos were being analysed.
/// Never call Vision from `Task`/`Task.detached`; use `VisionWork.run`.
enum VisionWork {
    private static let queue = DispatchQueue(label: "org.homeroll.drime.vision", qos: .utility)

    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in
            queue.async { autoreleasepool { c.resume(returning: work()) } }
        }
    }
}
