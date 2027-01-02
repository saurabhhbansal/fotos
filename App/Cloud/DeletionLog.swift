import Foundation

// What was deleted, restored and added again: "Camera uploads/fotos-deletions-<deviceId>.json" (docs/devices-format.md, section 10).
// Foundation only – tested by scripts/check-clouds.swift.

/// One device's file, or all of them combined. Entries are only ever added.
struct DeletionLog: Equatable, Sendable {
    enum Action: String, Sendable {
        case restore, delete, purge
        /// Of two at the same moment the one that loses less counts.
        fileprivate var rank: Int { switch self { case .restore: 2; case .delete: 1; case .purge: 0 } }
    }
    struct State: Equatable, Sendable { let action: Action; let at: Double }

    static func name(of device: String) -> String { "fotos-deletions-\(device).json" }
    static func matches(_ n: String) -> Bool {
        let l = n.lowercased()
        return l.hasPrefix("fotos-deletions-") && l.hasSuffix(".json")
    }

    private var top: [String: DeviceValue] = ["version": .int(1)]
    private(set) var entries: [DeviceValue] = []

    init() {}
    static func read(_ d: Data) -> DeletionLog? {
        guard d.count < 1 << 26, let o = (try? JSONDecoder().decode(DeviceValue.self, from: d))?.object, let l = o["entries"]?.array else { return nil }
        var out = DeletionLog()
        out.top = o; out.top["entries"] = nil
        out.entries = l
        return out
    }
    func data() throws -> Data {
        var o = top
        o["entries"] = .array(entries)
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return try e.encode(DeviceValue.object(o))
    }

    mutating func add(_ action: Action, photo: String, at: Double) {
        entries.append(.object(["photo": .string(photo), "action": .string(action.rawValue), "at": .double(at)]))
    }
    mutating func add(_ other: DeletionLog) {
        var have = Set(entries.map(Self.key))
        for e in other.entries where have.insert(Self.key(e)).inserted { entries.append(e) }
    }
    private static func key(_ e: DeviceValue) -> String {
        guard let o = e.object, let p = o["photo"]?.string, let a = o["action"]?.string, let t = o["at"]?.number else { return String(describing: e) }
        return "\(p)\n\(a)\n\(t)"
    }

    /// What was done last with each photo
    var states: [String: State] {
        var out: [String: State] = [:]
        for e in entries {
            guard let o = e.object, let photo = o["photo"]?.string, let at = o["at"]?.number else { continue }
            // an action of a newer version: nothing is removed because of it
            let action = o["action"]?.string.flatMap(Action.init) ?? .restore
            if let was = out[photo], (was.at, was.action.rank) >= (at, action.rank) { continue }
            out[photo] = State(action: action, at: at)
        }
        return out
    }
}
