import Foundation

/// What one device can't do without in Drime: `Camera uploads/fotos-relied-<device>.json` (docs/devices-format.md, 9). Foundation only –
/// tested by scripts/check-devices.swift.
struct RelianceList: Equatable, Sendable {
    static let prefix = "fotos-relied-"
    static let maxBytes: Int64 = 32 << 20
    static func name(_ device: String) -> String { "\(prefix)\(device).json" }
    static func matches(_ n: String) -> Bool { n.lowercased().hasPrefix(prefix) && n.lowercased().hasSuffix(".json") }

    /// With fields of newer versions, which are written back
    private var raw: [String: DeviceValue]
    private(set) var device: String
    /// Files whose only original is in Drime, because this device removed it
    var freed: Set<Int64>
    /// Files outside its own folder that its photos rely on
    var uses: Set<Int64>
    /// Devices the owner no longer uses, and when they said so
    var unused: [String: Double]
    var at: Double

    init(device: String) { raw = ["version": .int(1)]; self.device = device; freed = []; uses = []; unused = [:]; at = 0 }

    /// nil: not such a file, or not readable
    static func read(_ d: Data) -> RelianceList? {
        guard Int64(d.count) <= maxBytes, let o = (try? JSONDecoder().decode(DeviceValue.self, from: d))?.object,
              let device = o["deviceId"]?.string, !device.isEmpty, let at = o["at"]?.number, let freed = o["freed"]?.array, let uses = o["uses"]?.array else { return nil }
        var l = RelianceList(device: device)
        l.raw = o; l.at = at
        // (an entry this version can't read protects something it can't name: then it is no list to rely on)
        guard (freed + uses).allSatisfy({ $0.int != nil }) else { return nil }
        l.freed = Set(freed.compactMap(\.int)); l.uses = Set(uses.compactMap(\.int))
        for x in o["unused"]?.array ?? [] { if let x = x.object, let id = x["deviceId"]?.string { l.unused[id] = x["at"]?.number ?? 0 } }
        return l
    }
    func data() throws -> Data {
        var o = raw
        o["deviceId"] = .string(device); o["at"] = .double(at)
        o["freed"] = .array(freed.sorted().map { .int($0) }); o["uses"] = .array(uses.sorted().map { .int($0) })
        o["unused"] = unused.isEmpty ? nil : .array(unused.sorted { $0.key < $1.key }.map { .object(["deviceId": .string($0.key), "at": .double($0.value)]) })
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        return try e.encode(DeviceValue.object(o))
    }
    /// Says the same, whenever it was written
    func same(as l: RelianceList) -> Bool { freed == l.freed && uses == l.uses && unused == l.unused }
}

/// A photo that was deleted in Apple's Photos: do its files in Drime go as well? (docs/devices-format.md, 9)
enum GalleryRules {
    enum Verdict: Equatable {
        case trash
        /// Another device removed the original to free space, or to hide it: only in Drime now
        case freedElsewhere
        /// Another device needs a file, or a photo on this one may be the same and is not backed up yet
        case wait
    }

    /// The devices that have a say: not this one, none the owner no longer uses, none another one has taken the place of.
    static func others(_ l: DeviceList, lists: [RelianceList], me: String) -> [DeviceEntry] {
        let replaced = Set(l.devices.flatMap(\.replaces))
        return l.devices.filter { d in
            d.id != me && !replaced.contains(d.id) && !lists.contains { ($0.unused[d.id] ?? -1) >= d.lastSeen }
        }
    }
    /// Whose lists count: also that of a device which has dropped out of the list of devices, for its photos may still depend on it.
    static func heard(_ l: DeviceList, lists: [RelianceList], me: String) -> [RelianceList] {
        let replaced = Set(l.devices.flatMap(\.replaces))
        return lists.filter { x in
            let seen = l.devices.first { $0.id == x.device }?.lastSeen ?? x.at
            return x.device != me && !replaced.contains(x.device) && !lists.contains { ($0.unused[x.device] ?? -1) >= seen }
        }
    }
    /// Nothing happens by itself while one of them has not said what it needs.
    static func allKnown(_ others: [DeviceEntry], lists: [RelianceList]) -> Bool {
        others.allSatisfy { d in lists.contains { $0.device == d.id } }
    }

    /// `smallCopy`: it was freed here before, and the small copy in Photos was deleted. `twin`: a photo of its name and time is on the iPhone,
    /// and the backup doesn't know it yet. `own`: what this device's own list in Drime calls freed. The other Fotos app on this iPhone writes it
    /// as well, and what that one removed looks like a deletion here.
    static func verdict(_ files: Set<Int64>, smallCopy: Bool, twin: Bool, heard said: [RelianceList], own: Set<Int64> = [], now: Double) -> Verdict {
        if twin { return .wait }
        if !smallCopy, !own.isDisjoint(with: files) { return .freedElsewhere }
        if said.contains(where: { !$0.freed.isDisjoint(with: files) }) { return smallCopy ? .wait : .freedElsewhere }
        return said.contains { now - $0.at < 30 * 86_400 && !$0.uses.isDisjoint(with: files) } ? .wait : .trash
    }

    /// What an installation before this one (or the other Fotos app) said it freed, and this one knows nothing about yet: it stays said
    /// (docs/devices-format.md, 9). `known`: files of photos that are on the device, or freed here as well.
    static func carried(_ earlier: Set<Int64>, known: Set<Int64>) -> Set<Int64> { earlier.subtracting(known) }

    /// A device that can't see all its photos takes nothing out of `uses`: one it can't see may still be there (docs/devices-format.md, 9).
    static func uses(_ now: Set<Int64>, before: Set<Int64>, seesAll: Bool) -> Set<Int64> { seesAll ? now : now.union(before) }

    /// So many at once are rather an accident, or iCloud Photos was switched off: the app asks first.
    static func asks(_ going: Int, of backedUp: Int) -> Bool { going > 100 || (going >= 10 && going * 4 > backedUp) }

    /// How long after the deletion was noticed
    static let pause: Double = 3600
    /// How long a photo that is recovered gets its files back from the trash
    static let kept: Double = 60 * 86_400
}
