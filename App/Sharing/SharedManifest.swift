import Foundation

// Shared albums, the part without iOS: what the small JSON files in a shared folder say, how several of them are
// combined, and what the app accepts from other people. Foundation only – tested by scripts/check-sharing.swift.

/// One person's notes about the photos they added to a shared album ("drime-photos-album-<user>-….json" in the folder).
///
/// Everybody who adds photos writes only a file of their own, so two people adding at once never overwrite each other;
/// readers combine all of them (`SharedMerge`). The folder itself is the truth: its name is the album's name, its
/// photos are the album's photos. The notes only add what a server-side copy may lose (capture time, length, Live Photo
/// pairing), so an album without any (made in Drime's own app) works too.
struct SharedManifest: Codable, Equatable, Sendable {
    static let currentVersion = 1
    static let prefix = "drime-photos-album-"
    /// Files from other people are not trusted: larger ones are ignored, not downloaded.
    static let maxBytes: Int64 = 2 << 20
    static let maxFiles = 30
    static let maxItems = 10_000

    struct Item: Codable, Equatable, Sendable {
        /// Drime ID of the photo or video in the shared folder
        var entry: Int64
        /// when it was added (seconds since 1970)
        var added: Double?
        /// capture time (seconds since 1970) and its distance from GMT
        var taken: Double?
        var offset: Int?
        var ratio: Double?
        var durationMs: Int?
        /// motion part of a Live Photo
        var live: Int64?
    }

    var version = SharedManifest.currentVersion
    /// Drime user who wrote this file
    var writer: Int64?
    var writerName: String?
    var items: [Item] = []

    init(writer: Int64?, writerName: String?, items: [Item] = []) {
        self.writer = writer; self.writerName = writerName; self.items = items
    }

    private enum CodingKeys: String, CodingKey { case version, writer, writerName, items }
    /// Swallows one array element that does not decode, so it cannot take the others with it.
    private struct Lossy: Decodable {
        let item: Item?
        init(from decoder: Decoder) throws { item = try? Item(from: decoder) }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decode(Int.self, forKey: .version)) ?? 1
        writer = try? c.decode(Int64.self, forKey: .writer)
        writerName = (try? c.decode(String.self, forKey: .writerName)).map { SharedText.title($0, fallback: "") }
        if writerName?.isEmpty == true { writerName = nil }
        let list = (try? c.decode([Lossy].self, forKey: .items)) ?? []
        items = list.prefix(Self.maxItems).compactMap { $0.item?.checked }
    }

    /// nil = not one of these files, too large, or not readable.
    static func read(_ data: Data) -> SharedManifest? {
        guard data.count <= maxBytes else { return nil }
        return try? JSONDecoder().decode(SharedManifest.self, from: data)
    }

    static func fileName(writer: Int64) -> String { "\(prefix)\(writer).json" }
    static func isManifest(_ name: String) -> Bool { name.hasPrefix(prefix) && name.lowercased().hasSuffix(".json") }
    /// A file this user wrote (Drime may have added " (1)" to the name).
    static func isManifest(_ name: String, of writer: Int64) -> Bool {
        guard isManifest(name) else { return false }
        let rest = name.dropFirst(prefix.count)
        return rest.prefix { $0.isNumber } == String(writer)
    }

    /// This person's file after adding or removing photos: earlier notes kept, entries that left the folder dropped.
    func updated(adding new: [Item], present: Set<Int64>) -> SharedManifest {
        var byEntry = Dictionary(items.map { ($0.entry, $0) }, uniquingKeysWith: { a, _ in a })
        for i in new { byEntry[i.entry] = i }
        let fresh = Set(new.map(\.entry))
        var out = self
        out.version = Self.currentVersion
        out.items = byEntry.values.filter { present.contains($0.entry) || fresh.contains($0.entry) }.sorted { $0.entry < $1.entry }
        return out
    }
}

extension SharedManifest.Item {
    /// Values outside what a photo can have are dropped (the photo itself stays); nil for an impossible entry ID.
    var checked: Self? {
        guard entry > 0 else { return nil }
        var i = self
        func time(_ t: Double?) -> Double? {
            // 1826 … one day ahead
            t.flatMap { $0.isFinite && $0 > -4_544_000_000 && $0 < Date().timeIntervalSince1970 + 86_400 ? $0 : nil }
        }
        i.added = time(added); i.taken = time(taken)
        i.offset = offset.flatMap { (-14 * 3600...14 * 3600).contains($0) ? $0 : nil }
        i.ratio = ratio.flatMap { $0.isFinite && (0.05...20).contains($0) ? $0 : nil }
        i.durationMs = durationMs.flatMap { (0...86_400_000).contains($0) ? $0 : nil }
        i.live = live.flatMap { $0 > 0 && $0 != entry ? $0 : nil }
        return i
    }
}

enum SharedMerge {
    struct Note: Equatable, Sendable {
        var item: SharedManifest.Item
        var writer: Int64?
        var writerName: String?
    }

    /// All notes as one, the same whatever the order of the files: the earliest note about a photo wins,
    /// later ones only fill what it leaves out.
    static func merge(_ files: [SharedManifest]) -> [Int64: Note] {
        var all: [Int64: [Note]] = [:]
        for f in files {
            for i in f.items { all[i.entry, default: []].append(Note(item: i, writer: f.writer, writerName: f.writerName)) }
        }
        return all.mapValues { notes in
            let sorted = notes.sorted { order($0) < order($1) }
            var first = sorted[0]
            for n in sorted.dropFirst() {
                if first.item.taken == nil { first.item.taken = n.item.taken; first.item.offset = n.item.offset }
                first.item.ratio = first.item.ratio ?? n.item.ratio
                first.item.durationMs = first.item.durationMs ?? n.item.durationMs
                first.item.live = first.item.live ?? n.item.live
            }
            return first
        }
    }

    private struct Order: Comparable {
        let added: Double, writer: Int64, rest: String
        static func < (a: Order, b: Order) -> Bool {
            (a.added, a.writer, a.rest) < (b.added, b.writer, b.rest)
        }
    }
    private static func order(_ n: Note) -> Order {
        let i = n.item
        let rest = "\(i.taken ?? 0)|\(i.offset ?? 0)|\(i.ratio ?? 0)|\(i.durationMs ?? 0)|\(i.live ?? 0)|\(n.writerName ?? "")"
        return Order(added: i.added ?? .greatestFiniteMagnitude, writer: n.writer ?? .max, rest: rest)
    }
}

/// A file in a shared folder, as listed by Drime.
struct SharedFile: Codable, Equatable, Sendable {
    var id: Int64
    var hash: String
    var name: String
    var type: String
    var mime: String?
    var size: Int64?
    var captured: Date?
    var modified: Date?
    var created: Date?
    var thumbnail: String?

    private var ext: String { (name as NSString).pathExtension.lowercased() }
    var isVideo: Bool {
        type == "video" || mime?.hasPrefix("video/") == true || ["mov", "mp4", "m4v", "3gp"].contains(ext)
    }
    var isImage: Bool {
        !isVideo && (type == "image" || mime?.hasPrefix("image/") == true || ["heic", "heif", "jpg", "jpeg", "png", "dng"].contains(ext))
    }
    var stem: String { (SharedText.fileName(name) as NSString).deletingPathExtension.lowercased() }
}

/// One photo or video of a shared album, ready to show.
struct SharedRow: Codable, Equatable, Sendable {
    var file: SharedFile
    var taken: Date
    var offset: Int?
    var ratio: Double?
    var durationMs: Int?
    var liveID: Int64?
    var liveHash: String?
    /// Drime user who added it, as far as the notes say
    var writer: Int64?
    /// and their name in the notes: they may have left the album since
    var writerName: String? = nil

    /// The album's photos, oldest first. Only what is really in the folder counts; notes about anything else are ignored.
    static func build(_ files: [SharedFile], notes: [Int64: SharedMerge.Note]) -> [SharedRow] {
        let media = files.filter { ($0.isImage || $0.isVideo) && !$0.hash.isEmpty && !$0.hash.contains("/") }
            .sorted { $0.id < $1.id }.prefix(SharedManifest.maxItems)
        let videos = Dictionary(media.filter(\.isVideo).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var byStem: [String: SharedFile] = [:]
        for v in media where v.isVideo && byStem[v.stem] == nil { byStem[v.stem] = v }
        // Live Photos: as the notes say, else a photo and a short-named twin video ("IMG_1.HEIC" + "IMG_1.MOV")
        var motion: [Int64: SharedFile] = [:], used = Set<Int64>()
        for p in media where p.isImage {
            if let l = notes[p.id]?.item.live, let v = videos[l],
               notes[v.id] == nil || notes[v.id]?.writer == notes[p.id]?.writer || v.stem == p.stem,
               used.insert(v.id).inserted { motion[p.id] = v }
        }
        for p in media where p.isImage && motion[p.id] == nil && notes[p.id] == nil {
            if let v = byStem[p.stem], notes[v.id] == nil, used.insert(v.id).inserted { motion[p.id] = v }
        }
        return media.filter { !used.contains($0.id) }.map { f in
            let n = notes[f.id]
            let taken = n?.item.taken.map { Date(timeIntervalSince1970: $0) }
                ?? f.captured ?? f.modified ?? f.created ?? Date(timeIntervalSince1970: 0)
            return SharedRow(file: f, taken: taken, offset: n?.item.offset, ratio: n?.item.ratio,
                             durationMs: f.isVideo ? n?.item.durationMs : nil,
                             liveID: motion[f.id]?.id, liveHash: motion[f.id]?.hash, writer: n?.writer, writerName: n?.writerName)
        }
        .sorted { ($0.taken, $0.file.id) < ($1.taken, $1.file.id) }
    }
}

/// Text from other people, made safe to show and to use as a name.
enum SharedText {
    /// One line, no control or direction-changing characters, at most 80 characters.
    static func title(_ raw: String, fallback: String) -> String {
        let bad = CharacterSet.controlCharacters.union(.illegalCharacters).union(.newlines)
        let direction: ClosedRange<UInt32> = 0x202A...0x202E, isolate: ClosedRange<UInt32> = 0x2066...0x2069
        // bounded first: a name of megabytes must not cost time
        let scalars = raw.unicodeScalars.prefix(400).map { s -> Unicode.Scalar in
            bad.contains(s) && s.value != 0x200D ? " " : s
        }.filter { !direction.contains($0.value) && !isolate.contains($0.value) && $0.value != 0x200E && $0.value != 0x200F }
        let words = String(String.UnicodeScalarView(scalars)).split(whereSeparator: \.isWhitespace)
        let s = String(words.joined(separator: " ").prefix(80)).trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? fallback : s
    }

    /// A folder name Drime and every phone accept.
    static func folderName(_ raw: String, fallback: String) -> String {
        var s = title(raw, fallback: "").replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: "\\", with: "-")
        while s.hasPrefix(".") { s.removeFirst() }
        s = s.trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? fallback : s
    }

    /// The name of a copy as the original had it: "IMG_1 (copy).HEIC" → "IMG_1.HEIC".
    static func fileName(_ raw: String) -> String {
        let clean = title(raw, fallback: "Photo") as NSString
        let ext = clean.pathExtension
        var stem = clean.deletingPathExtension
        while let r = stem.range(of: #" \(copy( \d+)?\)( \(\d+\))?$"#, options: .regularExpression), r.lowerBound > stem.startIndex {
            stem.removeSubrange(r)
        }
        return ext.isEmpty ? stem : "\(stem).\(ext)"
    }

    /// A single plausible e-mail address, else nil. Drime decides whether it belongs to an account.
    static func email(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count <= 254, s.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 && $0.value != 127 }) else { return nil }
        let parts = s.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[0].count <= 64 else { return nil }
        guard !s.contains(where: { ",;<>\"()[]\\:".contains($0) }) else { return nil }
        let labels = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasSuffix("-") }) else { return nil }
        return parts[0] + "@" + parts[1].lowercased()
    }
}

enum SharedSafety {
    /// What may go to Drime's trash when photos are taken out of a shared album: only files listed in that folder
    /// right now, never one the backup relies on.
    static func removable(_ wanted: Set<Int64>, inFolder: Set<Int64>, backup: Set<Int64>) -> [Int64] {
        wanted.intersection(inFolder).subtracting(backup).sorted()
    }

    /// Copies Drime made: new files only (never one of the originals), all in the shared folder.
    enum Copies: Equatable { case ok([Int64]), elsewhere([Int64]), none }
    static func check(sources: Set<Int64>, copies: [(id: Int64, parent: Int64?)], folder: Int64) -> Copies {
        let new = copies.filter { !sources.contains($0.id) }
        guard !new.isEmpty, new.count == sources.count else { return new.isEmpty ? .none : .elsewhere(new.map(\.id)) }
        return new.allSatisfy { $0.parent == folder } ? .ok(new.map(\.id)) : .elsewhere(new.map(\.id))
    }
}
