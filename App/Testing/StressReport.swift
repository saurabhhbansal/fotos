import UIKit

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
    /// Of the hang going on: seconds the main thread waited for something (a lock, a file, another process), and where it stood
    nonisolated(unsafe) private static var waited = 0.0
    /// Seconds it stood still for the Mac's disk (the simulator's own files being read in)
    nonisolated(unsafe) private static var disk = 0.0
    nonisolated(unsafe) private static var stacks: [[String]] = []
    /// The app was in the background until then (distantFuture: it still is). iOS puts it to sleep there, that is not a hang.
    nonisolated(unsafe) private static var away = Date.distantPast

    static func begin() {
        guard ProcessInfo.processInfo.environment["HR_STRESS"] == "1" else { return }
        for (name, there) in [(UIApplication.didEnterBackgroundNotification, true), (UIApplication.willEnterForegroundNotification, false)] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in lock.withLock { away = there ? .distantFuture : Date() } }
        }
        PerfLog.onHang = { ms, busy, what in
            lock.withLock {
                if away > Date(timeIntervalSinceNow: -ms / 1000) { gap = 0; waited = 0; disk = 0; stacks = []; return }
                // own: it worked or waited. The rest of the time it wanted to run and the Mac gave it no processor.
                hangs.append(["ms": Int(ms), "own": Int(min(ms, busy + waited * 1000)), "busy": Int(busy), "waited": Int(waited * 1000), "disk": Int(disk * 1000),
                              "stalled": Int(gap * 1000), "what": what, "at": Date().timeIntervalSince1970, "stacks": ms > 1500 ? stacks : []])
                gap = 0; waited = 0; disk = 0; stacks = []
            }
        }
        Thread.detachNewThread {
            let frames = UnsafeMutablePointer<UInt>.allocate(capacity: 64)
            var last = Date(), hang: Date?
            while true {
                Thread.sleep(forTimeInterval: 0.03)
                let now = Date(), passed = now.timeIntervalSince(last)
                last = now
                guard let since = PerfLog.blocked else { hang = nil; continue }
                if hang != since { hang = since; lock.withLock { waited = 0; disk = 0; stacks = [] } }
                let state = runState(), waits = state != TH_STATE_RUNNING
                lock.withLock { if state == TH_STATE_UNINTERRUPTIBLE { disk += passed } else if waits { waited += passed } }
                // after 1, 3, 5 … seconds
                let n = lock.withLock { stacks.filter { $0.first != "another thread" }.count }
                if now.timeIntervalSince(since) > Double(2 * n + 1), n < 8 {
                    let s = [state == TH_STATE_UNINTERRUPTIBLE ? "disk" : waits ? "waiting" : "running"] + names(frames, stack(of: PerfLog.mainThread, into: frames))
                    lock.withLock { stacks.append(s) }
                    // a long wait: who holds what it waits for?
                    if n == 1, waits {
                        for o in others(frames) { lock.withLock { stacks.append(["another thread"] + o) } }
                    }
                }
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
    private static func runState() -> Int32 {
        var info = thread_basic_info(), n = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { thread_info(PerfLog.mainThread, thread_flavor_t(THREAD_BASIC_INFO), $0, &n) }
        }
        return ok == KERN_SUCCESS ? info.run_state : TH_STATE_RUNNING
    }
    /// Where the other threads of the app are, without those that have nothing to do
    private static func others(_ frames: UnsafeMutablePointer<UInt>) -> [[String]] {
        var list: thread_act_array_t?, n = mach_msg_type_number_t(0), all: [[String]] = []
        guard task_threads(mach_task_self_, &list, &n) == KERN_SUCCESS, let list else { return [] }
        let me = mach_thread_self()
        for i in 0..<Int(n) {
            let t = list[i]
            if t != me, t != PerfLog.mainThread {
                let s = names(frames, stack(of: t, into: frames))
                if s.count > 3, !s[0].contains("workq_kernreturn") { all.append(Array(s.prefix(30))) }
            }
            mach_port_deallocate(mach_task_self_, t)
        }
        mach_port_deallocate(mach_task_self_, me)
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(n) * MemoryLayout<thread_t>.stride))
        return Array(all.prefix(40))
    }
    /// A thread's return addresses. It is stopped for a moment and may hold any lock: nothing here may ask for memory.
    private static func stack(of t: thread_t, into frames: UnsafeMutablePointer<UInt>) -> Int {
        #if arch(arm64)
        var state = arm_thread_state64_t(), n = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        var pair: (UInt, UInt) = (0, 0), got: vm_size_t = 0, count = 0
        guard thread_suspend(t) == KERN_SUCCESS else { return 0 }
        let ok = withUnsafeMutablePointer(to: &state) { p in
            p.withMemoryRebound(to: natural_t.self, capacity: Int(n)) { thread_get_state(t, thread_state_flavor_t(ARM_THREAD_STATE64), $0, &n) }
        }
        if ok == KERN_SUCCESS {
            frames[0] = UInt(state.__pc); count = 1
            var fp = UInt(state.__fp)
            while count < 64, fp != 0, fp % 8 == 0 {
                let read = withUnsafeMutablePointer(to: &pair) { vm_read_overwrite(mach_task_self_, vm_address_t(fp), 16, vm_address_t(UInt(bitPattern: $0)), &got) }
                guard read == KERN_SUCCESS, pair.0 > fp || pair.0 == 0 else { break }
                frames[count] = pair.1 & 0x7FFF_FFFF_FFFF; count += 1
                fp = pair.0
            }
        }
        thread_resume(t)
        return count
        #else
        return 0
        #endif
    }
    private static func names(_ frames: UnsafeMutablePointer<UInt>, _ n: Int) -> [String] {
        (0..<n).map { i in
            var info = Dl_info()
            guard dladdr(UnsafeRawPointer(bitPattern: frames[i]), &info) != 0 else { return "?" }
            let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
            return "\(image) \(info.dli_sname.map { String(cString: $0) } ?? "?")"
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
