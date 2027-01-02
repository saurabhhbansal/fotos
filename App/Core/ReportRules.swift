import Foundation

/// A problem report as the website takes it (`/report`, fotos-website: src/report.js) and the rules around it: what goes in and how
/// large it may be, and when to ask for one after a crash. Foundation only – scripts/check-report.swift tests it.
struct ReportRequest: Encodable, Sendable {
    enum Kind: String, Encodable, Sendable { case crash, problem }

    // the field names are the request's; only ever add one
    var v = 1
    var platform = "ios"
    let kind: Kind
    let app: String
    let title: String
    let note: String
    let reply: String
    let report: String

    /// Within what the website accepts, whatever was typed
    init(kind: Kind, app: String, title: String, note: String, reply: String, report: String) {
        self.kind = kind
        self.app = ReportRules.cut(app, to: 40)
        self.title = ReportRules.cut(title, to: 120)
        self.note = ReportRules.cut(note.trimmingCharacters(in: .whitespacesAndNewlines), to: 4_000)
        self.reply = ReportRules.cut(reply.trimmingCharacters(in: .whitespacesAndNewlines), to: 200)
        self.report = report
    }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes      // a log is full of them
        return try encoder.encode(self)
    }
}

enum ReportRules {
    /// Bytes of the report that is sent. The website takes more; this is about the person's data plan.
    static let longestReport = 200_000
    /// Nobody remembers what they were doing after that long
    static let fresh: TimeInterval = 3 * 24 * 3600
    /// An app that keeps crashing doesn't keep asking
    static let pause: TimeInterval = 24 * 3600

    /// - Parameters:
    ///   - crashed: when the app crashed
    ///   - asked: when a report was last asked for
    static func asks(crashed: Date, asked: Date?, now: Date = .now) -> Bool {
        guard now.timeIntervalSince(crashed) < fresh else { return false }
        guard let asked else { return true }
        // a crash before the last question was part of it (iOS' own report can come long after the crash)
        return crashed > asked && now.timeIntervalSince(asked) >= pause
    }

    /// The report's text. Longer than `limit` bytes, the oldest lines of the log are left out, and of iOS' reports if those alone would
    /// take more than half: the website refuses what is too long.
    static func compose(head: String, reports: String, log: String, limit: Int = .max) -> String {
        let start = head + "\n== Reports from iOS\n" + newest(reports, bytes: limit / 2) + "\n== Log\n"
        return start + newest(log, bytes: limit - start.utf8.count)
    }

    private static func newest(_ log: String, bytes: Int) -> String {
        if log.utf8.count <= bytes { return log }
        let note = "… (earlier lines left out)\n"
        var tail = log.utf8.suffix(max(0, bytes - note.utf8.count))
        // from the next whole line on
        tail = tail.firstIndex(of: 10).map { tail[tail.index(after: $0)...] } ?? tail.suffix(0)
        return note + String(decoding: tail, as: UTF8.self)
    }

    /// A few words that are the same whenever the same thing goes wrong, for the mail's subject.
    /// - Parameters:
    ///   - crash: iOS' report of a crash that just happened, as `LogText.report` writes it; empty if there is none
    ///   - log: the log; the end of the run before this one tells how that ended
    static func title(crash: [String], log: String) -> String {
        if let found = crash.first(where: { $0.hasPrefix("CRASH") }) {
            var words: [String] = []
            if let signal = found.components(separatedBy: " · ").first(where: { $0.hasPrefix("signal ") }) { words.append(signal) }
            if let frame = crash.first(where: { $0.hasPrefix("    Fotos + ") }) {
                words.append("Fotos+" + (frame.split(separator: " ").dropFirst(2).first.map(String.init) ?? "?"))
            }
            if !words.isEmpty { return words.joined(separator: " · ") }
        }
        let runs = log.components(separatedBy: "=== Start ")
        // an exception is written while the app is ending, that it ended in front at the next start
        if runs.count > 1, let line = runs[runs.count - 2].split(separator: "\n").last(where: { $0.hasPrefix("!!! EXCEPTION ") }) {
            return String(line.dropFirst("!!! EXCEPTION ".count).prefix { $0 != ":" })
        }
        let ended = "!!! The last run ended while the app was in front: "
        if let line = runs.last?.split(separator: "\n").first(where: { $0.hasPrefix(ended) }) {
            return "ended on " + line.dropFirst(ended.count)
        }
        return ""
    }

    /// At most `most` UTF-16 units, which is how the website counts, and no half characters
    static func cut(_ s: String, to most: Int) -> String {
        var length = 0, end = s.startIndex
        while end < s.endIndex {
            length += s[end].utf16.count
            if length > most { break }
            s.formIndex(after: &end)
        }
        return String(s[..<end])
    }
}
