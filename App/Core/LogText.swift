import Foundation

/// What goes into the log a user may send. Foundation only – scripts/check-log.swift tests it.
enum LogText {
    /// Without anything personal: system messages can name files, addresses and accounts, the log must not.
    static func clean(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "\n", with: " ")
        for (pattern, with) in rules { t = pattern.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: with) }
        return t.count > 600 ? String(t.prefix(600)) + "…" : t
    }
    private static let rules: [(NSRegularExpression, String)] = [
        (#"[A-Za-z][A-Za-z0-9+.\-]*://([A-Za-z0-9.\-]+)[^\s"”’)]*"#, "<$1>"),                             // an address keeps only its host
        (#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, "<mail>"),
        (#"“[^”]*”|„[^“”]*[“”]|«[^»]*»|"[^"]*""#, "<name>"),                                            // quoted: names of files, albums, people
        (#"(?i)\bbearer\s+\S+"#, "<key>"),
        (#"(?:~|/(?:var|private|Users|tmp|Library))/\S+"#, "<file>"),
        // a name can have spaces: everything since the last punctuation goes with it, rather a word too many than half a name
        (#"(?i)[^\s/<>:,;–·][^/<>:,;–·]{0,160}\.(?:heic|heif|avif|jpe?g|png|gif|tiff?|bmp|svg|psd|dng|raw|cr[23]|nef|arw|raf|orf|rw2|webp|mov|mp4|m4v|avi|mkv|webm|3gp|hevc|aae|"#
            + #"m4a|mp3|wav|aac|pdf|txt|rtf|csv|docx?|xlsx?|pptx?|pages|zip|plist|json|sqlite)\b"#, "<file>"),
        (#"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}(?:/L0/\d+)?"#, "<id>"),
        (#"\b(?=[A-Za-z0-9_\-+/=]*\d)(?=[A-Za-z0-9_\-+/=]*[A-Za-z])[A-Za-z0-9_\-+/=]{24,}"#, "<key>"),       // hashes, tokens
    ].compactMap { p, w in (try? NSRegularExpression(pattern: p)).map { ($0, w) } }

    /// What the app used in a day, as iOS counted it (MetricKit): one line, to compare versions with. nil: nothing worth a line.
    struct Energy {
        // (nil: iOS did not say)
        var front: Double?, background: Double?     // seconds the app was used, and ran without being seen
        var cpu: Double?, gpu: Double?              // seconds of work
        var wifi: Double?, cellular: Double?        // MB, both directions
        /// How bright what it showed was, 0 … 100 (an OLED screen needs more for more)
        var light: Double?
    }
    static func energy(_ e: Energy) -> String? {
        guard (e.front ?? 0) + (e.background ?? 0) + (e.cpu ?? 0) >= 1 else { return nil }
        func time(_ s: Double) -> String { s < 90 ? "\(Int(s.rounded())) s" : "\(Int((s / 60).rounded())) min" }
        var out = [e.front.map { "used \(time($0))" }, e.background.map { "in the background \(time($0))" }, e.cpu.map { "CPU \(time($0))" },
                   e.gpu.map { "GPU \(time($0))" }, e.wifi.map { "Wi-Fi \(Int($0.rounded())) MB" },
                   e.cellular.map { "cellular \(Int($0.rounded())) MB" }].compactMap { $0 }
        if let l = e.light { out.append("light \(Int(l.rounded())) of 100") }
        return "Energy: " + out.joined(separator: " · ")
    }

    /// iOS' report (MetricKit) in a few lines: what happened, and where in the code. The addresses are read with the release's symbols.
    static func report(_ json: Data, frames most: Int = 24) -> [String] {
        guard let top = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return [] }
        var out: [String] = []
        for (key, title) in [("crashDiagnostics", "CRASH"), ("hangDiagnostics", "FREEZE"), ("cpuExceptionDiagnostics", "TOO MUCH WORK"),
                             ("diskWriteExceptionDiagnostics", "TOO MUCH WRITTEN")] {
            for d in (top[key] as? [[String: Any]] ?? []).prefix(5) {
                let about = d["diagnosticMetaData"] as? [String: Any] ?? [:]
                let facts = ["appVersion", "appBuildVersion", "osVersion", "deviceType", "exceptionType", "exceptionCode", "signal",
                             "terminationReason", "virtualMemoryRegionInfo", "hangDuration", "totalCPUTime", "writesCaused"]
                    .compactMap { k in about[k].map { "\(k) \(clean("\($0)"))" } }
                let reason = (about["objectiveCexceptionReason"] as? [String: Any])?["composedMessage"].map { "reason \(clean("\($0)"))" }
                out.append("\(title) · " + (facts + [reason].compactMap { $0 }).joined(separator: " · "))
                let stacks = (d["callStackTree"] as? [String: Any])?["callStacks"] as? [[String: Any]] ?? []
                guard let stack = stacks.first(where: { $0["threadAttributed"] as? Bool == true }) ?? stacks.first else { continue }
                var next = (stack["callStackRootFrames"] as? [[String: Any]])?.first, n = 0
                while let f = next, n < most {
                    let name = f["binaryName"] as? String ?? "?"
                    let offset = (f["offsetIntoBinaryTextSegment"] as? NSNumber)?.uint64Value ?? 0
                    out.append("    \(name) + 0x\(String(offset, radix: 16))" + (n == 0 ? " (\(f["binaryUUID"] as? String ?? "?"))" : ""))
                    next = (f["subFrames"] as? [[String: Any]])?.first; n += 1
                }
            }
        }
        return out
    }
}
