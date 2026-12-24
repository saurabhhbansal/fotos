import Foundation

/// Counts how many of a kind exist: after leaving the editor or the viewer nothing of it may stay behind.
final class Alive {
    #if DEBUG
    private static let lock = NSLock()
    nonisolated(unsafe) private static var counts: [String: Int] = [:]
    static var now: [String: Int] { lock.withLock { counts } }
    private let name: String
    init(_ name: String) { self.name = name; Self.lock.withLock { Self.counts[name, default: 0] += 1 } }
    deinit { Self.lock.withLock { Self.counts[name, default: 0] -= 1 } }
    #else
    init(_ name: StaticString) {}
    #endif
}

#if DEBUG && targetEnvironment(simulator)
/// For `StressTests`: twice a second a file says how much memory the app uses, how long the main thread was blocked, and what is alive.
enum StressReport {
    static let file = "/tmp/hr-stress.json"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var gap = 0.0
    nonisolated(unsafe) private static var hangs: [[String: Any]] = []

    static func begin() {
        guard ProcessInfo.processInfo.environment["HR_STRESS"] == "1" else { return }
        PerfLog.onHang = { ms, busy, what in
            lock.withLock {
                // this file's own thread stood still as well: the whole Mac was short of time, not the app
                hangs.append(["ms": Int(ms), "busy": Int(busy), "stalled": Int(gap * 1000), "what": what, "at": Date().timeIntervalSince1970])
                gap = 0
            }
        }
        Thread.detachNewThread {
            var peak = 0, last = Date()
            while true {
                let late = Date().timeIntervalSince(last) - 0.5
                last = Date()
                lock.withLock { gap = max(gap, late) }
                let mb = memory(); peak = max(peak, mb)
                let j: [String: Any] = ["at": Date().timeIntervalSince1970, "pid": Int(getpid()), "memory": mb, "peak": peak, "alive": Alive.now,
                                        "blocked": PerfLog.blocked.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0, "hangs": lock.withLock { hangs }]
                if let d = try? JSONSerialization.data(withJSONObject: j) { try? d.write(to: URL(fileURLWithPath: file), options: .atomic) }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
    }
    /// What iOS counts against the app, in MB
    private static func memory() -> Int {
        var info = task_vm_info_data_t(), n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) }
        }
        return ok == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : 0
    }
}
#endif
