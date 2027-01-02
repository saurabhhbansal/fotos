import Foundation

// Problem reports: what goes in, how large, the subject's words, and when to ask after a crash. Everything here is made up.
// With an address as argument (`wrangler dev` of the website), one report is also really sent there.
nonisolated(unsafe) var failed = 0
func check(_ ok: Bool, _ what: String) { if !ok { failed += 1; print("FAILED:", what) } }

@main enum Check {
    static func main() async {
        // what is sent, in the names the website reads
        let long = String(repeating: "ä👍", count: 5_000)
        let r = ReportRequest(kind: .crash, app: "1.3 (14)", title: "signal 5", note: "  " + long, reply: " a@example.org\n", report: "== Log\n/a")
        let json = String(decoding: try! r.json(), as: UTF8.self)
        let sent = try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
        check(Set(sent.keys) == ["v", "platform", "kind", "app", "title", "note", "reply", "report"], "fields: \(sent.keys.sorted())")
        check(sent["v"] as? Int == 1 && sent["platform"] as? String == "ios" && sent["kind"] as? String == "crash", "version, platform and kind")
        check(json.contains("/a") && !json.contains("\\/"), "slashes are not doubled")
        check(r.note.utf16.count <= 4_000 && r.note.utf16.count > 3_990 && long.hasPrefix(r.note), "a long note is cut between characters")
        check(r.reply == "a@example.org", "spaces around the address go")

        // size
        let log = (1...2_000).map { "line \($0)" }.joined(separator: "\n") + "\n"
        let whole = ReportRules.compose(head: "HEAD\n", reports: "REPORT\n", log: log)
        check(whole.hasPrefix("HEAD\n") && whole.contains("REPORT") && whole.hasSuffix(log), "all of it")
        let cut = ReportRules.compose(head: "HEAD\n", reports: "REPORT\n", log: log, limit: 1_000)
        check(cut.utf8.count <= 1_000 && cut.utf8.count > 900, "size \(cut.utf8.count)")
        check(cut.hasPrefix("HEAD\n") && cut.contains("REPORT") && cut.hasSuffix("line 2000\n"), "head, reports and the newest lines stay")
        check(cut.contains("left out)\nline "), "whole lines only")
        check(ReportRules.compose(head: "HEAD\n", reports: "", log: log, limit: 10).hasSuffix("left out)\n"), "no room for the log")
        let many = ReportRules.compose(head: "HEAD\n", reports: log, log: log, limit: 2_000)
        check(many.utf8.count <= 2_000 && many.contains("== Log\n") && many.components(separatedBy: "line 2000\n").count == 3,
              "iOS' reports leave room for the log: \(many.utf8.count)")

        // the subject
        let crash = ["CRASH · appVersion 1.3 · signal 5 · exceptionType 6", "    libswiftCore.dylib + 0x1 (A)", "    Fotos + 0x12345", "    UIKitCore + 0x2"]
        check(ReportRules.title(crash: crash, log: "") == "signal 5 · Fotos+0x12345", ReportRules.title(crash: crash, log: ""))
        let thrown = "=== Start a ===\n!!! EXCEPTION NSRangeException: index 5\n    CoreFoundation 1\n=== Start b ===\n!!! The last run ended while the app was in front: Library\n"
        check(ReportRules.title(crash: [], log: thrown) == "NSRangeException", ReportRules.title(crash: [], log: thrown))
        let older = "=== Start a ===\n!!! EXCEPTION Old: x\n=== Start b ===\nfine\n=== Start c ===\n!!! The last run ended while the app was in front: Library, 5 columns\n"
        check(ReportRules.title(crash: [], log: older) == "ended on Library, 5 columns", ReportRules.title(crash: [], log: older))
        check(ReportRules.title(crash: [], log: "=== Start a ===\nfine\n") == "", "nothing to say")

        // when to ask
        let now = Date(), hour = 3600.0
        func asks(_ crashed: Double, _ asked: Double?) -> Bool {
            ReportRules.asks(crashed: now - crashed * hour, asked: asked.map { now - $0 * hour }, now: now)
        }
        check(asks(0, nil), "the first crash")
        check(!asks(100, nil), "an old one")
        check(!asks(0, 1), "not twice in a day")
        check(asks(0, 30), "again the next day")
        check(!asks(31, 30), "a crash from before the last question")

        if let to = CommandLine.arguments.dropFirst().first.flatMap(URL.init(string:)) {
            do { try await ReportSender.send(r, to: to); print("sent") } catch { print("not sent:", error); failed += 1 }
        }
        print(failed == 0 ? "reports: ok" : "reports: \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
