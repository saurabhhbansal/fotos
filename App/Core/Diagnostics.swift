import Foundation
import MetricKit

/// What iOS tells the app about itself, usually the day after: where it hung or crashed (with places in the code) and what it used.
/// All of it stays on this iPhone unless the person shares or sends it. The reports lie as JSON in Application Support/diagnose/ with a line in the log for each;
/// `ProblemReport` takes them from there (`LogText.report`).
final class Diagnostics: NSObject, MXMetricManagerSubscriber, Sendable {
    static let shared = Diagnostics()
    static let folder = URL.applicationSupportDirectory.appending(path: "diagnose")
    /// Older reports make room
    private static let kept = 30
    /// The names of the files: they sort by age
    private static let stamp: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"; return f
    }()
    /// When the report in such a file ends
    static func date(of file: URL) -> Date? { stamp.date(from: String(file.lastPathComponent.prefix(15))) }

    func start() {
        let iOS = MXMetricManager.shared
        iOS.add(self)
        keep(iOS.pastDiagnosticPayloads)
        note(iOS.pastPayloads)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) { keep(payloads) }

    private func keep(_ all: [MXDiagnosticPayload]) {
        // iOS hands out the last days again at every start: each only once
        let key = "log.diagnostics", d = UserDefaults.standard
        let known = d.object(forKey: key) as? Date ?? .distantPast
        let reports = all.filter { $0.timeStampEnd > known }
        guard let newest = reports.map(\.timeStampEnd).max() else { return }
        d.set(newest, forKey: key)
        if let crash = reports.filter({ $0.crashDiagnostics?.isEmpty == false }).map(\.timeStampEnd).max() {
            Task { @MainActor in CrashAsk.shared.crashed(at: crash) }
        }
        let disk = FileManager.default
        try? disk.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        for report in reports {
            let file = "\(Self.stamp.string(from: report.timeStampEnd))-\(UUID().uuidString.prefix(4)).json"
            try? report.jsonRepresentation().write(to: Self.folder.appending(path: file))
            if let line = Self.summary(report) { PerfLog.mark("Report from iOS: \(line) → diagnose/\(file)") }
        }
        let names = (try? disk.contentsOfDirectory(atPath: Self.folder.path))?.sorted() ?? []
        for name in names.dropLast(Self.kept) { try? disk.removeItem(at: Self.folder.appending(path: name)) }
    }

    private static func summary(_ report: MXDiagnosticPayload) -> String? {
        let hangs = report.hangDiagnostics?.map { $0.hangDuration.converted(to: .seconds).value } ?? []
        let longest = hangs.max().map { " (longest \(String(format: "%.1f", $0)) s)" } ?? ""
        let found = [("hangs", hangs.count, longest),
                     ("crashes", report.crashDiagnostics?.count ?? 0, ""),
                     ("CPU overloads", report.cpuExceptionDiagnostics?.count ?? 0, ""),
                     ("disk write overloads", report.diskWriteExceptionDiagnostics?.count ?? 0, "")]
        let words = found.compactMap { what, count, more in count > 0 ? "\(count) \(what)\(more)" : nil }
        return words.isEmpty ? nil : words.joined(separator: ", ")
    }

    /// Once a day: what the app used. Only a line in the log on this iPhone, like everything here.
    func didReceive(_ payloads: [MXMetricPayload]) { note(payloads) }

    private func note(_ payloads: [MXMetricPayload]) {
        // iOS hands out the last days again at every start: each only once
        let key = "log.energy", d = UserDefaults.standard
        let known = d.object(forKey: key) as? Date ?? .distantPast
        let new = payloads.filter { $0.timeStampEnd > known }.sorted { $0.timeStampEnd < $1.timeStampEnd }
        guard let last = new.last else { return }
        d.set(last.timeStampEnd, forKey: key)   // first: whatever is in them, they are read once
        for p in new {
            var e = LogText.Energy()
            e.front = Self.value(p, "applicationTimeMetrics", "cumulativeForegroundTime", unit: UnitDuration.seconds)
            e.background = Self.value(p, "applicationTimeMetrics", "cumulativeBackgroundTime", unit: UnitDuration.seconds)
            e.cpu = Self.value(p, "cpuMetrics", "cumulativeCPUTime", unit: UnitDuration.seconds)
            e.gpu = Self.value(p, "gpuMetrics", "cumulativeGPUTime", unit: UnitDuration.seconds)
            func both(_ up: String, _ down: String) -> Double? {
                let parts = [up, down].compactMap { Self.value(p, "networkTransferMetrics", $0, unit: UnitInformationStorage.megabytes) }
                return parts.isEmpty ? nil : parts.reduce(0, +)
            }
            e.wifi = both("cumulativeWifiUpload", "cumulativeWifiDownload")
            e.cellular = both("cumulativeCellularUpload", "cumulativeCellularDownload")
            e.light = Self.value(p, "displayMetrics", "averagePixelLuminance", "averageMeasurement", unit: nil)
            if let line = LogText.energy(e) { PerfLog.mark("\(line) (version \(p.latestApplicationVersion))") }
        }
    }

    /// iOS 27 leaves out values that MetricKit's Swift interface says are always there; reading such a one the usual way ends the app
    /// (developer.apple.com/forums/thread/865420). So they are asked for by name.
    private static func value(_ p: NSObject, _ path: String..., unit: Unit?) -> Double? {
        var o: NSObject? = p
        for key in path {
            guard let now = o, now.responds(to: NSSelectorFromString(key)) else { return nil }
            o = now.value(forKey: key) as? NSObject
        }
        guard let m = o as? NSMeasurement else { return nil }
        guard let unit else { return m.doubleValue }
        return m.canBeConverted(to: unit) ? m.converting(to: unit).value : nil
    }
}
