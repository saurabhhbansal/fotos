import SwiftUI

/// Whether to ask for a report after a crash. Two things tell of one: the last run ended while the app was in use (`PerfLog`, at the
/// next start) and iOS' own report, also of a crash in the background, which can come later (`Diagnostics`).
@MainActor @Observable
final class CrashAsk {
    static let shared = CrashAsk()
    /// The setting (About Fotos); on until switched off
    static let setting = "report.afterCrash"
    private static let askedLast = "report.asked"
    /// A crash is waiting to be asked about
    private(set) var due = false

    func crashed(at: Date = .now) {
        #if DEBUG
        // tests and Xcode end the app while it is in use all the time
        guard ProcessInfo.processInfo.environment["HR_TEST_CRASH_ASK"] != nil else { return }
        #endif
        let d = UserDefaults.standard
        guard d.object(forKey: Self.setting) as? Bool ?? true, ReportRules.asks(crashed: at, asked: d.object(forKey: Self.askedLast) as? Date) else { return }
        due = true
    }

    /// The page is on screen
    func asked() {
        UserDefaults.standard.set(Date(), forKey: Self.askedLast)
        due = false
    }
}
