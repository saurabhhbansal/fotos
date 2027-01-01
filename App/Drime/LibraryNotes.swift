import Foundation

// "fotos-android.json" (docs/devices-format.md, section 7), the part without iOS: what people said about photos in Fotos for
// Android, and since this version here as well. Foundation only – tested by scripts/check-notes.swift.

/// The file: a tree whose leaves are `[value, seconds since 1970]`. What this version doesn't know stays and is written back.
struct LibraryNotes: Equatable, Sendable {
    typealias Node = [String: DeviceValue]
    static let name = "fotos-android.json"
    /// Also " (1)", which Drime may add to a name that is taken
    static func matches(_ n: String) -> Bool {
        let l = n.lowercased()
        return l == name || (l.hasPrefix("fotos-android (") && l.hasSuffix(").json"))
    }

    private var top: Node = ["version": .int(1)]
    /// ID of the file in Drime → what was said about it
    private var photos: Node = [:]
    private var sets: Node = [:]

    init() {}
    /// nil: no such file, or damaged
    static func read(_ d: Data) -> LibraryNotes? {
        guard d.count < 1 << 26, let o = (try? JSONDecoder().decode(DeviceValue.self, from: d))?.object else { return nil }
        return LibraryNotes(tree: o)
    }
    init?(tree: Node) {
        for k in ["photos", "albums"] { if let v = tree[k], v.object == nil { return nil } }
        photos = tree["photos"]?.object ?? [:]; sets = tree["albums"]?.object ?? [:]
        top = tree; top["photos"] = nil; top["albums"] = nil
        if top["version"] == nil { top["version"] = .int(1) }
    }
    var tree: Node {
        var o = top
        if !photos.isEmpty { o["photos"] = .object(photos) }
        if !sets.isEmpty { o["albums"] = .object(sets) }
        return o
    }
    func data() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(DeviceValue.object(tree))
    }
    /// A version after this one may mean something else by the same words: then the file is only read.
    var writable: Bool { (top["version"]?.number ?? 1) <= 1 }
    var isEmpty: Bool { photos.isEmpty && sets.isEmpty && top.keys.allSatisfy { $0 == "version" } }

    // MARK: Combining

    static func leaf(_ v: DeviceValue?) -> (value: DeviceValue, at: Double)? {
        guard let a = v?.array, a.count == 2, let t = a[1].number else { return nil }
        return (a[0], t)
    }

    /// Takes over what the other one knows better. true: something changed here.
    @discardableResult
    mutating func add(_ o: LibraryNotes) -> Bool {
        let a = Self.combine(&photos, o.photos), b = Self.combine(&sets, o.sets)
        var c = Self.combine(&top, o.top)
        if let mineV = top["version"]?.number, let otherV = o.top["version"]?.number, otherV > mineV {
            top["version"] = o.top["version"]
            c = true
        }
        return a || b || c
    }

    private static func combine(_ mine: inout Node, _ theirs: Node) -> Bool {
        var changed = false
        for (key, new) in theirs {
            guard let old = mine[key] else { mine[key] = new; changed = true; continue }
            if case .object(var inner) = old, case .object(let other) = new {
                mine[key] = .null   // else the whole branch would be copied for each change
                if combine(&inner, other) { changed = true }
                mine[key] = .object(inner)
            } else if let a = leaf(old), let b = leaf(new), b.at > a.at || b.at == a.at && text(b.value) > text(a.value) {
                mine[key] = new; changed = true
            }
        }
        return changed
    }
    /// At the same time every device has to come to the same result, whichever that is.
    private static func text(_ v: DeviceValue) -> String {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode([v])).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    // MARK: Photos

    /// The files in Drime that are one photo
    struct Files: Equatable, Sendable {
        /// The original: what is said here is noted under it
        var main: Int64
        var all: Set<Int64>
        var sha: String?
        init(main: Int64, all: Set<Int64> = [], sha: String? = nil) { self.main = main; self.all = all.union([main]); self.sha = sha?.lowercased() }
    }

    /// Content → the files something was said about. Made once for many questions.
    func byContent() -> [String: [Int64]] {
        var out: [String: [Int64]] = [:]
        for (k, v) in photos { if let h = v.object?["hash"]?.string, let e = Int64(k) { out[h.lowercased(), default: []].append(e) } }
        return out
    }
    func content(_ entry: Int64) -> String? { photos["\(entry)"]?.object?["hash"]?.string?.lowercased() }

    private func nodes(_ f: Files, _ same: [String: [Int64]]) -> [String] {
        f.all.union(f.sha.flatMap { same[$0] } ?? []).sorted().map(String.init)
    }

    /// What was said last about a photo, under any of its files or one with the same content
    func said(_ field: String, _ f: Files, _ same: [String: [Int64]]) -> (value: DeviceValue, at: Double)? {
        var best: (value: DeviceValue, at: Double)?
        for k in nodes(f, same) { if let l = Self.leaf(photos[k]?.object?[field]), l.at > best?.at ?? -.infinity { best = l } }
        return best
    }

    mutating func say(_ field: String, _ value: DeviceValue, _ f: Files, _ same: [String: [Int64]], now: Double) {
        let keys = nodes(f, same), main = String(f.main), t = after(said(field, f, same)?.at, now)
        var node = photos[main]?.object
        if node == nil {
            // Android looks for the same content only while the file itself has no entry: what was said there comes along
            node = f.sha.flatMap { same[$0]?.min() }.flatMap { photos[String($0)]?.object } ?? [:]
        }
        if node?["hash"] == nil, let h = f.sha { node?["hash"] = .string(h) }
        node?[field] = .array([value, .double(t)])
        photos[main] = .object(node ?? [:])
        // files that another device shows as photos of their own must not say something else
        for k in keys where k != main {
            guard var n = photos[k]?.object, Self.leaf(n[field]) != nil else { continue }
            n[field] = .array([value, .double(t)]); photos[k] = .object(n)
        }
    }

    /// Always later than what it replaces, also with a clock that is behind
    private func after(_ last: Double?, _ now: Double) -> Double { max(now, (last ?? 0) + 0.001) }

    // MARK: Albums

    struct Album: Equatable, Sendable {
        let id: String
        var name = ""
        var created: Date?
        var newestFirst = true
        var cover: Int64?
        var excluded = false
        /// An album of Apple's Photos on one of the iPhones
        var apple = false
        var photos: Set<Int64> = []
    }

    /// Those that were not deleted
    var albums: [Album] {
        sets.compactMap { id, v -> Album? in
            guard let n = v.object, Self.leaf(n["deleted"])?.value != .bool(true) else { return nil }
            var a = Album(id: id)
            a.name = Self.leaf(n["name"])?.value.string ?? ""
            a.created = Self.leaf(n["created"])?.value.number.map { Date(timeIntervalSince1970: $0 / 1000) }   // the one value in milliseconds
            a.newestFirst = Self.leaf(n["order"])?.value.string != "asc"
            a.cover = Self.leaf(n["cover"])?.value.int
            a.excluded = Self.leaf(n["excluded"])?.value == .bool(true)
            a.apple = Self.leaf(n["apple"])?.value == .bool(true)
            a.photos = Set((n["photos"]?.object ?? [:]).compactMap { k, m in Self.leaf(m)?.value == .bool(true) ? Int64(k) : nil })
            return a
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    /// Made and not deleted, made and deleted (true), or never heard of (nil)
    func isDeleted(album id: String) -> Bool? { sets[id]?.object.map { Self.leaf($0["deleted"])?.value == .bool(true) } }

    /// A new entry for an album of Apple's Photos
    mutating func make(album id: String, name: String, created: Date, now: Double) {
        guard sets[id] == nil else { return }
        sets[id] = .object(["name": .array([.string(name), .double(now)]), "apple": .array([.bool(true), .double(now)]),
                            "created": .array([.int(Int64(created.timeIntervalSince1970 * 1000)), .double(now)])])
    }
    mutating func set(album id: String, _ field: String, _ value: DeviceValue, now: Double) {
        guard var n = sets[id]?.object else { return }
        n[field] = .array([value, .double(after(Self.leaf(n[field])?.at, now))])
        sets[id] = .object(n)
    }
    mutating func set(album id: String, _ entries: some Sequence<Int64>, inside: Bool, now: Double) {
        guard var n = sets[id]?.object else { return }
        var m = n["photos"]?.object ?? [:]
        for e in entries { m["\(e)"] = .array([.bool(inside), .double(after(Self.leaf(m["\(e)"])?.at, now))]) }
        n["photos"] = .object(m); sets[id] = .object(n)
    }
}

/// Favorite and caption are kept in two places: in the photo library and in the file. `base` is what both had when they last agreed.
/// Whoever moved away from it since is the one that changed something.
struct PhotoWords: Codable, Equatable, Sendable {
    var favorite = false
    var caption: String?

    init(favorite: Bool = false, caption: String? = nil) { self.favorite = favorite; self.caption = caption.flatMap { $0.isEmpty ? nil : $0 } }
    var isPlain: Bool { !favorite && caption == nil }

    /// What both have to say afterwards. Never met before: `base` is a photo nobody said anything about, so nothing gets lost.
    static func agree(here: PhotoWords, there: PhotoWords, base: PhotoWords) -> PhotoWords {
        PhotoWords(favorite: here.favorite == base.favorite ? there.favorite : here.favorite, caption: caption(here.caption, there.caption, base.caption))
    }
    private static func caption(_ here: String?, _ there: String?, _ base: String?) -> String? {
        if here == there || there == base { return here }
        if here == base { return there }
        // written on both sides: both stay
        guard let here else { return there }
        guard let there else { return here }
        func has(_ a: String, _ b: String) -> Bool { "\n\(a)\n".contains("\n\(b)\n") }
        return has(there, here) ? there : has(here, there) ? here : here + "\n" + there
    }
}

/// An album of Apple's Photos and its entry in the file. `base` is what both had when they last agreed, as in `PhotoWords`.
struct AlbumLink: Codable, Equatable, Sendable {
    /// nil: deleted on another device, but kept on this one. It is not told to the others again.
    var id: String?
    var name = ""
    var items: Set<String> = []

    /// What has to change on either side so that both have the same photos
    struct Moves: Equatable, Sendable {
        var tellAdded: Set<String> = [], tellRemoved: Set<String> = [], add: Set<String> = [], remove: Set<String> = []
        var tells: Bool { !tellAdded.isEmpty || !tellRemoved.isEmpty }
        var takes: Bool { !add.isEmpty || !remove.isEmpty }
    }
    /// `known`: photos that can be in both, the album in Photos and the file. Nothing is said about others: a photo that left Photos or is hidden
    /// was not taken out of its albums.
    static func moves(here: Set<String>, there: Set<String>, base: Set<String>, known: Set<String>) -> Moves {
        var m = Moves()
        for i in here.symmetricDifference(there).intersection(known) {
            switch (here.contains(i), base.contains(i)) {
            case (true, false): m.tellAdded.insert(i)
            case (false, true): m.tellRemoved.insert(i)
            case (false, false): m.add.insert(i)
            case (true, true): m.remove.insert(i)
            }
        }
        return m
    }

    /// Linked albums that Photos no longer has: were they deleted (tell it), or is this another photo library (link anew)?
    /// All of them gone at once is no deletion.
    static func deleted(_ linked: Set<String>, there: Set<String>) -> Set<String> { linked.isDisjoint(with: there) ? [] : linked.subtracting(there) }
}
