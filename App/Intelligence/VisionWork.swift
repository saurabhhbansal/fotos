import Foundation

/// The one place Vision (and the picture models that run with it) works: a queue of its own, one job after the other.
///
/// Vision's `perform` is synchronous and waits for its own Dispatch work. On Swift's shared thread pool (one thread per
/// core) two or three of them at once use up every thread while the work they wait for needs one – the app then freezes
/// for good. That happened when Collections checked its covers for text while new photos were being analysed.
/// Never call Vision from `Task`/`Task.detached`; use `VisionWork.run`.
enum VisionWork {
    /// The queue's own priority is the lowest one it runs at; each job brings its own.
    private static let queue = DispatchQueue(label: "org.homeroll.drime.vision", qos: .background)

    /// `qos`: `.background` for the analysis on battery with the app open, `.userInitiated` when someone waits for it.
    static func run<T: Sendable>(_ qos: DispatchQoS = .utility, _ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in
            queue.async(qos: qos, flags: .enforceQoS) { autoreleasepool { c.resume(returning: work()) } }
        }
    }
}
