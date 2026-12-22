import Foundation

/// Handing out photos and videos themselves (docs/mcp-format.md, section 4): links, ranges, names. Foundation only.
struct AgentFileWish: Sendable, Hashable {
    var item: String
    var part = "photo"          // photo | video | live_video
    var original = false
    var jpeg = false
}

/// What the app can hand out for an item, asked before a link is made.
struct AgentFileOffer: Sendable, Equatable {
    var part: String
    var name: String
    var mime: String
    var bytes: Int64?
    var width: Int?
    var height: Int?
}

enum AgentOffer: Sendable, Equatable {
    /// Hidden or gone: treated like an ID that never existed
    case missing
    case refused(String)
    case files([AgentFileOffer])
}

/// The file behind a link, ready on disk.
enum AgentFile: Sendable, Equatable {
    case ready(URL, mime: String, bytes: Int64)
    case gone
    case failed(String)
}

/// Download links: random, short-lived, for one file each. They work without the key, so they end with everything that
/// ends an assistant's access.
struct AgentLinks: Sendable {
    static let life: TimeInterval = 15 * 60
    static let uses = 100
    static let most = 500

    struct Link: Sendable, Equatable {
        var wish: AgentFileWish
        var name: String
        var ends: TimeInterval
        var left = AgentLinks.uses
    }
    private(set) var all: [String: Link] = [:]
    private var order: [String] = []

    mutating func make(_ wish: AgentFileWish, name: String, now: TimeInterval) -> String {
        clean(now)
        while order.count >= Self.most { all[order.removeFirst()] = nil }
        let token = AgentKey.random("")
        all[token] = Link(wish: wish, name: name, ends: now + Self.life)
        order.append(token)
        return token
    }

    /// Counts one use. nil: wrong, expired or used up – the caller does not say which.
    mutating func use(_ token: String, now: TimeInterval) -> Link? {
        clean(now)
        guard var l = all[token] else { return nil }
        guard l.left > 0 else { return nil }
        l.left -= 1
        all[token] = l
        return l
    }

    func has(_ token: String, now: TimeInterval) -> Bool { all[token].map { $0.ends > now } ?? false }

    mutating func removeAll() { all = [:]; order = [] }

    private mutating func clean(_ now: TimeInterval) {
        guard order.contains(where: { (all[$0]?.ends ?? 0) <= now }) else { return }
        all = all.filter { $0.value.ends > now }
        order = order.filter { all[$0] != nil }
    }

    /// "/f/<token>/<name>" → token
    static func token(_ path: String) -> String? {
        let p = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0].split(separator: "/", omittingEmptySubsequences: true)
        guard p.count == 2 || p.count == 3, p[0] == "f", (20...80).contains(p[1].utf8.count) else { return nil }
        return String(p[1])
    }
}

/// `Range: bytes=…` for a file of known size.
enum AgentRange: Equatable, Sendable {
    case whole, part(Int64, Int64), impossible      // first and last byte

    static func parse(_ header: String?, size: Int64, conditional: Bool = false) -> AgentRange {
        guard !conditional, let h = header?.trimmingCharacters(in: .whitespaces), h.lowercased().hasPrefix("bytes="), !h.contains(",") else { return .whole }
        let p = h.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        func number(_ s: String) -> Int64? { !s.isEmpty && s.count < 19 && s.utf8.allSatisfy { (0x30...0x39).contains($0) } ? Int64(s) : nil }
        guard p.count == 2 else { return .whole }
        if p[0].isEmpty {           // the last n bytes
            guard let n = number(p[1]) else { return .whole }
            return n == 0 || size == 0 ? .impossible : .part(max(0, size - n), size - 1)
        }
        guard let first = number(p[0]) else { return .whole }
        if !p[1].isEmpty {
            guard let last = number(p[1]), last >= first else { return .whole }
            return first < size ? .part(first, min(last, size - 1)) : .impossible
        }
        return first < size ? .part(first, size - 1) : .impossible
    }
}

enum AgentFileName {
    /// A name that is only a name: no folders, nothing invisible, not hidden, not endless.
    static func clean(_ s: String, fallback: String = "photo") -> String {
        var t = AgentText.line(s, 1_000)
        t = String(t.map { "/\\:*?\"<>|".contains($0) ? "_" : $0 }).trimmingCharacters(in: .whitespaces)
        while t.hasPrefix(".") { t.removeFirst() }
        while t.hasSuffix(".") { t.removeLast() }
        if t.isEmpty { t = fallback }
        guard t.count > 120 || t.utf8.count > 240 else { return t }
        let (stem, ext) = split(t)
        var short = String(stem.prefix(100))
        while short.utf8.count > 200 { short.removeLast() }
        return short + (ext.count <= 12 ? ext : "")
    }

    /// "IMG_1.HEIC" → ("IMG_1", ".HEIC")
    static func split(_ s: String) -> (String, String) {
        guard let dot = s.lastIndex(of: "."), dot > s.startIndex else { return (s, "") }
        return (String(s[..<dot]), String(s[dot...]))
    }

    static func mime(_ name: String) -> String {
        let known = ["heic": "image/heic", "heif": "image/heif", "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "gif": "image/gif", "webp": "image/webp",
                     "tif": "image/tiff", "tiff": "image/tiff", "dng": "image/x-adobe-dng", "avif": "image/avif", "bmp": "image/bmp",
                     "mov": "video/quicktime", "mp4": "video/mp4", "m4v": "video/x-m4v", "3gp": "video/3gpp", "avi": "video/x-msvideo", "mkv": "video/x-matroska", "webm": "video/webm"]
        return known[split(name).1.dropFirst().lowercased()] ?? "application/octet-stream"
    }

    static func with(_ name: String, ext: String) -> String { split(name).0 + "." + ext }

    /// Not used yet in this answer (upper and lower case count as the same, as on a Mac).
    static func unique(_ name: String, _ used: inout Set<String>) -> String {
        let (stem, ext) = split(name)
        var n = 1, out = name
        while !used.insert(out.lowercased()).inserted { n += 1; out = "\(stem)-\(n)\(ext)" }
        return out
    }

    /// For the path of a link and for `filename*`.
    static func escaped(_ s: String) -> String {
        s.utf8.map { c -> String in
            let ok = (0x30...0x39).contains(c) || (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c) || [0x2D, 0x2E, 0x5F, 0x7E].contains(c)
            return ok ? String(UnicodeScalar(c)) : "%" + (c < 16 ? "0" : "") + String(c, radix: 16, uppercase: true)
        }.joined()
    }

    static func disposition(_ name: String) -> String {
        let plain = String(name.map { c in c.isASCII && c != "\"" && c != "\\" && c.asciiValue.map { $0 >= 0x20 && $0 < 0x7F } == true ? c : "_" })
        return "attachment; filename=\"\(plain)\"; filename*=UTF-8''\(escaped(name))"
    }
}
