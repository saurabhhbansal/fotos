import Foundation

// Likes and comments in shared albums, and who or what is not to be seen: the part without iOS.
// Needs SharedManifest.swift (`SharedText`). Tested by scripts/check-album-talk.swift.

/// A comment on a file, as Drime keeps it. Drime has no like of a file: a comment that is nothing but a thumb is one, so it shows
/// (as a thumb) in Drime's own app too.
struct TalkComment: Codable, Equatable, Sendable, Identifiable {
    var id: Int64
    /// Drime ID of the photo or video
    var entry: Int64
    var user: Int64?
    var name: String
    var text: String
    var at: Date?

    static let like = "👍"
    static let maxText = 2000
    var isLike: Bool { Self.isLike(text) }

    /// A thumb in any skin colour, and nothing else
    static func isLike(_ raw: String) -> Bool {
        var s = String.UnicodeScalarView()
        for u in raw.unicodeScalars.prefix(40) where u.value != 0xFE0F && !(0x1F3FB...0x1F3FF).contains(u.value) && !u.properties.isWhitespace { s.append(u) }
        return String(s) == like
    }

    /// Text from other people: no control or direction-changing characters, at most two line breaks in a row, bounded.
    /// Drime writes a mention as `@[Name](12)`.
    static func clean(_ raw: String) -> String {
        let bounded = String(String.UnicodeScalarView(raw.unicodeScalars.prefix(maxText * 2)))
        let named = bounded.replacingOccurrences(of: #"@\[([^\]\n]{1,80})\]\([^)\n]{0,40}\)"#, with: "@$1", options: .regularExpression)
        let scalars = named.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars.filter {
            let v = $0.value
            if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) || v == 0x200E || v == 0x200F { return false }
            return v == 10 || v == 0x200D || !CharacterSet.controlCharacters.union(.illegalCharacters).contains($0)
        }
        let lines = String(String.UnicodeScalarView(scalars)).replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return String(lines.prefix(maxText)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// What `comments/getAll` answers: a list, or an object of comments; answers to a comment are inside it.
struct DrimeComments: Decodable, Sendable {
    var list: [TalkComment] = []

    private struct Raw: Decodable {
        let id: Int64
        let file: Int64?, user: Int64?
        let text: String, name: String
        let at: Date?
        let replies: [Lossy]
        let archived: Bool

        enum K: String, CodingKey { case id, file_id, user_id, content, created_at, first_name, last_name, user_email, replies, archived }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: K.self)
            func number(_ k: K) -> Int64? { (try? c.decode(Int64.self, forKey: k)) ?? (try? c.decode(String.self, forKey: k)).flatMap(Int64.init) }
            func word(_ k: K) -> String { (try? c.decode(String.self, forKey: k)) ?? "" }
            guard let i = number(.id), i > 0 else { throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "no ID") }
            id = i; file = number(.file_id); user = number(.user_id); text = word(.content)
            let full = SharedText.title(word(.first_name) + " " + word(.last_name), fallback: "")
            name = full.isEmpty ? SharedText.title(word(.user_email), fallback: "Someone") : full
            at = Self.date(word(.created_at))
            replies = (try? c.decode(DrimeComments.Many.self, forKey: .replies))?.all ?? []
            archived = (try? c.decode(Bool.self, forKey: .archived)) ?? ((number(.archived) ?? 0) != 0)
        }
        static func date(_ s: String) -> Date? {
            let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: s) ?? ISO8601DateFormatter().date(from: s) { return d }
            let p = DateFormatter(); p.locale = Locale(identifier: "en_US_POSIX"); p.timeZone = TimeZone(identifier: "UTC"); p.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return p.date(from: s)
        }
    }
    /// Swallows what does not decode, so one odd comment does not take the others with it
    private struct Lossy: Decodable { let raw: Raw?; init(from d: Decoder) throws { raw = try? Raw(from: d) } }
    private struct Many: Decodable {
        let all: [Lossy]
        init(from d: Decoder) throws {
            if let l = try? [Lossy](from: d) { all = l } else { all = Array(try [String: Lossy](from: d).values) }
        }
    }

    init(from decoder: Decoder) throws {
        func add(_ l: [Lossy], depth: Int) {
            for r in l.compactMap(\.raw) where list.count < 1000 {
                if !r.archived, !r.text.isEmpty {
                    let t = TalkComment.clean(r.text)
                    if !t.isEmpty { list.append(TalkComment(id: r.id, entry: r.file ?? 0, user: r.user, name: r.name, text: t, at: r.at)) }
                }
                if depth < 3 { add(r.replies, depth: depth + 1) }
            }
        }
        add(try Many(from: decoder).all, depth: 0)
        var seen = Set<Int64>()
        list = list.filter { seen.insert($0.id).inserted }.sorted { $0.id < $1.id }
    }

    static func read(_ d: Data) -> [TalkComment]? { (try? JSONDecoder().decode(DrimeComments.self, from: d))?.list }
}

enum TalkRules {
    /// Photos whose comments are asked for. `said`: the photos somebody commented on, with the number of the activity, newest first (nil: Drime
    /// doesn't say). `seen`: the newest activity already read. The newest few are always asked again: the list keeps comments that were deleted.
    static func wanted(rows: [Int64], said: [(id: Int64, entry: Int64)]?, seen: [Int64: Int64], again: Int = 15, most: Int = 60) -> [Int64] {
        guard let said else { return Array(rows.sorted(by: >).prefix(40)) }
        let there = Set(rows), newest = newest(said)
        let order = newest.filter { there.contains($0.key) }.sorted { ($0.value, $0.key) > ($1.value, $1.key) }.map(\.key)
        return Array(order.enumerated().filter { $0.offset < again || seen[$0.element] != newest[$0.element] }.map(\.element).prefix(most))
    }
    static func newest(_ said: [(id: Int64, entry: Int64)]) -> [Int64: Int64] {
        Dictionary(said.map { ($0.entry, $0.id) }, uniquingKeysWith: max)
    }

    /// Who likes it: everybody once
    static func likes(_ l: [TalkComment]) -> [TalkComment] {
        var seen = Set<String>()
        return l.filter { $0.isLike && seen.insert($0.user.map(String.init) ?? $0.name).inserted }
    }

    /// One line of "Updates": what somebody liked on one day, or one comment
    struct Update: Identifiable, Equatable {
        var id: String
        var user: Int64?
        var name: String
        var at: Date
        /// newest first
        var entries: [Int64]
        /// nil: likes
        var text: String?
    }
    static func updates(_ all: [TalkComment], calendar: Calendar = .current) -> [Update] {
        var out: [Update] = []
        struct Key: Hashable { let who: String; let day: Date }
        var likes: [Key: [TalkComment]] = [:]
        for c in all {
            guard let at = c.at else { continue }
            if c.isLike { likes[Key(who: c.user.map(String.init) ?? c.name, day: calendar.startOfDay(for: at)), default: []].append(c) }
            else { out.append(Update(id: "c\(c.id)", user: c.user, name: c.name, at: at, entries: [c.entry], text: c.text)) }
        }
        for (_, l) in likes {
            let sorted = l.sorted { ($0.at!, $0.id) > ($1.at!, $1.id) }
            var seen = Set<Int64>()
            out.append(Update(id: "l\(sorted[0].id)", user: sorted[0].user, name: sorted[0].name, at: sorted[0].at!,
                              entries: sorted.map(\.entry).filter { seen.insert($0).inserted }, text: nil))
        }
        return Array(out.sorted { ($0.at, $0.id) > ($1.at, $1.id) }.prefix(200))
    }
}

/// What the owner doesn't want to see of shared albums, and which albums of others they have let in. The same list on all of the owner's
/// devices: each writes a file of its own with all it knows (docs/devices-format.md, 5), and of two entries the later counts.
struct GuardList: Codable, Equatable, Sendable {
    enum Kind: String, Sendable { case person, album, photo, comment }
    struct Entry: Codable, Equatable, Sendable {
        var kind: String
        /// Drime's number of the account, the folder, the file or the comment
        var id: Int64
        /// true: not to be seen. false: let in, or let in again
        var hidden: Bool
        /// seconds since 1970
        var at: Double
        /// what to call it in the list of what is hidden
        var name: String?
    }
    static let prefix = "shared-hidden-"
    static let maxBytes = 1 << 20

    var version = 1
    var entries: [Entry] = []

    init(entries: [Entry] = []) { self.entries = entries }
    private enum K: String, CodingKey { case version, entries }
    private struct Lossy: Decodable { let e: Entry?; init(from d: Decoder) throws { e = try? Entry(from: d) } }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        version = (try? c.decode(Int.self, forKey: .version)) ?? 1
        entries = ((try? c.decode([Lossy].self, forKey: .entries)) ?? []).prefix(20_000).compactMap(\.e)
    }

    static func fileName(_ device: String) -> String { "\(prefix)\(device).json" }
    static func isOne(_ name: String) -> Bool { name.hasPrefix(prefix) && name.lowercased().hasSuffix(".json") }
    /// (Drime may have added " (1)" to the name)
    static func isOne(_ name: String, of device: String) -> Bool { isOne(name) && !device.isEmpty && name.hasPrefix(prefix + device) }

    private struct Key: Hashable { let kind: String; let id: Int64 }
    private static func later(_ a: Entry, _ b: Entry) -> Entry {
        if a.at != b.at { return a.at > b.at ? a : b }
        return a.hidden ? a : b      // in doubt it stays hidden
    }
    /// The same whatever the order
    static func merge(_ lists: [GuardList]) -> GuardList {
        var all: [Key: Entry] = [:]
        for e in lists.flatMap(\.entries) {
            let k = Key(kind: e.kind, id: e.id)
            all[k] = all[k].map { later($0, e) } ?? e
        }
        return GuardList(entries: all.values.sorted { ($0.kind, $0.id) < ($1.kind, $1.id) })
    }
    mutating func set(_ kind: Kind, _ id: Int64, hidden: Bool, name: String? = nil, at: Double) {
        let old = entries.first { $0.kind == kind.rawValue && $0.id == id }
        entries.removeAll { $0.kind == kind.rawValue && $0.id == id }
        // the clock of another device may be ahead: what is done last counts all the same
        entries.append(Entry(kind: kind.rawValue, id: id, hidden: hidden, at: max(at, (old?.at ?? 0) + 0.001), name: name ?? old?.name))
        entries.sort { ($0.kind, $0.id) < ($1.kind, $1.id) }
    }
    func ids(_ kind: Kind, hidden: Bool) -> Set<Int64> { Set(entries.filter { $0.kind == kind.rawValue && $0.hidden == hidden }.map(\.id)) }
}
