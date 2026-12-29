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
        for p in payloads.sorted(by: { $0.timeStampEnd < $1.timeStampEnd }) where p.timeStampEnd > known {
            var e = LogText.Energy()
            if let t = p.applicationTimeMetrics {
                e.front = t.cumulativeForegroundTime.converted(to: .seconds).value
                e.background = t.cumulativeBackgroundTime.converted(to: .seconds).value
            }
            e.cpu = p.cpuMetrics?.cumulativeCPUTime.converted(to: .seconds).value ?? 0
            e.gpu = p.gpuMetrics?.cumulativeGPUTime.converted(to: .seconds).value ?? 0
            if let n = p.networkTransferMetrics {
                e.wifi = (n.cumulativeWifiUpload + n.cumulativeWifiDownload).converted(to: .megabytes).value
                e.cellular = (n.cumulativeCellularUpload + n.cumulativeCellularDownload).converted(to: .megabytes).value
            }
            e.light = p.displayMetrics?.averagePixelLuminance?.averageMeasurement.value
            if let line = LogText.energy(e) { PerfLog.mark("\(line) (version \(p.latestApplicationVersion))") }
            d.set(p.timeStampEnd, forKey: key)
        }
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
