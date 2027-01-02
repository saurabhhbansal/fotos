import Foundation

// The files the app and the Worker exchange through Drime, and the state the app keeps. The contract is
// docs/mcp-format.md: change it there first. Foundation only; scripts/check-mcp.swift tests it on Linux and macOS.

enum AgentFormat {
    static let version = 1
    static let indexPrefix = "agent-index-v1"
    static let resultsPrefix = "agent-results-v1"
    static let changesFolder = "agent-changes"
    static let picturesFolder = "agent-pictures"

    // Limits of a change file (the servers keep them too; a file from elsewhere is held to them here)
    static let maxChangeBytes = 1_000_000
    static let maxOps = 50
    static let maxItemsPerOp = 2_000
    static let maxName = 200
    static let maxCaption = 2_000

    /// Recognised text per item
    static let maxText = 1_000
    static let itemsPerShard = 1_500
}

// MARK: Library as an agent may see it

/// Hidden, deleted and shared-album items are left out when this is built, not marked.
struct AgentItem: Codable, Sendable, Equatable {
    var id: String
    var type: String            // photo | video
    var taken: String           // 2026-07-15T15:30:00+02:00
    var name: String?
    var size: Int64?
    var w: Int?
    var h: Int?
    var dur: Double?            // seconds
    var live: Bool?
    var fav: Bool?
    var cap: String?
    var labels: [String]?
    var tags: [String]?
    var text: String?           // in Drime in a file of its own
    var albums: [String]?
    var people: [String]?
    var `where`: String         // phone | freed | drime
    var backedUp: Bool
    var verified: Bool?
    var lat: Double?
    var lon: Double?
    /// Recognised faces that belong to nobody in the list of people
    var unknown: Int?

    enum CodingKeys: String, CodingKey {
        case id, type, taken, name, size, w, h, dur, live, fav, cap, labels, tags, text, albums, people, verified, lat, lon
        case `where`, backedUp = "backed_up", unknown = "unknown_faces"
    }
    var year: String { String(taken.prefix(4)) }
}

struct AgentAlbum: Codable, Sendable, Equatable { var id: String; var name: String; var count: Int }
struct AgentPerson: Codable, Sendable, Equatable { var id: String; var name: String; var photos: Int }

/// How well the faces of a person's group hang together (`review_person`), worked out on the iPhone. Similarities ×100;
/// a face vector is never in here.
struct AgentFit: Codable, Sendable, Equatable {
    struct Look: Codable, Sendable, Equatable {
        var photos: Int, fit: Int
        var near: String?, nearFit: Int?
        var examples: [String]
        enum CodingKeys: String, CodingKey { case photos, fit, near, nearFit = "near_fit", examples }
    }
    struct Row: Codable, Sendable, Equatable {
        var id: String
        var year = ""
        /// 1 = the biggest look
        var look: Int?
        var fit: Int?
        var near: String?, nearFit: Int?
        var confirmed: Bool?
        enum CodingKeys: String, CodingKey { case id, year = "y", look = "l", fit = "f", near = "n", nearFit = "nf", confirmed = "c" }
    }
    struct Alike: Codable, Sendable, Equatable { var id: String; var fit: Int }
    /// From here on two faces are taken for one person; below `apart` they hardly are
    var same = 0, apart = 0
    var looks: [Look] = []
    /// Photos in the group, worst first
    var inside: [Row] = []
    /// Photos elsewhere that may show the person, best first
    var missing: [Row] = []
    var alike: [Alike] = []

    /// Only what may be seen: `year` of each item, nil for those that may not, and the people of the list.
    func shown(_ year: (String) -> String?, _ people: Set<String>) -> AgentFit {
        var x = self
        func rows(_ l: [Row]) -> [Row] {
            l.compactMap { r in
                guard let y = year(r.id) else { return nil }
                var r = r
                r.year = y
                if let n = r.near, !people.contains(n) { r.near = nil; r.nearFit = nil }
                return r
            }
        }
        x.inside = rows(inside); x.missing = rows(missing)
        x.alike = alike.filter { people.contains($0.id) }
        for n in x.looks.indices {
            x.looks[n].photos = x.inside.reduce(0) { $0 + ($1.look == n + 1 ? 1 : 0) }
            x.looks[n].examples.removeAll { year($0) == nil }
            if let p = x.looks[n].near, !people.contains(p) { x.looks[n].near = nil; x.looks[n].nearFit = nil }
        }
        return x
    }
}

struct AgentDuplicateGroup: Codable, Sendable, Equatable {
    var kind: String            // identical | similar
    var keep: String
    var reason: String
    var items: [String]
    /// Size of all but the kept one
    var bytes: Int64 = 0
    /// Only in the file for the Worker: the shards that hold the items
    var `in`: [String]?
}

struct AgentStorage: Codable, Sendable, Equatable {
    var phoneFree: Int64?
    var phoneTotal: Int64?
    var drimeUsed: Int64?
    var drimeAvailable: Int64?
    enum CodingKeys: String, CodingKey {
        case phoneFree = "phone_free", phoneTotal = "phone_total", drimeUsed = "drime_used", drimeAvailable = "drime_available"
    }
}

/// What the owner lets agents see and do.
struct AgentSharing: Sendable, Equatable {
    var changes = false
    var people = false
    var locations = false
    /// How many of the newest items get a small picture in Drime (0: none). The in-app server shows pictures anyway.
    var pictures = 0
    /// The files themselves
    var originals = false
}

/// Files of an item in Drime (`agent-files`), only while originals are shared.
struct AgentStored: Codable, Sendable, Equatable {
    struct File: Codable, Sendable, Equatable { var hash: String; var name: String; var bytes: Int64?; var mime: String }
    var original: File
    var current: File?
    var live: File?
    var stale: Bool?
}

/// One consistent view of the library, items oldest first.
struct AgentSnapshot: Sendable {
    var generation: Int64 = 0
    var written = ""
    var sharing = AgentSharing()
    var items: [AgentItem] = []
    var albums: [AgentAlbum] = []
    var people: [AgentPerson] = []
    /// person → how their group hangs together
    var fits: [String: AgentFit] = [:]
    var duplicates: [AgentDuplicateGroup] = []
    var storage = AgentStorage()
    var stored: [String: AgentStored] = [:]
}

// MARK: Changes

/// A person as the agent saw them
struct AgentWho: Codable, Sendable, Equatable { var id: String; var was: String }
struct AgentCaption: Codable, Sendable, Equatable { var id: String; var was: String; var text: String }

/// One change. Which fields count depends on `op`; `was` is the value the agent saw (three-way comparison).
struct AgentOp: Codable, Sendable, Equatable {
    var op: String
    var value: Bool?
    var items: [String]?
    var captions: [AgentCaption]?
    var album: String?
    var person: String?
    var was: String?
    var name: String?
    var change: String?
    /// add_to_person: the person the photos are taken from
    var from: String?
    /// merge_people: those who become `person`
    var others: [AgentWho]?
    /// Only in the app's own operations that take something back
    var undo: String?

    init(_ op: String, value: Bool? = nil, items: [String]? = nil, captions: [AgentCaption]? = nil, album: String? = nil,
         person: String? = nil, was: String? = nil, name: String? = nil, change: String? = nil, from: String? = nil,
         others: [AgentWho]? = nil, undo: String? = nil) {
        self.op = op; self.value = value; self.items = items; self.captions = captions; self.album = album
        self.person = person; self.was = was; self.name = name; self.change = change
        self.from = from; self.others = others; self.undo = undo
    }

    /// People an agent makes have the ID it chose: made twice after an interruption, it is the same one.
    static let newPerson = "person-ai-"

    static let requests: Set<String> = ["delete_items", "free_up", "delete_album"]
    var isRequest: Bool { Self.requests.contains(op) }

    /// nil when the op can be tried, else why not (reported to the agent).
    var problem: String? {
        func idList(_ l: [String]?) -> String? {
            guard let l, !l.isEmpty else { return "No items given." }
            guard l.count <= AgentFormat.maxItemsPerOp else { return "Too many items (at most \(AgentFormat.maxItemsPerOp))." }
            return l.allSatisfy(AgentText.isID) ? nil : "Not a valid item ID."
        }
        func text(_ s: String?, _ max: Int, empty: Bool = false) -> String? {
            guard let s else { return "A name or text is missing." }
            if !empty, s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "The name is empty." }
            return s.count <= max ? nil : "The text is too long (at most \(max) characters)."
        }
        func id(_ s: String?, _ what: String) -> String? { s.map(AgentText.isID) == true ? nil : "The \(what) ID is missing or not valid." }
        switch op {
        case "set_favorite": return value == nil ? "The value is missing." : idList(items)
        case "set_captions":
            guard let c = captions, !c.isEmpty else { return "No captions given." }
            guard c.count <= AgentFormat.maxItemsPerOp else { return "Too many items (at most \(AgentFormat.maxItemsPerOp))." }
            for x in c {
                guard AgentText.isID(x.id) else { return "Not a valid item ID." }
                if let p = text(x.text, AgentFormat.maxCaption, empty: true) { return p }
            }
            return nil
        case "create_album":
            guard let a = album, a.hasPrefix("new-"), AgentText.isID(a) else { return "The new album's ID is missing or not valid." }
            if let p = text(name, AgentFormat.maxName) { return p }
            return items?.isEmpty == false ? idList(items) : nil
        case "rename_album": return id(album, "album") ?? (was == nil ? "The previous name is missing." : text(name, AgentFormat.maxName))
        case "add_to_album", "remove_from_album": return id(album, "album") ?? idList(items)
        case "name_person": return id(person, "person") ?? (was == nil ? "The previous name is missing." : text(name, AgentFormat.maxName, empty: true))
        case "create_person":
            guard let p = person, p.hasPrefix(Self.newPerson), AgentText.isID(p) else { return "The new person's ID is missing or not valid." }
            return idList(items) ?? (name == nil ? nil : text(name, AgentFormat.maxName, empty: true))
        case "add_to_person": return id(person, "person") ?? (from == nil ? nil : id(from, "other person's")) ?? idList(items)
        case "remove_from_person": return id(person, "person") ?? idList(items)
        case "merge_people":
            guard let l = others, !l.isEmpty else { return "No other people given." }
            guard l.count <= 100 else { return "Too many people (at most 100)." }
            return id(person, "person") ?? (l.allSatisfy { AgentText.isID($0.id) } ? nil : "Not a valid person ID.")
        case "hide_person": return id(person, "person") ?? (was == nil ? "The person's name is missing." : nil)
        case "delete_items", "free_up": return idList(items)
        case "delete_album": return id(album, "album") ?? (was == nil ? "The album's name is missing." : nil)
        case "cancel": return AgentText.isChangeID(change ?? "") ? nil : "The change ID is not valid."
        default: return "This version of the app does not know this kind of change."
        }
    }
}

/// One file of `agent-changes/`: written once by the Worker, never edited.
struct AgentChange: Sendable {
    var id: String
    var created: String?
    var base: Int64
    var client: String?
    var note: String?
    /// nil: an entry that could not be read (rejected on its own, the others still count)
    var ops: [AgentOp?]

    struct Rejected: Error, Equatable { let id: String?; let reason: String }

    /// The change ID in a file name ("chg_….json", also after Drime renamed a clash to "chg_… (1).json").
    static func id(fromFile name: String) -> String? {
        guard name.hasPrefix("chg_") else { return nil }
        let id = String(name.prefix { $0 != "." && $0 != " " })
        return AgentText.isChangeID(id) ? id : nil
    }

    static func parse(_ data: Data, file: String) throws -> AgentChange {
        let named = id(fromFile: file)
        guard data.count <= AgentFormat.maxChangeBytes else { throw Rejected(id: named, reason: "The change file is too large.") }
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data), raw.format == "homeroll-agent-change" else {
            throw Rejected(id: named, reason: "The change file could not be read.")
        }
        guard AgentText.isChangeID(raw.id) else { throw Rejected(id: named, reason: "The change has no valid ID.") }
        guard named == nil || named == raw.id else { throw Rejected(id: named, reason: "The change's ID does not match its file.") }
        guard raw.version == AgentFormat.version else {
            throw Rejected(id: raw.id, reason: "The change was made for another version of the app.")
        }
        guard !raw.ops.isEmpty else { throw Rejected(id: raw.id, reason: "The change is empty.") }
        guard raw.ops.count <= AgentFormat.maxOps else { throw Rejected(id: raw.id, reason: "Too many changes in one file.") }
        return AgentChange(id: raw.id, created: raw.created.map { AgentText.line($0, 40) }, base: raw.base ?? 0,
                           client: raw.client.map { AgentText.line($0, 60) }.flatMap { $0.isEmpty ? nil : $0 },
                           note: raw.note.map { AgentText.line($0, 300) }.flatMap { $0.isEmpty ? nil : $0 },
                           ops: raw.ops.map(\.value))
    }

    private struct Raw: Decodable {
        var format: String; var version: Int; var id: String; var created: String?; var base: Int64?
        var client: String?; var note: String?; var ops: [Lenient]
    }
    private struct Lenient: Decodable {
        let value: AgentOp?
        init(from d: Decoder) throws { value = try? AgentOp(from: d) }
    }
}

enum AgentText {
    static func isID(_ s: String) -> Bool {
        (1...80).contains(s.utf8.count) && s.utf8.allSatisfy { isWord($0) || $0 == 0x2E || $0 == 0x23 }
    }
    static func isChangeID(_ s: String) -> Bool {
        s.hasPrefix("chg_") && (20...68).contains(s.utf8.count) && s.utf8.allSatisfy(isWord)
    }
    private static func isWord(_ c: UInt8) -> Bool {
        (0x30...0x39).contains(c) || (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c) || c == 0x2D || c == 0x5F
    }
    /// One line without control or direction characters, for text of the agent shown in the app.
    static func line(_ s: String, _ max: Int) -> String {
        let clean = String(String.UnicodeScalarView(s.unicodeScalars.map { u -> Unicode.Scalar in
            if u.value == 0x200D { return u }   // joins emoji
            switch u.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate: return " "
            default: return u
            }
        }))
        let one = clean.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return one.count > max ? String(one.prefix(max)) + "…" : one
    }
    /// A name as it is stored: one line, trimmed.
    static func name(_ s: String) -> String { line(s, AgentFormat.maxName) }
}

// MARK: What happened to them

enum AgentStatus: String, Codable, Sendable {
    case applied, partial, skipped, rejected, declined, cancelled, undone, failed
    case waiting = "waiting_for_review"
}

struct AgentOpResult: Codable, Sendable, Equatable {
    var op: String
    var status: AgentStatus = .applied
    var applied = 0
    /// Already as asked for
    var already: Int?
    var skipped: Int?
    var rejected: Int?
    var reasons: [String]?

    mutating func skip(_ n: Int, _ why: String) { if n > 0 { skipped = (skipped ?? 0) + n; note(why) } }
    mutating func reject(_ n: Int, _ why: String) { if n > 0 { rejected = (rejected ?? 0) + n; note(why) } }
    mutating func note(_ why: String) {
        if reasons?.contains(why) != true, (reasons?.count ?? 0) < 6 { reasons = (reasons ?? []) + [why] }
    }
    /// The status the numbers say
    mutating func settle() {
        let done = applied + (already ?? 0), not = (skipped ?? 0) + (rejected ?? 0)
        if done > 0 { status = not > 0 ? .partial : .applied }
        else if not > 0 { status = (skipped ?? 0) > 0 ? .skipped : .rejected }
        else { status = .applied }
    }
    static func rejected(_ op: String, _ why: String) -> AgentOpResult {
        AgentOpResult(op: op, status: .rejected, rejected: 1, reasons: [why])
    }
}

/// `agent-results-v1.json`: what the Worker reports back to the agent.
struct AgentResults: Codable, Sendable {
    struct Change: Codable, Sendable {
        var id: String
        var status: AgentStatus
        /// Catalogs from this generation on show the change.
        var generation: Int64
        var at: String
        var note: String?
        var ops: [AgentOpResult]
    }
    var format = "homeroll-agent-results"
    var version = AgentFormat.version
    var updated = ""
    /// Albums the agent made ("new-…") → their ID in the library
    var albumIDs: [String: String] = [:]
    var changes: [Change] = []
    enum CodingKeys: String, CodingKey { case format, version, updated, changes, albumIDs = "album_ids" }
}

// MARK: State on the iPhone

/// One change file, with what became of it (the history in Settings).
struct AgentBatch: Codable, Sendable, Identifiable, Equatable {
    var id: String
    var received: Date
    var client: String?
    var note: String?
    /// Operations in the file; fewer results than that means it was interrupted and goes on where it stopped.
    var count: Int
    var results: [AgentOpResult] = []
    /// What takes the batch back, last change first
    var undo: [AgentOp] = []
    var generation: Int64 = 0
    var undone: Bool?
    var attempts: Int?
    /// Set right before an album is made: found again after a crash in between instead of made twice
    var creating: String?
    /// Album IDs with the same name that already existed before `creating` started
    var creatingBefore: [String]?
    /// Came through this phone's own server, not through the queue in Drime
    var local: Bool?

    var finished: Bool { results.count >= count }
    var waiting: Bool { results.contains { $0.status == .waiting } }
    var canUndo: Bool { finished && !undo.isEmpty && undone != true }

    var status: AgentStatus {
        if undone == true { return .undone }
        let all = Set(results.map(\.status))
        if all.contains(.waiting) { return .waiting }
        if all.count == 1, let only = all.first { return only }
        if all.contains(.applied) || all.contains(.partial) { return .partial }
        for s in [AgentStatus.failed, .declined, .cancelled, .skipped] where all.contains(s) { return s }
        return .rejected
    }
}

/// Something only the owner may do: waits in the app.
struct AgentRequest: Codable, Sendable, Identifiable, Equatable {
    var change: String
    var index: Int
    var kind: String            // delete_items | free_up | delete_album
    var items: [String]
    var album: String?
    var albumName: String?
    var client: String?
    var note: String?
    var received: Date
    var id: String { "\(change)#\(index)" }
}

/// `Application Support/Drime/agent/state.json`. New fields must be Optional (see CLAUDE.md).
struct AgentState: Codable, Sendable {
    /// Drime account these belong to
    var account: String?
    var generation: Int64 = 0
    /// "new-…" → library album ID
    var albumIDs: [String: String] = [:]
    var batches: [AgentBatch] = []
    var requests: [AgentRequest] = []
    /// Finished change IDs older than the history kept in `batches`
    var seen: [String] = []
    /// Results that are not in Drime yet
    var resultsDirty: Bool?

    static let history = 200

    func batch(_ id: String) -> AgentBatch? { batches.first { $0.id == id } }

    mutating func put(_ b: AgentBatch) {
        if let i = batches.firstIndex(where: { $0.id == b.id }) { batches[i] = b } else { batches.append(b) }
        resultsDirty = true
        while batches.count > Self.history, let i = batches.firstIndex(where: { $0.finished && !$0.waiting }) {
            seen.append(batches.remove(at: i).id)
        }
        if seen.count > 2_000 { seen.removeFirst(seen.count - 2_000) }
    }

    func results(now: Date = Date()) -> AgentResults {
        var r = AgentResults()
        r.updated = AgentTime.iso(now)
        r.changes = batches.filter(\.finished).map {
            .init(id: $0.id, status: $0.status, generation: $0.generation, at: AgentTime.iso($0.received), note: $0.note, ops: $0.results)
        }
        r.albumIDs = albumIDs
        return r
    }
}

enum AgentTime {
    /// "2026-07-15T15:30:00+02:00" ("Z" for GMT). By hand: a date formatter takes seconds for a whole library.
    static func iso(_ d: Date, offset: Int = 0) -> String {
        let offset = abs(offset) <= 14 * 3600 ? offset / 60 * 60 : 0
        let t = Int(max(-60_000_000_000, min(200_000_000_000, d.timeIntervalSince1970.rounded(.down)))) + offset
        var days = t / 86_400, rest = t % 86_400
        if rest < 0 { rest += 86_400; days -= 1 }
        // civil date from days since 1970 (proleptic Gregorian)
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1, month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        func two(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
        let zone = offset == 0 ? "Z" : "\(offset < 0 ? "-" : "+")\(two(abs(offset) / 3600)):\(two(abs(offset) / 60 % 60))"
        let y = String(repeating: "0", count: max(0, 4 - String(max(0, year)).count)) + String(max(0, year))
        return "\(y)-\(two(month))-\(two(day))T\(two(rest / 3600)):\(two(rest / 60 % 60)):\(two(rest % 60))\(zone)"
    }
}

enum AgentCoding {
    static func encode<T: Encodable>(_ v: T) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(v)
    }
}
