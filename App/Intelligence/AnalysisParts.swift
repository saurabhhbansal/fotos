import Foundation

// The analysis of each device in parts of its own in Drime (docs/devices-format.md, section 4). This file knows names, order and
// what was sent already; Foundation only – tested by scripts/check-analysis-parts.swift. What is in a part: `AnalysisFile`.

enum AnalysisParts {
    static let prefix = "analysis-v2-"
    static let ending = ".deflate"
    /// So many parts, then one again that holds everything
    static let most = 20

    static func name(_ device: String, _ part: Int) -> String {
        let n = String(part)
        return prefix + device + "-" + String(repeating: "0", count: max(0, 4 - n.count)) + n + ending
    }
    /// Device and number of a part by its name, also with the " (1)" Drime adds to a name that is taken
    static func parse(_ name: String) -> (device: String, part: Int)? {
        guard name.hasPrefix(prefix), name.hasSuffix(ending) else { return nil }
        var s = String(name.dropFirst(prefix.count).dropLast(ending.count))
        if s.hasSuffix(")"), let r = s.range(of: " (", options: .backwards) { s = String(s[..<r.lowerBound]) }
        guard let dash = s.lastIndex(of: "-"), let n = Int(s[s.index(after: dash)...]), n >= 0 else { return nil }
        let d = String(s[..<dash])
        return d.isEmpty ? nil : (d, n)
    }

    /// What this device has sent (`analysis-sent.json` beside the analysis). Without it, or if Drime no longer has those parts, the next one
    /// holds everything.
    struct Sent: Codable, Equatable, Sendable {
        var device: String
        /// Account and workspace
        var scope: String
        /// Number of the last part, and how many there are since the last one with everything
        var part = 0
        var count = 0
        /// The files in Drime
        var entries: [Int64] = []
        /// SHA-256 → what was sent about it: "<labels, text and picture vector>:<faces>"
        var items: [String: String] = [:]
        var people: String?
    }

    /// What there is to say about one photo, as digests
    struct State: Equatable, Sendable {
        var analysis: String
        /// nil: nothing may be said about faces (no yes to people in Drime)
        var faces: String?
        func sent(before: String?) -> String { "\(analysis):\(faces ?? Self.split(before).faces)" }
        static func split(_ s: String?) -> (analysis: String, faces: String) {
            let p = (s ?? ":").split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            return (p.first ?? "", p.count > 1 ? p[1] : "")
        }
        func isNew(_ before: String?) -> Bool {
            let b = Self.split(before)
            return b.analysis != analysis || faces.map { $0 != b.faces } ?? false
        }
    }
    /// The photos the next part has to hold
    static func changed(_ now: [String: State], sent: [String: String]) -> Set<String> {
        Set(now.compactMap { $0.value.isNew(sent[$0.key]) ? $0.key : nil })
    }

    /// Does the next part hold everything? `there`: this device's files in Drime now
    static func full(_ s: Sent?, device: String, scope: String, there: Set<Int64>) -> Bool {
        guard let s, s.device == device, s.scope == scope, s.count > 0, s.count < most else { return true }
        return !Set(s.entries).isSubset(of: there)
    }
    static func next(_ s: Sent?, there: [Int]) -> Int { max(s?.part ?? 0, there.max() ?? 0) + 1 }

    /// What was read of others' files (`analysis-read.json`): which photos each one knows, by the first digits of their SHA-256. A photo
    /// that turns up later is found without loading every file every day.
    struct Read: Codable, Equatable, Sendable {
        var scope: String
        var files: [String: [String]] = [:]

        static func short(_ sha: String) -> String { String(sha.prefix(12)) }
        /// Read this file (again)? `wanted`: photos here nothing is known about, in short
        func due(_ entry: Int64, wanted: Set<String>) -> Bool {
            guard let l = files[String(entry)] else { return true }
            return l.contains(where: wanted.contains)
        }
        mutating func done(_ entry: Int64, shas: some Sequence<String>) { files[String(entry)] = shas.map(Self.short).sorted() }
        mutating func keep(only entries: Set<Int64>) { files = files.filter { Int64($0.key).map(entries.contains) ?? false } }
    }
}
