import Foundation
import MetricKit

/// Hänger- und Absturzberichte von iOS (MetricKit) – mit Codestellen, nur auf dem Gerät, ohne Cloud.
/// iOS liefert sie beim nächsten Start der App; sie landen als JSON in Application Support/diagnose/ und als
/// Kurzzeile in `leistung.log`; `ProblemReport` liest sie von dort (`LogText.report`). So lässt sich sehen, was z. B. einen 5-Sekunden-Hänger verursacht hat.
final class Diagnostics: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {   // ohne veränderlichen Zustand
    static let shared = Diagnostics()

    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("diagnose")
    }

    func start() {
        MXMetricManager.shared.add(self)
        store(MXMetricManager.shared.pastDiagnosticPayloads)
        note(MXMetricManager.shared.pastPayloads)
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

    func didReceive(_ payloads: [MXDiagnosticPayload]) { store(payloads) }

    private func store(_ payloads: [MXDiagnosticPayload]) {
        guard !payloads.isEmpty else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        for p in payloads {
            let name = "\(f.string(from: p.timeStampEnd))-\(UUID().uuidString.prefix(4)).json"
            try? p.jsonRepresentation().write(to: Self.folder.appendingPathComponent(name))
            var parts: [String] = []
            if let h = p.hangDiagnostics, !h.isEmpty {
                let longest = h.map { $0.hangDuration.converted(to: .seconds).value }.max() ?? 0
                parts.append("\(h.count) hangs (longest \(String(format: "%.1f", longest)) s)")
            }
            if let c = p.crashDiagnostics, !c.isEmpty { parts.append("\(c.count) crashes") }
            if let c = p.cpuExceptionDiagnostics, !c.isEmpty { parts.append("\(c.count) CPU overloads") }
            if let d = p.diskWriteExceptionDiagnostics, !d.isEmpty { parts.append("\(d.count) disk write overloads") }
            if !parts.isEmpty { PerfLog.mark("Report from iOS: \(parts.joined(separator: ", ")) → diagnose/\(name)") }
        }
        // nur die letzten 30 Berichte behalten
        let files = ((try? fm.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
        for old in files.dropLast(30) { try? fm.removeItem(at: old) }
    }
}
