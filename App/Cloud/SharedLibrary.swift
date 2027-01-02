import Foundation

// Which library this is and which clouds it is on: "Camera uploads/fotos-library.json" (docs/devices-format.md, section 10).
// Foundation only – tested by scripts/check-clouds.swift.

/// Made when a second cloud is connected; without it a library is on Drime only. What this version doesn't know stays and is written back.
struct SharedLibrary: Equatable, Sendable {
    static let name = "fotos-library.json"
    static let version: Int64 = 1
    /// Also " (1)", which Drime may add to a name that is taken
    static func matches(_ n: String) -> Bool {
        let l = n.lowercased()
        return l == name || (l.hasPrefix("fotos-library (") && l.hasSuffix(").json"))
    }

    struct Cloud: Equatable, Sendable, Identifiable {
        private(set) var raw: [String: DeviceValue]

        init?(_ raw: [String: DeviceValue]) {
            guard raw["cloudId"]?.string?.isEmpty == false, raw["kind"]?.string?.isEmpty == false else { return nil }
            self.raw = raw
        }
        init(id: String, kind: String, device: String? = nil, now: Double) {
            raw = ["cloudId": .string(id), "kind": .string(kind), "addedAt": .double(now), "changedAt": .double(now)]
            raw["device"] = device.map { .string($0) }
        }

        var id: String { raw["cloudId"]?.string ?? "" }
        var kind: String { raw["kind"]?.string ?? "" }
        /// Only this device uses it (a drive)
        var device: String? { raw["device"]?.string }
        var changedAt: Double { raw["changedAt"]?.number ?? 0 }
        var removed: Bool { raw["removedAt"]?.number != nil }

        /// The entry stays, or an older copy of the file would bring the cloud back.
        mutating func remove(now: Double) {
            raw["removedAt"] = .double(now); raw["changedAt"] = .double(max(now, changedAt + 0.001))
        }
    }

    private var top: [String: DeviceValue] = ["version": .int(SharedLibrary.version)]
    private(set) var clouds: [Cloud] = []
    /// Entries this version can't make sense of: written back as they are
    private var odd: [DeviceValue] = []

    init() {}
    init(id: String, now: Double) {
        top["libraryId"] = .string(id); top["createdAt"] = .double(now)
    }

    var id: String? { top["libraryId"]?.string }
    private var createdAt: Double { top["createdAt"]?.number ?? .greatestFiniteMagnitude }
    var main: String? { top["main"]?.object?["cloudId"]?.string }
    private var mainChangedAt: Double { top["main"]?.object?["changedAt"]?.number ?? 0 }
    mutating func setMain(_ cloud: String, now: Double) {
        top["main"] = .object(["cloudId": .string(cloud), "changedAt": .double(max(now, mainChangedAt + 0.001))])
    }

    /// nil: not such a file
    static func read(_ d: Data) -> SharedLibrary? {
        guard d.count < 1 << 20, let o = (try? JSONDecoder().decode(DeviceValue.self, from: d))?.object,
              o["version"]?.int != nil, let l = o["clouds"]?.array else { return nil }
        var out = SharedLibrary()
        out.top = o; out.top["clouds"] = nil
        for v in l {
            if let c = v.object.flatMap(Cloud.init) { out.add(c) } else { out.odd.append(v) }
        }
        return out
    }
    func data() throws -> Data {
        var o = top
        o["clouds"] = .array(clouds.map { .object($0.raw) } + odd)
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try e.encode(DeviceValue.object(o))
    }

    /// Of two entries of one cloud the later counts.
    mutating func add(_ c: Cloud) {
        if let i = clouds.firstIndex(where: { $0.id == c.id }) {
            if c.changedAt > clouds[i].changedAt { clouds[i] = c }
        } else { clouds.append(c); clouds.sort { $0.id < $1.id } }
    }
    /// Two copies of the file. The library that was made first keeps its ID.
    mutating func add(_ l: SharedLibrary) {
        if let other = l.id, id == nil || (l.createdAt, other) < (createdAt, id!) {
            top["libraryId"] = l.top["libraryId"]; top["createdAt"] = l.top["createdAt"]
        }
        if l.main != nil, main == nil || (l.mainChangedAt, l.main!) > (mainChangedAt, main!) { top["main"] = l.top["main"] }
        top["version"] = .int(max(top["version"]?.int ?? 1, l.top["version"]?.int ?? 1))
        for (k, v) in l.top where top[k] == nil { top[k] = v }
        l.clouds.forEach { add($0) }
        for v in l.odd where !odd.contains(v) { odd.append(v) }
    }

    /// Must this device keep every original? Yes if the library is on a cloud it can't check, or says something it can't understand.
    func holdsOriginals(device: String?, canCheck: (Cloud) -> Bool) -> Bool {
        if (top["version"]?.int ?? 1) > Self.version || !odd.isEmpty { return true }
        return clouds.contains { !$0.removed && ($0.device == nil || $0.device == device) && !canCheck($0) }
    }
}
