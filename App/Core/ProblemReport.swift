import Contacts
import Photos
import SwiftUI
import UserNotifications

/// The text about a problem, to share as a file or to send (`ReportPage`): how the app stands, what iOS reported, and the log. Without
/// photos, names, places, addresses of files or keys: the app's own notes are written that way, and iOS' texts go through `LogText.clean`.
enum ProblemReport {
    struct Made: Sendable {
        let text: String
        /// A few words that are the same for the same crash
        let title: String
        /// The text as a file to share; nil if it could not be written
        let file: URL?
    }

    /// - Parameter limit: bytes; the oldest lines of the log make room
    @MainActor static func make(limit: Int = .max) async -> Made {
        let head = await state()
        await PerfLog.flush()
        let log = PerfLog.url, reports = Diagnostics.folder
        return await Task.detached(priority: .userInitiated) { () -> Made in
            let files = ((try? FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: nil)) ?? [])
                .sorted { $0.lastPathComponent < $1.lastPathComponent }.suffix(8)
            var fromSystem = "", crash: [String] = []
            for f in files {
                guard let d = try? Data(contentsOf: f) else { continue }
                let lines = LogText.report(d)
                if lines.isEmpty { continue }
                fromSystem += f.lastPathComponent.prefix(15) + "\n" + lines.joined(separator: "\n") + "\n"
                if let at = Diagnostics.date(of: f), Date().timeIntervalSince(at) < ReportRules.fresh, lines.contains(where: { $0.hasPrefix("CRASH") }) {
                    crash = lines
                }
            }
            let written = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            let text = ReportRules.compose(head: head, reports: fromSystem, log: written, limit: limit)
            #if DEBUG && targetEnvironment(simulator)
            try? Data(text.utf8).write(to: URL(fileURLWithPath: "/tmp/hr-shots/log.txt"))      // to look at after the tests
            #endif
            // two names: the shortened one to send must not take the place of the whole one that About Fotos shares
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(limit == .max ? "Fotos Log.txt" : "Fotos Report.txt")
            let shared: URL? = (try? Data(text.utf8).write(to: file, options: .atomic)) == nil ? nil : file
            return Made(text: text, title: ReportRules.title(crash: crash, log: written), file: shared)
        }.value
    }

    @MainActor private static func state() async -> String {
        func yes(_ b: Bool) -> String { b ? "yes" : "no" }
        func size(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
        var out: [String] = []
        func say(_ name: String, _ value: Any?) { out.append("\(name): \(value.map { "\($0)" } ?? "–")") }

        var sys = utsname(); uname(&sys)
        let model = withUnsafeBytes(of: &sys.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let p = ProcessInfo.processInfo, d = UserDefaults.standard
        out.append("== Fotos \(AppInfo.version) (\(AppInfo.build)) · \(Date().formatted(.iso8601))")
        say("device", "\(model), \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)")
        let free = try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        say("free space", free.map { size($0) })
        say("memory", "\(PerfLog.memory) of \(p.physicalMemory / 1_048_576) MB")
        say("low power mode", yes(p.isLowPowerModeEnabled))
        say("running for", "\(Int(p.systemUptime / 3600)) h since the restart")

        out.append("\n== Allowed")
        let photos = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        say("photos", photos == .authorized ? "all" : photos == .limited ? "some" : photos == .notDetermined ? "not asked" : "no")
        let notes = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        say("notifications", notes == .authorized ? "yes" : notes == .notDetermined ? "not asked" : "no")
        say("contacts", yes(CNContactStore.authorizationStatus(for: .contacts) == .authorized))
        let refresh = UIApplication.shared.backgroundRefreshStatus
        say("background refresh", refresh == .available ? "yes" : refresh == .denied ? "no" : "restricted")

        out.append("\n== Drime")
        let drime = DrimeConnection.shared, net = Connectivity.shared
        say("connected", drime.connected ? (drime.signedIn ? "yes, signed in" : "yes, with a token") : drime.needsReconnect ? "has to sign in again" : "no")
        say("network", net.serverOffline ? "none" : "\(net.onWiFi ? "Wi-Fi" : "mobile")\(net.expensive ? ", metered" : "")\(net.constrained ? ", low data" : "")")

        out.append("\n== Library")
        let c = PhotoIndex.shared.counts
        say("ready", yes(PhotoIndex.shared.ready))
        say("items", "\(c.photos) photos, \(c.videos) videos; \(c.drimeFiles) files in Drime")

        out.append("\n== Backup")
        let b = BackupEngine.shared
        say("switched on", "\(yes(b.enabled)), asked \(yes(b.consented)), Wi-Fi only \(yes(b.wifiOnly)), charging only \(yes(b.chargingOnly))")
        say("backs up", b.scope.isOnly ? "only \(b.scope.picks.count) chosen albums" : "everything but \(b.scope.picks.count) albums")
        say("stands", b.shortState)
        if case .failed(let why) = b.phase { say("stopped by", LogText.clean(why)) }
        for (kind, all) in Dictionary(grouping: BackupIssues.shared.all.values, by: \.kind.rawValue).sorted(by: { $0.key < $1.key }) {
            let why = Dictionary(grouping: all, by: { LogText.clean($0.reason) }).max { $0.value.count < $1.value.count }?.key ?? ""
            say("not backed up (\(kind))", "\(all.count), mostly: \(why)")
        }
        for e in BackgroundHistory.shared.entries.prefix(12) {
            out.append("  \(e.date.formatted(.iso8601)) \(e.kind), \(e.saved ?? 0) saved, \(e.seconds ?? 0) s")
        }

        out.append("\n== Everything else")
        let o = OptimizeStorage.shared
        say("optimize", "\(yes(o.auto)), \(o.ready.count) ready (\(size(o.readyBytes)))")
        say("search & people", "\(VisionIndexer.shared.shortState), \(FaceStore.usesApple ? "Apple's" : "own") face grouping")
        say("AI assistants", yes(AgentCenter.inUse))
        #if !APPSTORE
        say("newer version", UpdateCheck.shared.newer?.name ?? "none known")
        #endif
        let store = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Drime")
        for f in ["library.sqlite", "analysis.sqlite", "faces.sqlite", "faces-apple.sqlite"] {
            if let n = try? store.appendingPathComponent(f).resourceValues(forKeys: [.fileSizeKey]).fileSize { say(f, size(Int64(n))) }
        }
        say("last screen", d.string(forKey: "log.screen"))
        return out.joined(separator: "\n") + "\n"
    }
}
