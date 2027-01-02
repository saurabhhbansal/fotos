import Foundation

// The devices of one library in Drime (docs/devices-format.md, sections 2 and 3), the part without iOS.
// Foundation only – tested by scripts/check-devices.swift.

/// One device as "fotos-devices.json" has it. What this version doesn't know stays in `raw` and is written back.
struct DeviceEntry: Equatable, Sendable, Identifiable {
    private(set) var raw: [String: DeviceValue]

    init?(_ raw: [String: DeviceValue]) {
        guard let id = raw["deviceId"]?.string, !id.isEmpty else { return nil }
        self.raw = raw
    }
    init(id: String, platform: String, name: String, model: String, now: Double) {
        raw = ["deviceId": .string(id), "platform": .string(platform), "displayName": .string(name), "model": .string(model),
               "changedAt": .double(now), "lastSeen": .double(now)]
    }

    var id: String { raw["deviceId"]?.string ?? "" }
    var platform: String { raw["platform"]?.string ?? "" }
    var name: String { get { raw["displayName"]?.string ?? "" } set { raw["displayName"] = .string(newValue) } }
    var model: String { get { raw["model"]?.string ?? "" } set { raw["model"] = .string(newValue) } }
    var folderID: Int64? { get { raw["folderId"]?.int } set { raw["folderId"] = newValue.map { .int($0) } } }
    /// From the top of the workspace: "Camera uploads/iPhone"
    var folderPath: String? { get { raw["folderPath"]?.string } set { raw["folderPath"] = newValue.map { .string($0) } } }
    /// Only for a folder that lies in another workspace than this file (backups from before "one workspace, one library")
    var workspace: Int64? { get { raw["workspaceId"]?.int } set { raw["workspaceId"] = newValue.map { .int($0) } } }
    var claimedAt: Double { get { raw["claimedAt"]?.number ?? 0 } set { raw["claimedAt"] = .double(newValue) } }
    var changedAt: Double { get { raw["changedAt"]?.number ?? 0 } set { raw["changedAt"] = .double(newValue) } }
    var lastSeen: Double { get { raw["lastSeen"]?.number ?? 0 } set { raw["lastSeen"] = .double(newValue) } }
    var replaces: [String] {
        get { raw["replaces"]?.array?.compactMap(\.string) ?? [] }
        set { raw["replaces"] = newValue.isEmpty ? nil : .array(newValue.map { .string($0) }) }
    }
    var earlierFolders: [Int64] {
        get { raw["earlierFolders"]?.array?.compactMap(\.int) ?? [] }
        set { raw["earlierFolders"] = newValue.isEmpty ? nil : .array(newValue.map { .int($0) }) }
    }
    var hasFolder: Bool { folderID != nil || folderPath?.isEmpty == false }

    /// No folder any more; the one there was stays known.
    mutating func leaveFolder() {
        if let f = folderID, !earlierFolders.contains(f) { earlierFolders.append(f) }
        folderID = nil; folderPath = nil; workspace = nil; raw["claimedAt"] = nil
    }
    mutating func take(folder: Int64, path: String, workspace w: Int64?, now: Double) {
        if folderID != folder { leaveFolder(); claimedAt = now }
        folderID = folder; folderPath = path; workspace = w
        earlierFolders.removeAll { $0 == folder }
    }
}

/// Any JSON value (the file may hold fields of a newer version)
enum DeviceValue: Codable, Equatable, Sendable {
    case null, bool(Bool), int(Int64), double(Double), string(String), array([DeviceValue]), object([String: DeviceValue])

    init(from d: Decoder) throws {
        let c = try d.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([String: DeviceValue].self) { self = .object(v) }
        else { self = .array(try c.decode([DeviceValue].self)) }
    }
    func encode(to e: Encoder) throws {
        var c = e.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
    var string: String? { if case .string(let s) = self { return s }; return nil }
    var int: Int64? { if case .int(let i) = self { return i }; return nil }
    var array: [DeviceValue]? { if case .array(let a) = self { return a }; return nil }
    var object: [String: DeviceValue]? { if case .object(let o) = self { return o }; return nil }
    var number: Double? {
        switch self { case .int(let i): Double(i); case .double(let d): d; default: nil }
    }
}

struct DeviceList: Equatable, Sendable {
    static let name = "fotos-devices.json"
    /// Also " (1)", which Drime may add to a name that is taken
    static func matches(_ n: String) -> Bool {
        let l = n.lowercased()
        return l == name || (l.hasPrefix("fotos-devices (") && l.hasSuffix(").json"))
    }

    private var top: [String: DeviceValue] = ["version": .int(1)]
    private(set) var devices: [DeviceEntry] = []
    /// Entries this version can't make sense of: written back as they are
    private var odd: [DeviceValue] = []

    init() {}
    /// nil: not such a file
    static func read(_ d: Data) -> DeviceList? {
        guard d.count < 1 << 20, let o = (try? JSONDecoder().decode(DeviceValue.self, from: d))?.object, let l = o["devices"]?.array else { return nil }
        var out = DeviceList()
        out.top = o; out.top["devices"] = nil
        for v in l {
            if let e = v.object.flatMap(DeviceEntry.init) { out.add(e) } else { out.odd.append(v) }
        }
        return out
    }
    func data() throws -> Data {
        var o = top
        o["devices"] = .array(devices.map { .object($0.raw) } + odd)
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try e.encode(DeviceValue.object(o))
    }

    subscript(_ id: String) -> DeviceEntry? { devices.first { $0.id == id } }

    /// Of two entries of one device the later counts.
    mutating func add(_ e: DeviceEntry) {
        if let i = devices.firstIndex(where: { $0.id == e.id }) {
            if e.changedAt > devices[i].changedAt { devices[i] = e }
        } else { devices.append(e); devices.sort { $0.id < $1.id } }
    }
    mutating func add(_ l: DeviceList) {
        for (k, v) in l.top where top[k] == nil { top[k] = v }
        l.devices.forEach { add($0) }
        for v in l.odd where !odd.contains(v) { odd.append(v) }
    }

    // MARK: Whose folder is it

    static func sameFolder(_ a: DeviceEntry, _ b: DeviceEntry) -> Bool {
        if let x = a.folderID, let y = b.folderID { return x == y }
        guard a.workspace == b.workspace, let x = a.folderPath, let y = b.folderPath, !x.isEmpty else { return false }
        return x.compare(y, options: .caseInsensitive) == .orderedSame
    }

    private static func owner(_ all: [DeviceEntry]) -> DeviceEntry? {
        // took the place of the other one (if both say so, who said it later)
        func gone(_ e: DeviceEntry) -> Bool {
            all.contains { $0.id != e.id && $0.replaces.contains(e.id) && !(e.replaces.contains($0.id) && e.claimedAt > $0.claimedAt) }
        }
        let left = all.filter { !gone($0) }
        return (left.isEmpty ? all : left).min { ($0.claimedAt, $0.id) < ($1.claimedAt, $1.id) }
    }
    /// The device the folder of this entry belongs to (itself, if nobody else wants it)
    func owner(of e: DeviceEntry) -> DeviceEntry? {
        guard e.hasFolder else { return nil }
        return Self.owner(devices.filter { $0.id != e.id && $0.hasFolder && Self.sameFolder($0, e) } + [e])
    }
    /// Who has this folder, if anybody
    func owner(folder id: Int64, path: String? = nil, workspace: Int64? = nil) -> DeviceEntry? {
        var e = DeviceEntry(id: "?", platform: "", name: "", model: "", now: 0)
        e.folderID = id; e.folderPath = path; e.workspace = workspace
        return Self.owner(devices.filter { $0.hasFolder && Self.sameFolder($0, e) })
    }

    /// Nobody but this device ever backed up to its folder, as far as anybody knows.
    func alone(_ id: String) -> Bool {
        guard let me = self[id], me.hasFolder, owner(of: me)?.id == id else { return false }
        return !devices.contains { d in
            d.id != id && (Self.sameFolder(d, me) || me.folderID.map { d.earlierFolders.contains($0) } == true || me.replaces.contains(d.id))
        }
    }

    /// A name nobody has: "iPhone", "iPhone (2)" …
    static func free(_ wanted: String, taken: [String]) -> String {
        guard LocationRules.match(wanted, in: taken) != nil else { return wanted }
        var n = 2
        while LocationRules.match("\(wanted) (\(n))", in: taken) != nil { n += 1 }
        return "\(wanted) (\(n))"
    }

    /// What a device is called: what its owner named it, else the name of its folder in "Camera uploads" (`path`, which
    /// Drime's app may have made, "iPhone 17 Pro"), so that the two don't read as two things. iOS itself only says "iPhone".
    static func name(given: String?, path: String, fallback: String) -> String {
        if let given { return given }
        let parts = path.split(separator: "/").map(String.init)
        return parts.count == 2 && parts[0] == LocationRules.standard ? parts[1] : fallback
    }

    /// Updated from a version that took the only folder there was: does the folder this device has stored count as its own?
    /// `sent`: its own backup put something there. A folder with the name of the other kind of device never does: an iPad had taken over
    /// the iPhone's folder.
    static func keeps(_ stored: String, kind: String, enabled: Bool, sent: Bool) -> Bool {
        guard !stored.isEmpty, enabled || sent else { return false }
        func says(_ k: String) -> Bool { stored.range(of: k, options: .caseInsensitive) != nil }
        let other = kind == "iPad" ? "iPhone" : "iPad"
        return says(kind) || !says(other)
    }
}

/// Which device's folder a file lies in. `CloudItem.folder` names it.
struct DeviceFolders: Equatable, Sendable {
    /// Device and folder as the listing names it, deepest first
    let places: [Place]
    struct Place: Equatable, Sendable { let device: String; let folder: String; let mine: Bool }

    init(_ places: [Place] = []) {
        self.places = places.filter { !$0.folder.isEmpty }.sorted { ($0.folder.count, $0.device) > ($1.folder.count, $1.device) }
    }
    func place(_ folder: String) -> Place? {
        places.first { folder == $0.folder || folder.hasPrefix($0.folder + "/") }
    }
    /// The other device this file belongs to. nil: this device's, or a folder nobody has claimed
    func foreign(_ folder: String) -> String? { place(folder).flatMap { $0.mine ? nil : $0.device } }
}
