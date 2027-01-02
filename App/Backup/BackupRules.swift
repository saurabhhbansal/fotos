import Foundation

/// Decisions of the backup, without PhotoKit or the network (checked on their own: scripts/check-backup.swift).
/// What a run uploads and what the screens count as "not backed up" come from the same rules, so the two cannot drift apart.
enum BackupRules {
    /// What an item of the iPhone's library needs.
    enum Need: Equatable {
        case nothing
        /// No record yet: the original (with Live Photo motion and edit)
        case original
        /// Changed in Photos since its backup: `afterChange` tells an edit from a mere favorite or caption
        case changed
    }

    /// `record`: Photos' modification date at the time of its backup, nil when it was never backed up.
    static func need(modified: Double?, record: Double?, freed: Bool, compressedCopy: Bool, sharedAlbum: Bool) -> Need {
        if compressedCopy || sharedAlbum { return .nothing }
        guard let record else { return .original }
        if freed { return .nothing }
        guard let modified, modified > record + 1 else { return .nothing }
        return .changed
    }

    /// The order for a run that may be ended at any moment: photos as they are (newest first), then videos, short ones
    /// first. `hurried` (half a minute): nothing longer than a minute.
    static func forShortTime<T>(_ list: [T], hurried: Bool, seconds: (T) -> Double) -> [T] {
        let timed = list.map { (item: $0, seconds: seconds($0)) }
        let videos = timed.enumerated().filter { $0.element.seconds > 0 && (!hurried || $0.element.seconds <= 60) }
            .sorted { ($0.element.seconds, $0.offset) < ($1.element.seconds, $1.offset) }
        return timed.filter { $0.seconds <= 0 }.map(\.item) + videos.map(\.element.item)
    }

    /// Does a run deserve iOS' longer time (`LongWork.carryOn`), which it shows as a Live Activity? Uploads do, as long as one is
    /// left. The look for new photos only when many are likely to follow: a large backup under way, or the first one (`waiting` nil:
    /// never counted). While all of Drime is `listed`, which can take minutes and comes before any upload, for a single photo too.
    static func deservesLongTime(uploading: Bool, left: Int, waiting: Int?, listing: Bool, enough: Int) -> Bool {
        uploading && left > 0 || (waiting ?? .max) >= (listing ? 1 : enough)
    }

    enum Ending: Equatable { case done, paused, stopped }
    /// What the Lock Screen says once nothing goes on any more. "Done" only if nothing is left that could be sent now: `waiting` still
    /// counts what iOS is `sending` by itself. `backup`: the work was a backup, not hiding or restoring.
    static func ending(backup: Bool, failed: Bool, waiting: Int?, sending: Int) -> Ending {
        guard backup else { return .done }
        if failed { return .stopped }
        return (waiting ?? 0) > sending ? .paused : .done
    }

    /// The order compressed copies go into Photos: like the originals, oldest first. "Recently Saved" and other apps sort by when a
    /// photo was added, and showed them shuffled. Without a date: first, as the oldest.
    static func oldestFirst<T>(_ list: [T], date: (T) -> Date?, id: (T) -> String) -> [T] {
        list.map { (item: $0, date: date($0) ?? .distantPast, id: id($0)) }
            .sorted { ($0.date, $0.id) < ($1.date, $1.id) }.map(\.item)
    }

    enum Change: Equatable { case upload, noteOnly }
    /// Photos moves the modification date for favorites, albums, places and its own analysis too: without a rendered
    /// edit there is nothing to upload. A file list without the original is not trusted (Photos could not read it now).
    static func afterChange(hasOriginal: Bool, hasRendition: Bool) -> Change {
        hasOriginal && !hasRendition ? .noteOnly : .upload
    }

    /// What becomes of an edited version in Drime once Photos shows something else
    enum OldEdit: Equatable {
        /// Drime's trash
        case trash
        /// It stays in Drime as another form of the photo, not a photo of its own
        case form
        /// It is still the current one, or there was none
        case none
    }
    /// `new`: the edited version now, nil: the original is shown again. `here`: this app's editor made the old one, and this app
    /// uploaded it. A reverted edit of another app, or one nobody knows about, may be the only copy of that work: it stays.
    /// `several`: another device may still show it.
    static func oldEdit(_ old: Int64?, new: Int64?, here: Bool?, several: Bool) -> OldEdit {
        guard let old, old != new else { return .none }
        if several { return .form }
        return new != nil || here == true ? .trash : .form
    }

    /// Free Up Space removes only an item whose every file is backed up anyway: not a burst or RAW + JPEG. (Hide uploads
    /// all files of an item first, `PhotoFile`.)
    static func mayLeavePhotos(burst: Bool, hasAlternatePhoto: Bool) -> Bool { !burst && !hasAlternatePhoto }

    /// Photos whose file may be gone from Drime: a complete listing doesn't have it. Not listed is not gone (the file can lie outside the
    /// backup folders), so Drime is asked about each. `found`: when it last said that a file is there; it is asked again after a day.
    static func unlisted(_ entries: [Int64], listed: Set<Int64>, found: [Int64: Double], now: Double) -> [Int64] {
        entries.filter { !listed.contains($0) && now - (found[$0] ?? 0) > 86_400 }
    }

    /// Every file of the item (nil: it has no such file) was proven, not only the original.
    static func proven(_ entries: [Int64?], by proofs: [FileProof]?) -> Bool {
        guard let proofs, !proofs.isEmpty else { return false }
        return entries.compactMap { $0 }.allSatisfy { e in proofs.contains { $0.entry == e } }
    }

    /// Automatic runs try a failing item again after 15 min, 1 h, 4 h, 16 h, then daily; a lost connection at once.
    /// "Back Up Now" tries everything.
    static func retryDelay(_ kind: BackupIssue.Kind, attempts: Int) -> TimeInterval {
        if kind == .network { return 0 }
        return min(24 * 3600, 900 * pow(4, Double(max(0, min(attempts, 10) - 1))))
    }

    /// The rest of the run would fail the same way: stop after a few in a row instead of failing every item.
    static func endsRun(_ kind: BackupIssue.Kind, inARow: Int) -> Bool {
        switch kind {
        case .network, .server, .phoneStorage: inARow >= 4
        case .icloud, .file, .other: false
        }
    }

    /// Why an item failed, in words the owner can act on.
    static func reason(domain: String, code: Int, text: String) -> (kind: BackupIssue.Kind, text: String) {
        switch (domain, code) {
        case ("PHPhotosErrorDomain", 3164), ("PHPhotosErrorDomain", 3169):
            return (.icloud, "The original is in iCloud and couldn’t be downloaded")
        case ("PHPhotosErrorDomain", 3302), ("PHPhotosErrorDomain", 3303), ("PHPhotosErrorDomain", 3201):
            return (.file, "Photos can’t deliver the original file")
        case ("PHPhotosErrorDomain", 3305), (NSCocoaErrorDomain, 640), (NSPOSIXErrorDomain, 28):
            return (.phoneStorage, "Not enough free space on this iPhone to prepare the upload")
        case ("PHPhotosErrorDomain", 3310), ("PHPhotosErrorDomain", 3311):
            return (.file, "Photos doesn’t give this app access to the item")
        case (NSURLErrorDomain, -999):
            return (.network, "The upload was interrupted")
        case (NSURLErrorDomain, _):
            return (.network, "Connection lost during the upload")
        default:
            if domain.contains("CloudPhotoLibrary") || domain.contains("CKError") {
                return (.icloud, "The original is in iCloud and couldn’t be downloaded")
            }
            return (.other, text.isEmpty ? "Unknown error (\(domain) \(code))" : text)
        }
    }

    /// A name Drime accepts: never empty, always with an extension (it decides there whether a file is a photo).
    static func uploadName(_ name: String, ext: String?, fallback: String) -> String {
        var n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty || n.hasPrefix(".") { n = fallback + n }
        if (n as NSString).pathExtension.isEmpty, let ext, !ext.isEmpty { n += ".\(ext)" }
        return n
    }
}

/// The names of files on their way to Drime, by folder: two photos can have the same one, and Drime would keep the second as a
/// new version of the first. Each belongs to the upload that asked for it, which gets the same one when it tries again.
struct UploadNames {
    private var owners: [Int64: [String: String]] = [:]   // folder → name in small letters → upload

    static func owner(_ item: String, _ kind: String) -> String { "\(item)/\(kind)" }

    /// `taken`: the names in the folder, in small letters
    mutating func reserve(_ name: String, in folder: Int64, for owner: String, taken: Set<String>) -> String {
        let under = owners[folder] ?? [:]
        let n = FileNames.numbered(name) { n in
            let n = n.lowercased()
            return !taken.contains(n) && under[n].map { $0 == owner } ?? true
        }
        owners[folder, default: [:]][n.lowercased()] = owner
        return n
    }

    /// An upload iOS went on with while the app was closed has this name. Nobody else gets it until it has arrived.
    mutating func hold(_ name: String, in folder: Int64, for owner: String) {
        if owners[folder]?[name.lowercased()] == nil { owners[folder, default: [:]][name.lowercased()] = owner }
    }

    mutating func release(_ owner: String) {
        for (folder, names) in owners {
            let left = names.filter { $0.value != owner }
            owners[folder] = left.isEmpty ? nil : left
        }
    }
}

/// Why an item is not in Drime yet. Kept until it is (new fields must be Optional, like all stored structs).
struct BackupIssue: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case network, server, icloud, file, phoneStorage, other }
    var localID: String
    var name: String
    var kind: Kind
    var reason: String
    var attempts: Int
    var last: Date
    var id: String { localID }

    func due(_ now: Date) -> Bool { now.timeIntervalSince(last) >= BackupRules.retryDelay(kind, attempts: attempts) }
}

/// The file in "Camera uploads" that keeps the hidden list (`HiddenSync`).
enum HiddenListFile {
    /// The upload strips a leading dot (`safeFilename`), so this is the name Drime really stores.
    static let name = "drime-photos-hidden.json"

    /// Exactly this file, with or without the dot, or numbered (beside one that can't be read) – never another file whose name merely starts like it.
    static func matches(_ n: String) -> Bool { FileNames.isCopy(n, of: name) || n == "." + name }

    /// The copy written last: by its own date, then by entry ID.
    static func newest(_ files: [(id: Int64, modified: Int64?)]) -> Int64? {
        files.max { ($0.modified ?? 0, $0.id) < ($1.modified ?? 0, $1.id) }?.id
    }
}

/// Which items count as hidden in this app (`PrivateHide`). The flag is kept under an item's ID, and the same photo can
/// get another ID: a file in Drime ("drime-<entry>") that is backed up from Photos again later, or a freed photo that was
/// deleted and recovered in Drime. So a photo is hidden when its own ID is flagged or one of its files in Drime is.
enum HiddenRules {
    static func cloudID(_ entry: Int64) -> String { "drime-\(entry)" }

    static func isHidden(_ id: String, entries: [Int64], flagged: Set<String>) -> Bool {
        flagged.contains(id) || (!flagged.isEmpty && entries.contains { flagged.contains(cloudID($0)) })
    }

    /// Every ID under which the photo may be flagged: all of them are cleared by Unhide.
    static func ids(_ id: String, entries: [Int64]) -> Set<String> { Set([id] + entries.map(cloudID)) }

    /// The app removed an original from Photos (Hide, or Free Up Space: `leaving`), but ended before it noted that: the photo is not on the iPhone,
    /// its record does not say "freed", and it would be shown nowhere. `full`: every photo on the iPhone is visible.
    static func leftUnnoted(freed: Bool, present: Bool, snapshot: Bool, hidden: Bool, leaving: Bool, full: Bool) -> Bool {
        full && (hidden || leaving) && snapshot && !freed && !present
    }

    /// Time of a new change: now, but always after the change it replaces (the other iPhone's clock may be ahead).
    static func time(after last: Double?, now: Double) -> Double { max(now, (last ?? 0) + 0.001) }

    /// A stored picture shows one of these photos: its file name starts with the photo's ID (`WidgetFeeder`).
    static func shows(file: String, _ ids: Set<String>) -> Bool { ids.contains { file.hasPrefix($0 + "-") } }
}

/// Content that was hidden or shown again, where no file in Drime is known for it.
struct HiddenContent: Codable, Equatable, Sendable {
    /// SHA-256
    var s: String
    var h: Bool
    /// Seconds since 1970
    var t: Double
}

/// One file in Drime was hidden or shown again, and when.
struct HiddenMark: Codable, Equatable, Sendable {
    /// Drime entry
    var e: Int64
    /// SHA-256 of its content
    var s: String?
    var h: Bool
    /// Seconds since 1970
    var t: Double
}

/// The hidden list as it is kept in Drime. `entries` and `hashes`: what is hidden now (all that version 1 had).
/// `marks` (version 2) also says when, and what was shown again: so two devices can combine their lists. `contents` does the same for what is
/// known by its content only (docs/devices-format.md, section 8).
struct HiddenManifest: Codable, Equatable, Sendable {
    var version = 2
    var entries: [Int64] = []
    var hashes: [String] = []
    var marks: [HiddenMark]? = nil
    var contents: [HiddenContent]? = nil

    static func read(_ d: Data) -> HiddenManifest? { try? JSONDecoder().decode(HiddenManifest.self, from: d) }
}

/// What is known about hidden files, from one iPhone or from the list in Drime. Combining two of them: for each file the
/// later change counts; at the same time, or when a list does not say when, the photo stays hidden.
struct HiddenState: Equatable, Sendable {
    struct Flag: Equatable, Sendable {
        var hidden: Bool
        /// 0: before the app kept the time
        var at: Double
        /// From a list of version 1, dated by its file
        var undated = false
    }
    var entries: [Int64: Flag] = [:]
    var hashes: [String: Flag] = [:]
    private var sha: [Int64: String] = [:]

    static func later(_ a: Flag?, _ b: Flag) -> Flag {
        guard let a else { return b }
        if a.at != b.at { return a.at > b.at ? a : b }
        return a.hidden ? a : b
    }

    mutating func add(_ entry: Int64, sha s: String?, _ f: Flag) {
        entries[entry] = Self.later(entries[entry], f)
        guard let s, !s.isEmpty else { return }
        sha[entry] = s
        hashes[s] = Self.later(hashes[s], f)
    }

    /// `files`: every readable copy of the list with the time it was written. Copies of version 2 are all combined (two
    /// iPhones may have written at once). A copy of version 1 is a whole list by itself: only the newest counts, and only
    /// when it is newer than every copy of version 2 – else it was combined when that one was written.
    init(_ files: [(manifest: HiddenManifest, written: Double)] = []) {
        var newest = 0.0
        for f in files { if let m = f.manifest.marks {
            newest = max(newest, f.written)
            for x in m { add(x.e, sha: x.s, Flag(hidden: x.h, at: x.t)) }
            for x in f.manifest.contents ?? [] { hashes[x.s] = Self.later(hashes[x.s], Flag(hidden: x.h, at: x.t)) }
            // taken over from a list of version 1 by a version that didn't know `contents`
            let dated = Set(m.compactMap(\.s)).union((f.manifest.contents ?? []).map(\.s))
            for s in f.manifest.hashes where !dated.contains(s) { hashes[s] = Self.later(hashes[s], Flag(hidden: true, at: f.written, undated: true)) }
        } }
        if let f = files.filter({ $0.manifest.marks == nil }).max(by: { $0.written < $1.written }), f.written > newest {
            let flag = Flag(hidden: true, at: f.written, undated: true)
            for e in f.manifest.entries { add(e, sha: nil, flag) }
            for s in f.manifest.hashes { hashes[s] = Self.later(hashes[s], flag) }
        }
    }

    /// `self` holds what is hidden, `shown` what was shown again on the same iPhone: a file in both stays hidden.
    func keeping(_ shown: HiddenState) -> HiddenState {
        var s = self
        s.sha.merge(shown.sha) { mine, _ in mine }
        for (e, f) in shown.entries { s.entries[e] = entries[e].map { Flag(hidden: true, at: max($0.at, f.at)) } ?? f }
        for (h, f) in shown.hashes { s.hashes[h] = hashes[h].map { Flag(hidden: true, at: max($0.at, f.at)) } ?? f }
        return s
    }

    /// `self` is this iPhone, `other` the list in Drime. `merged` is what Drime should hold, `changes` what is news here.
    func combined(with other: HiddenState) -> (merged: HiddenState, changes: HiddenState) {
        func pick(_ mine: Flag?, _ theirs: Flag) -> Flag {
            // shown again here before the app kept the time: this iPhone's own old list does not hide it again
            if let mine, theirs.undated, !mine.hidden, mine.at == 0 { return mine }
            return Self.later(mine, theirs)
        }
        var merged = self, changes = HiddenState()
        merged.sha.merge(other.sha) { mine, _ in mine }
        for (e, f) in other.entries {
            let p = pick(entries[e], f)
            merged.entries[e] = Flag(hidden: p.hidden, at: p.at)
            if p != entries[e] { changes.entries[e] = p }
        }
        for (s, f) in other.hashes {
            let p = pick(hashes[s], f)
            merged.hashes[s] = Flag(hidden: p.hidden, at: p.at)
            if p != hashes[s] { changes.hashes[s] = p }
        }
        return (merged, changes)
    }

    var isEmpty: Bool { entries.isEmpty && hashes.isEmpty }

    /// For a photo with these files: the latest of what is said about them. `sha` (only given after a reinstall, when
    /// the same photo may be in Drime under another entry) hides what no entry speaks of; it never shows anything.
    func flag(_ e: [Int64], sha s: [String] = []) -> Flag? {
        var f: Flag?
        for x in e.compactMap({ entries[$0] }) { f = Self.later(f, x) }
        if f == nil { for x in s.compactMap({ hashes[$0] }) where x.hidden { f = Self.later(f, x) } }
        return f
    }

    var manifest: HiddenManifest {
        var m = HiddenManifest()
        m.entries = entries.filter(\.value.hidden).keys.sorted()
        m.hashes = hashes.filter(\.value.hidden).keys.sorted()
        m.marks = entries.keys.sorted().map { HiddenMark(e: $0, s: sha[$0], h: entries[$0]!.hidden, t: entries[$0]!.at) }
        // what the marks don't say
        var told: [String: Flag] = [:]
        for x in m.marks ?? [] { if let s = x.s { told[s] = Self.later(told[s], Flag(hidden: x.h, at: x.t)) } }
        let more = hashes.keys.sorted().compactMap { s -> HiddenContent? in
            let f = hashes[s]!
            return told[s].map { $0.hidden == f.hidden && $0.at == f.at } == true ? nil : HiddenContent(s: s, h: f.hidden, t: f.at)
        }
        m.contents = more.isEmpty ? nil : more
        return m
    }
}

/// A file of a photo that the backup leaves out, and where Hide put it in Drime: the other frames of a burst, the RAW
/// beside a JPEG, how an edit was made, the edited motion of a Live Photo … With them Unhide puts back the whole photo;
/// then they leave Drime again (`PhotoParts`).
struct PhotoFile: Codable, Sendable, Hashable {
    /// 0: the photo itself, then the other frames of its burst (`PhotoFrame`)
    var frame = 0
    /// `PHAssetResourceType`
    var type: Int
    /// 0: on its way to Drime
    var entry: Int64 = 0
    /// Drime's download key
    var hash = ""
    var sha: String
    /// File name in Photos
    var name: String
    /// Hide uploaded it. Else it was in Drime before and stays there.
    var mine = true

    enum Kind { static let photo = 1, video = 2, rawPhoto = 4, editedPhoto = 5, editedVideo = 6, edit = 7, motion = 9, proxy = 19 }
    /// What an edited version is computed from: Photos can do without
    static let bases: Set<Int> = [8, 11, 12]
    /// An edit and everything made by it
    static let edits: Set<Int> = [5, 6, 7, 8, 10, 11, 12]

    /// Name in Drime: never that of another file there (Drime would keep it as a new version of that one).
    static func nameInDrime(_ photo: String, _ file: String, sha: String) -> String {
        let stem = (photo as NSString).deletingPathExtension, ext = (file as NSString).pathExtension
        return FileNames.own((stem.isEmpty ? "IMG" : stem) + (ext.isEmpty ? "" : ".\(ext)"), sha: sha)
    }

    /// A file with such a name was sent by Hide.
    static func isPart(_ name: String, sha: String) -> Bool {
        sha.count >= 8 && (name as NSString).deletingPathExtension.hasSuffix("-\(sha.prefix(8))")
    }

    /// Which files to make the photo from, best first: all, all but the bases, the originals only (no edit).
    static func attempts(_ types: [Int]) -> [[Int]] {
        var out: [[Int]] = []
        for t in [types, types.filter { !bases.contains($0) }, types.filter { !edits.contains($0) }] where !out.contains(t) && !t.isEmpty { out.append(t) }
        return out
    }

    /// Listed in Drime by now: files that were on their way when the app ended.
    static func found(_ files: [PhotoFile], in listed: [String: (entry: Int64, hash: String)]) -> [PhotoFile] {
        files.map { f in
            guard f.entry == 0, let c = listed[f.sha] else { return f }
            var x = f; x.entry = c.entry; x.hash = c.hash; return x
        }
    }
}

/// Photos groups the frames of a burst by an ID in their files (Apple's maker note). Frames with the ID of a burst that lies
/// in Recently Deleted can end up without one that stands for them: Photos shows none of them then, and nothing an app can
/// do brings them back. So a burst comes back with an ID of its own. Only these 36 letters of each file differ.
enum BurstID {
    static func replaced(_ d: Data, _ olds: [String], with new: String) -> Data {
        var out = d
        for old in Set(olds) where old != new && old.utf8.count == new.utf8.count && old.utf8.count >= 16 {
            let a = Data(old.utf8), b = Data(new.utf8)
            var from = out.startIndex
            while let r = out.range(of: a, in: from..<out.endIndex) { out.replaceSubrange(r, with: b); from = r.lowerBound + b.count }
        }
        return out
    }
}

/// Another frame of a burst
struct PhotoFrame: Codable, Sendable, Hashable {
    var date: Date?
    var latitude: Double?
    var longitude: Double?
    var favorite = false
    var albums: [String] = []
}

/// A file Drime has proven to hold: entry and SHA-256 of its content.
struct FileProof: Codable, Sendable, Hashable { var entry: Int64; var sha: String }

/// What is still to be sent, in order. A video does not go out beside another one: until that is through, the photos behind it
/// are given out first.
struct Outbox<Item> {
    private var videos: ArraySlice<(place: Int, item: Item)>
    private var photos: ArraySlice<(place: Int, item: Item)>

    init(_ items: [Item], isVideo: (Item) -> Bool) {
        let places = items.enumerated().map { (place: $0.offset, item: $0.element) }
        videos = places.filter { isVideo($0.item) }[...]
        photos = places.filter { !isVideo($0.item) }[...]
    }

    mutating func next(videoToo: Bool) -> Item? {
        guard videoToo, let video = videos.first, video.place < photos.first?.place ?? .max else { return photos.popFirst()?.item }
        videos.removeFirst()
        return video.item
    }
}
