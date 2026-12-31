// Names, order and "what is new" of the analysis in parts (App/Intelligence/AnalysisParts.swift).
// swiftc -parse-as-library App/Intelligence/AnalysisParts.swift scripts/check-analysis-parts.swift -o /tmp/check-analysis-parts && /tmp/check-analysis-parts
import Foundation

@main enum CheckAnalysisParts {
    static func main() throws {
        typealias P = AnalysisParts
        func check(_ ok: Bool, _ what: String) { if !ok { print("FAILED: \(what)"); exit(1) } }
        let id = "0b7c1c0e-6f0e-4a53-9a55-6c1f0e6f5a11"

        check(P.name(id, 7) == "analysis-v2-\(id)-0007.deflate" && P.name(id, 12345) == "analysis-v2-\(id)-12345.deflate", "name")
        for n in [0, 7, 9999, 10000] { let p = P.parse(P.name(id, n)); check(p?.device == id && p?.part == n, "and back \(n)") }
        let twin = P.parse("analysis-v2-\(id)-0007 (1).deflate")
        check(twin?.device == id && twin?.part == 7, "renamed by Drime")
        for bad in ["analysis-v1.lzfse", "analysis-v2-.deflate", "analysis-v2-x.deflate", "analysis-v2--0001.deflate", "analysis-v2-\(id)-0001.lzfse", "x"] { check(P.parse(bad) == nil, "no part: \(bad)") }

        let a = P.State(analysis: "1", faces: "f"), quiet = P.State(analysis: "1", faces: nil)
        check(a.isNew(nil) && quiet.isNew(nil) && !a.isNew("1:f") && a.isNew("1:g") && a.isNew("2:f") && a.isNew("1:"), "new or changed")
        check(!quiet.isNew("1:f") && !quiet.isNew("1:") && quiet.isNew("2:f"), "without a yes faces are no news")
        check(quiet.sent(before: "0:f") == "1:f" && a.sent(before: nil) == "1:f" && quiet.sent(before: nil) == "1:", "what is noted")
        check(!a.isNew(a.sent(before: "x:y")) && !quiet.isNew(quiet.sent(before: "x:y")), "sent is not new")
        check(P.changed(["x": a, "y": a, "z": quiet], sent: ["x": "1:f", "y": "1:"]) == ["y", "z"], "only these")

        var s = P.Sent(device: id, scope: "1/0", part: 4, count: 4, entries: [1, 2])
        check(!P.full(s, device: id, scope: "1/0", there: [1, 2, 3]), "one more part")
        check(P.full(nil, device: id, scope: "1/0", there: []) && P.full(s, device: "other", scope: "1/0", there: [1, 2]) && P.full(s, device: id, scope: "2/0", there: [1, 2]), "nothing known, or of another device, account or library")
        check(P.full(s, device: id, scope: "1/0", there: [2]), "a part is gone")
        s.count = P.most
        check(P.full(s, device: id, scope: "1/0", there: [1, 2]), "enough parts")
        check(P.next(nil, there: []) == 1 && P.next(s, there: [2]) == 5 && P.next(s, there: [9, 3]) == 10, "the next number")

        let sha = String(repeating: "ab", count: 32)
        var r = P.Read(scope: "1/0")
        check(r.due(5, wanted: []), "never read")
        r.done(5, shas: [sha])
        check(!r.due(5, wanted: []) && !r.due(5, wanted: ["cd"]) && r.due(5, wanted: [P.Read.short(sha)]), "again only for a photo it knows")
        r.done(6, shas: [String]()); r.keep(only: [6])
        check(r.files.count == 1 && r.due(5, wanted: []), "what is gone is forgotten")
        check(try JSONDecoder().decode(P.Read.self, from: JSONEncoder().encode(r)) == r && JSONDecoder().decode(P.Sent.self, from: JSONEncoder().encode(s)) == s, "kept")
        print("analysis parts: ok")
    }
}
