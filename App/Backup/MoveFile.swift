import Foundation

// What one install hands over to another on the way from the signed IPA to TestFlight or the App Store: iOS deletes everything of an app
// that comes back under another signature. The file lies in the app's folder in Drime (docs/devices-format.md, section 6). This file knows
// names, which settings go along and how IDs are translated; Foundation only, tested by scripts/check-move.swift.

struct MoveFile: Codable, Equatable, Sendable {
    /// Who somebody on a photo is, with the place of the face
    struct Face: Codable, Equatable, Sendable {
        var x: Float, y: Float, w: Float, h: Float
        /// person
        var p: String?
        /// put there by hand
        var m: Bool?
        /// not these people
        var r: [String]?
    }
    struct Person: Codable, Equatable, Sendable {
        var id: String
        var name: String
        var hidden: Bool?
        var favorite: Bool?
        var birthDate: String?
        var cover: String?
        var created: Date?
        var contact: String?
        var notContacts: [String]?
        var notPeople: [String]?
    }
    /// What Photos has no field for
    struct Extra: Codable, Equatable, Sendable {
        var caption: String?
        var captionInPhotos: String?
        var favorite: Bool?
        var metadata: [String: String]?
        var isEmpty: Bool { caption == nil && captionInPhotos == nil && favorite == nil && metadata?.isEmpty != false }
    }

    var version = 1
    var device: String
    /// Drime's account: IDs of files mean nothing in another one
    var account: Int64
    /// Seconds since 1970
    var saved: Double
    /// The backup was on
    var backup: Bool
    /// UserDefaults key → value as a binary property list
    var settings: [String: Data]
    /// Item ID → what is known about it
    var extras: [String: Extra]
    /// Item ID → its file in Drime, for the items named in here: an item gets another ID when its original is not in Photos
    var files: [String: Int64]
    /// Apple's groups of iOS 27 (else the app's own). nil: people were not to go along
    var apple: Bool?
    var people: [Person]?
    var faces: [String: [Face]]?

    // MARK: Name

    static let prefix = "move-v1-", withPeople = "people-", ending = ".deflate"
    var name: String { Self.name(device, people: people != nil) }
    /// The name says whether people are in it: they can be deleted from Drime without reading every file
    static func name(_ device: String, people: Bool) -> String { prefix + (people ? withPeople : "") + device + ending }
    /// Also with the " (1)" Drime adds to a name that is taken
    static func parse(_ name: String) -> (device: String, people: Bool)? {
        guard name.hasPrefix(prefix), name.hasSuffix(ending) else { return nil }
        var s = String(name.dropFirst(prefix.count).dropLast(ending.count))
        if s.hasSuffix(")"), let r = s.range(of: " (", options: .backwards) { s = String(s[..<r.lowerBound]) }
        let people = s.hasPrefix(withPeople)
        if people { s = String(s.dropFirst(withPeople.count)) }
        return UUID(uuidString: s) == nil ? nil : (s, people)
    }

    func packed() throws -> Data { try (JSONEncoder().encode(self) as NSData).compressed(using: .zlib) as Data }
    static func read(_ d: Data) throws -> MoveFile { try JSONDecoder().decode(MoveFile.self, from: (d as NSData).decompressed(using: .zlib) as Data) }
}

/// Which settings go along: a list of those that do. What is new later stays behind until somebody puts it here. Never in it: sign-ins, keys,
/// what somebody agreed to (asked again on the new install), and what an install notes about its own work.
enum MoveSettings {
    static let keys: Set<String> = [
        "sectionOrder", "pinned", "collapsedSections", "mediaTypesOrder", "utilitiesOrder", "albumSort", "albums.list", "folderSort", "cardSize",
        "collections.columns", "collections.mosaic", "collections.newestFirst", "album.excluded", "liveModes", "memoryPrefs", "featured.removed",
        "shareOptions", "app.theme", "editor.appearance", "map.kind", "map.flat", "captions.language", "viewer.alwaysOriginal",
        "lib.sortByAdded", "lib.filter", "lib.aspect", "lib.autoplay", "lib.showShots", "lib.showShared", "lib.columns",
        "backup.scope", "backup.wifiOnly", "backup.chargingOnly", "backup.importCutoff", "backup.folders",
        "freeup.days", "freeup.keepFavorites", "freeup.videoCopies", "optimize.auto", "optimize.minimumMB", "optimize.reminder",
        "offline.enabled", "offline.keepLarge", "offline.previewGB", "restore.chargingOnly", "restore.wifiOnly", "restore.keepGB",
        "analysis.enabled", "analysis.chargerOnly",
    ]
    static let prefixes = ["album.cover.", "album.order.", "albumFolders.", "smartAlbums."]
    /// Only together with the people they are about
    static let people: Set<String> = [
        "contactLinks", "contactLinks.photo", "people.notFeatured", "people.sort", "people.groups", "people.groups.removed", "people.groups.apple",
        "people.groups.apple.removed", "faces.rejected", "analysis.mergedPeople", "analysis.unnamedPeople",
    ]
    /// Those that name items: looked through again once it is known which item is which
    static let items = ["liveModes", "memoryPrefs", "featured.removed", "faces.rejected"], itemPrefixes = ["album.cover."]

    static func goes(_ key: String, people withPeople: Bool) -> Bool {
        keys.contains(key) || prefixes.contains(where: key.hasPrefix) || withPeople && people.contains(key)
    }
    static func namesItems(_ key: String) -> Bool { items.contains(key) || itemPrefixes.contains(where: key.hasPrefix) }

    static func pack(_ all: [String: Any], people: Bool) -> [String: Data] {
        var out: [String: Data] = [:]
        for (k, v) in all where goes(k, people: people) {
            if let d = pack(v) { out[k] = d }
        }
        return out
    }
    /// (in a list, since a property list has to begin with one)
    static func pack(_ v: Any) -> Data? {
        guard PropertyListSerialization.propertyList([v], isValidFor: .binary) else { return nil }
        return try? PropertyListSerialization.data(fromPropertyList: [v], format: .binary, options: 0)
    }
    static func unpack(_ d: Data) -> Any? { ((try? PropertyListSerialization.propertyList(from: d, format: nil)) as? [Any])?.first }

    // MARK: Item IDs

    /// Every ID of an item in a value, also inside of text and stored JSON, replaced by the one it has now. `now`: old → new
    static func translate(_ v: Any, _ now: [String: String]) -> Any {
        guard !now.isEmpty else { return v }
        switch v {
        case let s as String: return translate(text: s, now)
        case let l as [Any]: return l.map { translate($0, now) }
        case let m as [String: Any]:
            return Dictionary(m.map { (translate(text: $0.key, now), translate($0.value, now)) }, uniquingKeysWith: { a, _ in a })
        case let d as Data:
            // (only JSON: other data stays byte for byte what it is)
            guard (try? JSONSerialization.jsonObject(with: d)) != nil, let s = String(data: d, encoding: .utf8) else { return d }
            return Data(translate(text: s, now).utf8)
        default: return v
        }
    }
    /// IDs are UUIDs in capitals or "drime-<number>"
    private static let id = try! NSRegularExpression(pattern: "(?<![0-9A-Za-z-])(?:[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}|drime-[0-9]+)(?![0-9A-Za-z-])")
    static func ids(in text: String) -> [String] {
        id.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }
    static func ids(of v: Any) -> Set<String> {
        switch v {
        case let s as String: return Set(ids(in: s))
        case let l as [Any]: return l.reduce(into: []) { $0.formUnion(ids(of: $1)) }
        case let m as [String: Any]: return m.reduce(into: []) { $0.formUnion(ids(in: $1.key)); $0.formUnion(ids(of: $1.value)) }
        case let d as Data: return (try? JSONSerialization.jsonObject(with: d)) == nil ? [] : Set(ids(in: String(decoding: d, as: UTF8.self)))
        default: return []
        }
    }
    static func translate(text s: String, _ now: [String: String]) -> String {
        var out = "", at = s.startIndex
        for m in id.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let r = Range(m.range, in: s), let new = now[String(s[r])] else { continue }
            out += s[at..<r.lowerBound]; out += new; at = r.upperBound
        }
        return out + s[at...]
    }

    /// Which item is which now. `there`: this ID is in the library; `owner`: the item a file in Drime belongs to.
    /// What is neither (not listed yet, or deleted meanwhile) is left out of both.
    static func now(_ ids: some Sequence<String>, files: [String: Int64], there: (String) -> Bool, owner: (Int64) -> String?) -> (same: Set<String>, new: [String: String]) {
        var same = Set<String>(), new: [String: String] = [:]
        for i in ids {
            if there(i) { same.insert(i) } else if let e = files[i], let o = owner(e) { if o == i { same.insert(i) } else { new[i] = o } }
        }
        return (same, new)
    }
}
