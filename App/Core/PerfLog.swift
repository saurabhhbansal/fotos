import Foundation
import UIKit
import QuartzCore

/// Leistungsprotokoll – läuft auch in der installierten App, damit Ruckeln auf dem echten iPhone messbar ist:
/// Hänger des Hauptthreads ab 250 ms und Ruckler beim Scrollen/Zoomen (zu spät gezeichnete Bilder, „Hitches“).
/// What the app notes about its own work (`Log.note`, without anything personal), how the last run ended, memory and heat too.
/// Datei in Application Support/leistung.log; `ProblemReport` makes the file from it that can be sent (menu → About Fotos).
enum PerfLog {
    static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("leistung.log")
    private static let t0 = Date()
    private static let queue = DispatchQueue(label: "perflog", qos: .utility)
    /// Was gerade zu sehen ist / passiert (vom Hauptthread gesetzt, vom Wächter gelesen)
    nonisolated(unsafe) private static var screen = "Start"
    nonisolated(unsafe) private static var activity = ""
    /// Stress tests listen here
    nonisolated(unsafe) static var onHang: ((_ ms: Double, _ busy: Double, _ what: String) -> Void)?
    /// The main thread has not answered since then
    nonisolated(unsafe) private(set) static var blocked: Date?

    /// How often the main thread is asked whether it still answers. A person's iPhone: once a second, which costs next to nothing and
    /// still sees every freeze somebody waits for (iOS reports the short ones itself, `Diagnostics`). Test builds: all from 250 ms on.
    #if DEBUG
    private static let pause = 0.05, restsAway = false
    #else
    private static let pause = 1.0, restsAway = true
    #endif
    /// In the background nobody waits for the main thread: the watcher sleeps until the app is back (`restsAway`)
    nonisolated(unsafe) private static var away = false
    private static let back = DispatchSemaphore(value: 0)

    @MainActor static func start() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = t0
        mainThread = mach_thread_self()
        queue.async { trim() }
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))"
        var sys = utsname(); uname(&sys)
        let model = withUnsafeBytes(of: &sys.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        write("=== Start \(Date().formatted(.dateTime.day().month().hour().minute().locale(Locale(identifier: "en_GB")))) · \(model) · iOS \(UIDevice.current.systemVersion) · App \(version) ===")
        // still in front when it ended: nobody closes an app like that. Crashed, or ended by iOS (too much memory, not answering)
        let d = UserDefaults.standard
        if d.bool(forKey: "log.front") {
            write("!!! The last run ended while the app was in front: \(d.string(forKey: "log.screen") ?? "?")")
            // not asked about when the app is another one since then: an update installed over the running app ends it like that
            // (a real crash before an update is still in iOS' own report)
            if d.string(forKey: "log.version") == version { CrashAsk.shared.crashed() }
        }
        d.set(version, forKey: "log.version")
        d.set(false, forKey: "log.front")
        Log.also = { mark(LogText.clean($0)) }
        watch()
        Thread.detachNewThread {
            Thread.current.name = "Hang watcher"
            while true {
                if away { back.wait(); continue }
                let sem = DispatchSemaphore(value: 0)
                let start = Date(), worked = cpu()
                DispatchQueue.main.async { sem.signal() }
                if sem.wait(timeout: .now() + 0.25) == .timedOut {
                    blocked = start
                    sem.wait()
                    blocked = nil
                    let ms = Date().timeIntervalSince(start) * 1000
                    // nicht im Hintergrund zählen (iOS friert die App dort ein)
                    if ms < 30_000 { 
                        // busy itself (its own work) or only waiting for something else?
                        let busy = (cpu() - worked) * 1000
                        line(String(format: "HANG %.0f ms (busy %.0f ms)", ms, busy))
                        onHang?(ms, busy, activity.isEmpty ? screen : "\(screen), \(activity)")
                    }
                }
                Thread.sleep(forTimeInterval: pause)
            }
        }
    }

    nonisolated(unsafe) private(set) static var mainThread: thread_act_t = 0
    /// Seconds the main thread has worked so far
    private static func cpu() -> Double {
        var info = thread_basic_info(), n = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { thread_info(mainThread, thread_flavor_t(THREAD_BASIC_INFO), $0, &n) }
        }
        guard ok == KERN_SUCCESS else { return 0 }
        return Double(info.user_time.seconds + info.system_time.seconds) + Double(info.user_time.microseconds + info.system_time.microseconds) / 1e6
    }

    static func setScreen(_ s: String) { screen = s; UserDefaults.standard.set(s, forKey: "log.screen") }
    static func mark(_ s: String) { line(s) }

    /// Memory of the app in MB, as iOS counts it
    static var memory: Int {
        var info = task_vm_info_data_t(), n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) }
        }
        return ok == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : 0
    }

    /// Front and background, too little memory, heat, and the last words of a crash that has any
    @MainActor private static func watch() {
        let c = NotificationCenter.default, d = UserDefaults.standard
        func on(_ name: Notification.Name, _ work: @escaping () -> Void) { c.addObserver(forName: name, object: nil, queue: .main) { _ in work() } }
        on(UIApplication.didBecomeActiveNotification) { d.set(true, forKey: "log.front"); mark("in front · \(memory) MB") }
        on(UIApplication.willEnterForegroundNotification) { if away { away = false; back.signal() } }
        // in the app switcher, or under a question of iOS: swiping the app away there is no crash
        on(UIApplication.willResignActiveNotification) { d.set(false, forKey: "log.front") }
        on(UIApplication.didEnterBackgroundNotification) { away = restsAway; d.set(false, forKey: "log.front"); mark("in the background · \(memory) MB") }
        on(UIApplication.willTerminateNotification) { d.set(false, forKey: "log.front") }
        on(UIApplication.didReceiveMemoryWarningNotification) { mark("MEMORY LOW · \(memory) MB") }
        on(ProcessInfo.thermalStateDidChangeNotification) {
            let s = ProcessInfo.processInfo.thermalState
            mark("heat: \(s == .nominal ? "none" : s == .fair ? "a little" : s == .serious ? "HOT" : "VERY HOT")")
        }
        NSSetUncaughtExceptionHandler { e in
            let stack = e.callStackSymbols.prefix(24).map { "    " + $0.split(separator: " ", omittingEmptySubsequences: true).dropFirst().joined(separator: " ") }
            PerfLog.now((["!!! EXCEPTION \(e.name.rawValue): \(LogText.clean(e.reason ?? ""))"] + stack).joined(separator: "\n"))
        }
    }

    private static func line(_ s: String) {
        let ctx = activity.isEmpty ? screen : "\(screen), \(activity)"
        let now = Date()
        write("\(clock.string(from: now)) \(String(format: "%7.2fs", now.timeIntervalSince(t0))) \(s) · \(ctx)")
    }
    /// The time of day: someone who reports a problem knows when it was
    private static let clock: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "d MMM HH:mm:ss"; return f
    }()

    nonisolated(unsafe) private static var written = 0
    private static func write(_ s: String) {
        queue.async {
            now(s)
            written += s.utf8.count
            if written > 300_000 { written = 0; trim() }
        }
    }
    /// At once, on the thread that is ending
    private static func now(_ s: String) {
        let d = Data((s + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(d); try? h.close() }
        else { try? d.write(to: url) }
    }
    /// Everything noted so far is in the file
    static func flush() async { await withCheckedContinuation { c in queue.async { c.resume() } } }

    /// Datei klein halten: über 800 KB nur die letzten 500 KB behalten.
    private static func trim() {
        guard let d = try? Data(contentsOf: url), d.count > 800_000 else { return }
        var tail = d.suffix(500_000)
        if let nl = tail.firstIndex(of: 10) { tail = tail[(nl + 1)...] }
        try? Data(tail).write(to: url)
    }

    // MARK: Ruckler-Messung

    @MainActor private static let meter = HitchMeter()
    /// Scrollen/Zoomen beginnt (`what` erscheint im Protokoll).
    @MainActor static func motionBegan(_ what: String) {
        activity = what
        meter.begin(what)
    }
    @MainActor static func motionEnded() {
        if let r = meter.end() { line(r) }
        activity = ""
    }
}

/// Misst, wie viele Bilder beim Scrollen zu spät kamen (wie Apples „Hitch-Rate“ in ms pro Sekunde).
@MainActor
private final class HitchMeter: NSObject {
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var started: CFTimeInterval = 0
    private var hitch: CFTimeInterval = 0
    private var longest: CFTimeInterval = 0
    private var frames = 0
    private var what = ""

    func begin(_ w: String) {
        what = w
        // it asks for up to 120 pictures a second: not while the iPhone saves power
        guard link == nil, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        hitch = 0; longest = 0; frames = 0; last = 0
        started = CACurrentMediaTime()
        let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
    }

    @objc private func tick(_ l: CADisplayLink) {
        defer { last = l.timestamp }
        guard last > 0 else { return }
        let dt = l.timestamp - last, frame = l.targetTimestamp - l.timestamp
        frames += 1
        longest = max(longest, dt)
        if frame > 0, dt > frame * 1.5 { hitch += dt - frame }
    }

    func end() -> String? {
        guard let l = link else { return nil }
        l.invalidate(); link = nil
        let dur = CACurrentMediaTime() - started
        guard dur > 0.3, frames > 10 else { return nil }
        let rate = hitch * 1000 / dur
        // unter 5 ms/s merkt man nichts (Apple: „gut“) – dann nur kurz
        return String(format: "%@ %.1f s · hitches %.0f ms/s · longest frame %.0f ms%@", what, dur, rate, longest * 1000,
                      rate >= 10 ? " · JERKY" : "")
    }
}
