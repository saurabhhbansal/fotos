import Foundation

// The files the app and the MCP server (mcp/homeroll-mcp.mjs) exchange through Drime's "HomeRoll Drime" folder.
// Foundation only: scripts/check-agents.sh compiles this file on Linux and macOS and runs it against the server.
// The format is described in docs/mcp.md; both sides ignore fields they do not know.

enum AgentFormat {
    static let version = 1
    static let catalogName = "agent-catalog-v1.json.deflate"
    static let catalogPrefix = "agent-catalog-v1"
    static let resultsName = "agent-results-v1.json"
    static let resultsPrefix = "agent-results-v1"
    static let changesFolder = "agent-changes"

    // Limits of a change file (the server keeps them too; a file from elsewhere is held to them here)
    static let maxChangeBytes = 1_000_000
    static let maxOps = 50
    static let maxItemsPerOp = 2_000
    static let maxName = 200
    static let maxCaption = 2_000

    /// Recognised text per item in the catalog
    static let catalogText = 1_000
}

// MARK: Catalog

/// What an AI agent may see of the library. Hidden items are left out by the builder, not marked.
struct AgentCatalog: Codable, Sendable {
    var format = "homeroll-agent-catalog"
    var version = AgentFormat.version
    /// Grows with every copy written; a change file names the one it was made from.
    var generation: Int64 = 0
    var written = ""
    var app = ""
    var allowChanges = false
    var includesLocation = false
    var items: [AgentItem] = []
    var albums: [AgentAlbum] = []
    var people: [AgentPerson] = []
    var duplicates: [AgentDuplicateGroup] = []
    var storage: AgentStorage?

    enum CodingKeys: String, CodingKey {
        case format, version, generation, written, app, items, albums, people, duplicates, storage
        case allowChanges = "allow_changes", includesLocation = "includes_location"
    }
}

struct AgentItem: Codable, Sendable, Equatable {
    var id: String
    /// Drime entry of the picture to show (the edited rendition when there is one)
    var entry: Int64?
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
    var text: String?
    var people: [String]?
    var `where`: String         // phone | freed | drime
    var backedUp: Bool
    var verified: Bool?
    var lat: Double?
    var lon: Double?

    enum CodingKeys: String, CodingKey {
        case id, entry, type, taken, name, size, w, h, dur, live, fav, cap, labels, tags, text, people, verified, lat, lon
        case `where`, backedUp = "backed_up"
    }
}

struct AgentAlbum: Codable, Sendable, Equatable { var id: String; var name: String; var items: [String] }
struct AgentPerson: Codable, Sendable, Equatable { var id: String; var name: String; var photos: Int }

struct AgentDuplicateGroup: Codable, Sendable, Equatable {
    var kind: String            // identical | similar
    var keep: String
    var reason: String
    var items: [String]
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

// MARK: Changes

struct AgentCaption: Codable, Sendable, Equatable { var id: String; var was: String; var text: String }
struct AgentPersonWas: Codable, Sendable, Equatable { var id: String; var was: String }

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
    var people: [AgentPersonWas]?
    var change: String?

    init(_ op: String, value: Bool? = nil, items: [String]? = nil, captions: [AgentCaption]? = nil, album: String? = nil,
         person: String? = nil, was: String? = nil, name: String? = nil, people: [AgentPersonWas]? = nil, change: String? = nil) {
        self.op = op; self.value = value; self.items = items; self.captions = captions; self.album = album
        self.person = person; self.was = was; self.name = name; self.people = people; self.change = change
    }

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
        case "merge_people":
            if let p = id(person, "person") { return p }
            guard was != nil, let o = people, !o.isEmpty else { return "The people to merge are missing." }
            guard o.count <= 50, o.allSatisfy({ AgentText.isID($0.id) && $0.id != person }) else { return "Not a valid person ID." }
            return nil
        case "not_person": return id(person, "person") ?? idList(items)
        case "delete_items", "free_up": return idList(items)
        case "delete_album": return id(album, "album") ?? (was == nil ? "The album's name is missing." : nil)
        case "cancel": return AgentText.isChangeID(change ?? "") ? nil : "The change ID is not valid."
        default: return "This version of the app does not know this kind of change."
        }
    }
}

/// One file of `agent-changes/`: written once by the server, never edited.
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
            throw Rejected(id: raw.id, reason: "The change was made by another version of the MCP server.")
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

/// `agent-results-v1.json`: what the server reports back to the agent.
struct AgentResults: Codable, Sendable {
    struct Change: Codable, Sendable {
        var id: String
        var status: AgentStatus
        /// Catalogs from this generation on show the change.
        var generation: Int64
        var at: String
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
    var catalogHash: String?
    var catalogWritten: Date?
    var hiddenHash: String?
    /// "new-…" → library album ID
    var albumIDs: [String: String] = [:]
    var batches: [AgentBatch] = []
    var requests: [AgentRequest] = []
    /// Applied change IDs beyond the history kept in `batches`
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
            .init(id: $0.id, status: $0.status, generation: $0.generation, at: AgentTime.iso($0.received), ops: $0.results)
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
