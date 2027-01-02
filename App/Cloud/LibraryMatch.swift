import Foundation

// Is the library found on a cloud this one? (docs/devices-format.md, section 10; fotos#233, answer 45)
// Foundation only – tested by scripts/check-clouds.swift.

enum LibraryMatch {
    /// A device folder found there
    struct Folder: Equatable, Sendable {
        var name: String
        var deviceID: String?
        /// "iPhone", "iPad" or "android". nil: not known
        var kind: String?
        var lastSeen: Double?
        var hashes: Set<String>
    }
    struct Mine: Sendable {
        var libraryID: String?
        var deviceID: String
        var kind: String
        var hashes: Set<String>
    }
    enum Result: Equatable, Sendable {
        case empty, same, different
        /// Offer to merge these folders, never without a yes
        case almost([String])
    }

    static let quietDays = 30.0
    static let fewest = 20

    static func kind(platform: String, model: String) -> String? {
        if platform == "android" { return "android" }
        return ["iPhone", "iPad"].first { model.hasPrefix($0) }
    }

    static func match(libraryID: String?, folders: [Folder], mine: Mine, now: Double) -> Result {
        if let libraryID, libraryID == mine.libraryID { return .same }
        if folders.isEmpty { return libraryID == nil ? .empty : .different }
        let close = folders.filter { almost($0, mine, now: now) }.map(\.name)
        return close.isEmpty ? .different : .almost(close)
    }

    private static func almost(_ f: Folder, _ mine: Mine, now: Double) -> Bool {
        if f.deviceID == mine.deviceID { return true }
        if let k = f.kind, k != mine.kind { return false }
        if let seen = f.lastSeen, now - seen < quietDays * 86_400 { return false }
        let smaller = min(f.hashes.count, mine.hashes.count)
        return smaller >= fewest && f.hashes.intersection(mine.hashes).count * 2 >= smaller
    }
}
