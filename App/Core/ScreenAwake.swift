import UIKit

/// Keeps the screen on while something needs the app in front. Everybody holds a reason of their own: the switch in iOS is one for all,
/// and whoever put back "what it was before" could leave it on for good, or turn it off for somebody else.
@MainActor
enum ScreenAwake {
    enum Reason { case work, memory, video, share, album, save, server, move }
    private static var reasons = Set<Reason>()
    private static var watching = false

    static func set(_ r: Reason, _ on: Bool) {
        watch()
        if on { reasons.insert(r) } else { reasons.remove(r) }
        apply()
    }
    static func apply() {
        let on = !reasons.isEmpty
        if UIApplication.shared.isIdleTimerDisabled != on { UIApplication.shared.isIdleTimerDisabled = on }
    }

    static var plugged: Bool {
        UIDevice.current.isBatteryMonitoringEnabled = true
        return UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
    }

    /// On or off the charger, or back in front: what a backup may do with the screen is another answer now.
    private static func watch() {
        guard !watching else { return }
        watching = true
        for n in [UIDevice.batteryStateDidChangeNotification, UIApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { BackupEngine.shared.keepAwake(); AgentServerScreen.look() }
            }
        }
    }
}

/// The page "On This iPhone": a locked screen ends the assistants' server. On the charger the screen stays on as long as the page is open,
/// on battery only while assistants really ask for something.
@MainActor
enum AgentServerScreen {
    static let rest: TimeInterval = 5 * 60
    private static var open = false
    private static var asked = Date.distantPast
    private static var timer: Task<Void, Never>?

    static func page(_ on: Bool) { open = on; asked = Date(); look() }
    static func request() { asked = Date(); if open, timer == nil { look() } }

    static func look() {
        timer?.cancel(); timer = nil
        let left = rest - Date().timeIntervalSince(asked)
        ScreenAwake.set(.server, open && (ScreenAwake.plugged || left > 0))
        guard open, !ScreenAwake.plugged, left > 0 else { return }
        timer = Task {
            try? await Task.sleep(for: .seconds(left + 1))
            if !Task.isCancelled { timer = nil; look() }
        }
    }
}
