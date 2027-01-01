import Foundation

/// The files for the Worker (docs/mcp-format.md, section 4), made from a snapshot. Pure: hashing and compression come
/// from the caller, so scripts/check-mcp.swift runs it on Linux too.
struct AgentIndex: Codable, Sendable {
    struct File: Codable, Sendable, Equatable { var name: String; var hash: String; var bytes: Int }
    struct Part: Codable, Sendable, Equatable { var items = 0; var bytes: Int64 = 0 }
    struct Totals: Codable, Sendable, Equatable {
        var items = 0, photos = 0, videos = 0, livePhotos = 0, favorites = 0, backedUp = 0
        var oldest: String?, newest: String?
        var perYear: [String: Int] = [:]
        var phone = Part(), freed = Part(), drime = Part()
        var photo = Part(), video = Part(), screenshot = Part(), inDrime = Part(), canBeFreed = Part()
        enum CodingKeys: String, CodingKey {
            case items, photos, videos, favorites, oldest, newest, phone, freed, drime, photo, video, screenshot
            case livePhotos = "live_photos", backedUp = "backed_up", perYear = "per_year", inDrime = "in_drime", canBeFreed = "can_be_freed"
        }
    }
    struct Shard: Codable, Sendable, Equatable {
        var key: String, from: String, to: String, count: Int
        var items: File
        var text: File?, pictures: File?, files: File?
    }
    struct Group: Codable, Sendable, Equatable { var id: String; var name: String; var count: Int; var `in`: [String] }
    struct Person: Codable, Sendable, Equatable {
        var id: String; var name: String; var photos: Int; var `in`: [String]
        /// Key of the file in `fits` that says how well the group hangs together
        var fit: String?
    }
    struct Fits: Codable, Sendable, Equatable { var key: String; var file: File }
    struct Large: Codable, Sendable, Equatable { var id: String; var bytes: Int64; var shard: String }

    var format = "homeroll-agent-index"
    var version = AgentFormat.version
    var generation: Int64 = 0
    var written = ""
    var app = ""
    var allowChanges = false, sharesPeople = false, sharesLocations = false, sharesPictures = false, sharesOriginals = false
    var totals = Totals()
    var shards: [Shard] = []
    var duplicates: File?
    var duplicateGroups = 0
    var extraCopiesBytes: Int64 = 0
    var albums: [Group] = []
    var people: [Person] = []
    var fits: [Fits]?
    var largest: [Large] = []
    var storage: AgentStorage?

    enum CodingKeys: String, CodingKey {
        case format, version, generation, written, app, totals, shards, duplicates, albums, people, fits, largest, storage
        case allowChanges = "allow_changes", sharesPeople = "shares_people", sharesLocations = "shares_locations", sharesPictures = "shares_pictures", sharesOriginals = "shares_originals"
        case duplicateGroups = "duplicate_groups", extraCopiesBytes = "extra_copies_bytes"
    }
}

struct AgentItemsFile: Codable, Sendable { var format = "homeroll-agent-items"; var version = AgentFormat.version; var items: [AgentItem] }
struct AgentTextFile: Codable, Sendable { var format = "homeroll-agent-text"; var version = AgentFormat.version; var text: [String: String] }
struct AgentPicturesFile: Codable, Sendable { var format = "homeroll-agent-pictures"; var version = AgentFormat.version; var pictures: [String: String] }
struct AgentFilesFile: Codable, Sendable { var format = "homeroll-agent-files"; var version = AgentFormat.version; var files: [String: AgentStored] }
struct AgentFitsFile: Codable, Sendable { var format = "homeroll-agent-fits"; var version = AgentFormat.version; var people: [String: AgentFit] }
struct AgentDuplicatesFile: Codable, Sendable { var format = "homeroll-agent-duplicates"; var version = AgentFormat.version; var groups: [AgentDuplicateGroup] }

extension AgentSnapshot {
    /// The same without these items: hidden since it was made. They leave every list and every count.
    func without(_ gone: Set<String>) -> AgentSnapshot {
        guard !gone.isEmpty, items.contains(where: { gone.contains($0.id) }) else { return self }
        var s = self
        var albumLess: [String: Int] = [:], personLess: [String: Int] = [:]
        var size: [String: Int64] = [:]
        s.items = items.filter { i in
            size[i.id] = i.size
            guard gone.contains(i.id) else { return true }
            for a in i.albums ?? [] { albumLess[a, default: 0] += 1 }
            for p in i.people ?? [] { personLess[p, default: 0] += 1 }
            return false
        }
        for id in gone { s.stored[id] = nil }
        let who = Set(people.map(\.id))
        s.fits = fits.mapValues { f in
            let years = Dictionary((f.inside + f.missing).map { ($0.id, $0.year) }, uniquingKeysWith: { a, _ in a })
            return f.shown({ gone.contains($0) ? nil : years[$0] }, who)
        }
        for n in s.albums.indices { s.albums[n].count = max(0, s.albums[n].count - (albumLess[s.albums[n].id] ?? 0)) }
        for n in s.people.indices { s.people[n].photos = max(0, s.people[n].photos - (personLess[s.people[n].id] ?? 0)) }
        s.people.removeAll { $0.photos == 0 }
        s.duplicates = duplicates.compactMap { g in
            guard g.items.contains(where: gone.contains) else { return g }
            var g = g
            g.items.removeAll(where: gone.contains)
            guard g.items.count > 1 else { return nil }
            if gone.contains(g.keep) { g.keep = g.items.max { (size[$0] ?? 0, $1) < (size[$1] ?? 0, $0) } ?? g.items[0]; g.reason = "is the larger file" }
            g.bytes = g.items.reduce(0) { $0 + ($1 == g.keep ? 0 : size[$1] ?? 0) }
            return g
        }
        return s
    }
}

enum AgentExport {
    struct Slice: Sendable { var key: String; var items: ArraySlice<AgentItem> }

    /// Items (oldest first) per year, a year cut into parts of `size`: "2024", "2024.2", …
    static func slices(_ items: [AgentItem], size: Int = AgentFormat.itemsPerShard) -> [Slice] {
        var out: [Slice] = []
        var start = items.startIndex
        while start < items.endIndex {
            let year = items[start].year
            var end = start
            while end < items.endIndex, items[end].year == year { end += 1 }
            var part = 1
            for s in stride(from: start, to: end, by: size) {
                out.append(Slice(key: part == 1 ? year : "\(year).\(part)", items: items[s..<min(end, s + size)]))
                part += 1
            }
            start = end
        }
        return out
    }

    /// One file still to be named by its content and stored: `prefix` + sum + ".json.deflate".
    struct Draft: Sendable { var prefix: String; var json: Data }

    struct ShardDraft: Sendable { var key: String; var items: Draft; var text: Draft?; var pictures: Draft?; var files: Draft? }

    static func draft(_ s: Slice, pictures: [String: String], stored: [String: AgentStored] = [:]) throws -> ShardDraft {
        var text: [String: String] = [:], pics: [String: String] = [:], files: [String: AgentStored] = [:]
        let rows = s.items.map { i -> AgentItem in
            if let t = i.text, !t.isEmpty { text[i.id] = t }
            if let p = pictures[i.id] { pics[i.id] = p }
            if let f = stored[i.id] { files[i.id] = f }
            var i = i; i.text = nil; return i
        }
        return ShardDraft(key: s.key, items: Draft(prefix: "agent-items-v1-\(s.key)-", json: try AgentCoding.encode(AgentItemsFile(items: rows))),
                          text: text.isEmpty ? nil : Draft(prefix: "agent-text-v1-\(s.key)-", json: try AgentCoding.encode(AgentTextFile(text: text))),
                          pictures: pics.isEmpty ? nil : Draft(prefix: "agent-pictures-v1-\(s.key)-", json: try AgentCoding.encode(AgentPicturesFile(pictures: pics))),
                          files: files.isEmpty ? nil : Draft(prefix: "agent-files-v1-\(s.key)-", json: try AgentCoding.encode(AgentFilesFile(files: files))))
    }

    /// Duplicates with the shards of their items, so the Worker need not look for them in the whole library.
    static func duplicates(_ s: AgentSnapshot, slices: [Slice]) throws -> Draft {
        let wanted = Set(s.duplicates.flatMap(\.items))
        var shard: [String: String] = [:]
        for x in slices { for i in x.items where wanted.contains(i.id) { shard[i.id] = x.key } }
        let groups = s.duplicates.map { g in var g = g; g.in = Set(g.items.compactMap { shard[$0] }).sorted(); return g }
        return Draft(prefix: "agent-duplicates-v1-", json: try AgentCoding.encode(AgentDuplicatesFile(groups: groups)))
    }

    /// How well each person's group hangs together, several people in a file (by ID, so a change touches few of them).
    static func fits(_ s: AgentSnapshot, rows: Int = 2_000) throws -> [(key: String, people: [String], draft: Draft)] {
        var out: [(key: String, people: [String], draft: Draft)] = [], part: [String: AgentFit] = [:], n = 0
        func close() throws {
            guard !part.isEmpty else { return }
            let key = "\(out.count + 1)"
            out.append((key, part.keys.sorted(), Draft(prefix: "agent-fits-v1-\(key)-", json: try AgentCoding.encode(AgentFitsFile(people: part)))))
            part = [:]; n = 0
        }
        for (id, f) in s.fits.sorted(by: { $0.key < $1.key }) {
            let size = f.inside.count + f.missing.count
            if n > 0, n + size > rows { try close() }
            part[id] = f; n += size
        }
        try close()
        return out
    }

    /// Everything in the index that does not depend on stored files.
    static func index(_ s: AgentSnapshot, slices: [Slice], app: String) -> AgentIndex {
        var x = AgentIndex()
        x.generation = s.generation; x.written = s.written; x.app = app
        x.allowChanges = s.sharing.changes; x.sharesPeople = s.sharing.people
        x.sharesLocations = s.sharing.locations; x.sharesPictures = s.sharing.pictures > 0; x.sharesOriginals = s.sharing.originals
        x.totals = totals(s.items)
        x.duplicateGroups = s.duplicates.count
        x.extraCopiesBytes = s.duplicates.filter { $0.kind == "identical" }.reduce(0) { $0 + $1.bytes }
        var albums: [String: [String]] = [:], people: [String: [String]] = [:], large: [AgentIndex.Large] = []
        for slice in slices {
            for i in slice.items {
                for a in i.albums ?? [] where albums[a]?.last != slice.key { albums[a, default: []].append(slice.key) }
                for p in i.people ?? [] where people[p]?.last != slice.key { people[p, default: []].append(slice.key) }
                if let b = i.size { large.append(.init(id: i.id, bytes: b, shard: slice.key)) }
            }
        }
        x.albums = s.albums.map { .init(id: $0.id, name: $0.name, count: $0.count, in: albums[$0.id] ?? []) }
        x.people = s.people.map { .init(id: $0.id, name: $0.name, photos: $0.photos, in: people[$0.id] ?? []) }
        x.largest = Array(large.sorted { ($0.bytes, $0.id) > ($1.bytes, $1.id) }.prefix(50))
        x.storage = s.storage
        return x
    }

    static func totals(_ items: [AgentItem]) -> AgentIndex.Totals {
        var t = AgentIndex.Totals()
        func add(_ p: inout AgentIndex.Part, _ i: AgentItem) { p.items += 1; p.bytes += i.size ?? 0 }
        for i in items {
            t.items += 1
            if i.type == "video" { t.videos += 1; add(&t.video, i) } else { t.photos += 1; add(&t.photo, i) }
            if i.live == true { t.livePhotos += 1 }
            if i.fav == true { t.favorites += 1 }
            if i.backedUp { t.backedUp += 1; add(&t.inDrime, i) }
            t.perYear[i.year, default: 0] += 1
            switch i.where {
            case "phone": add(&t.phone, i); if i.backedUp { add(&t.canBeFreed, i) }
            case "freed": add(&t.freed, i)
            default: add(&t.drime, i)
            }
            if i.tags?.contains("screenshot") == true { add(&t.screenshot, i) }
        }
        t.oldest = items.first?.taken; t.newest = items.last?.taken
        return t
    }

    /// Equal for two indexes that say the same. Time, number and free space do not count: they alone are no reason to write.
    static func fingerprint(_ x: AgentIndex) throws -> String {
        var x = x
        x.generation = 0; x.written = ""; x.storage = nil
        // FNV-1a, 64 bit: only compared with the one before
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in try AgentCoding.encode(x) { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return String(h, radix: 16)
    }

    struct PicturePlan: Equatable {
        /// item → entry of its picture
        var keep: [String: Int64] = [:]
        var missing: [(id: String, name: String)] = []
        var stale: [Int64] = []
        static func == (a: Self, b: Self) -> Bool {
            a.keep == b.keep && a.stale == b.stale && a.missing.map(\.id) == b.missing.map(\.id) && a.missing.map(\.name) == b.missing.map(\.name)
        }
    }

    /// `items`: oldest first. Pictures are named "<item>.<version>.bin". Wanted are those of the newest `limit` items; ones that
    /// slipped a little out of that range stay, so a new photo does not throw out an old picture every time.
    static func pictures(_ items: [String], versions: [String: String], limit: Int, there: [(id: Int64, name: String)]) -> PicturePlan {
        var p = PicturePlan()
        var wanted: [String: String] = [:]     // name → item
        guard limit > 0 else { p.stale = there.map(\.id).sorted(); return p }
        let having = items.reversed().filter { versions[$0] != nil }
        var order: [(String, String)] = []
        for (n, id) in having.prefix(limit + limit / 4).enumerated() {
            let name = "\(id).\(versions[id]!).bin"
            wanted[name] = id
            if n < limit { order.append((id, name)) }
        }
        for e in there.sorted(by: { $0.id > $1.id }) {
            if let id = wanted[e.name], p.keep[id] == nil { p.keep[id] = e.id } else { p.stale.append(e.id) }
        }
        p.missing = order.filter { p.keep[$0.0] == nil }.map { (id: $0.0, name: $0.1) }
        p.stale.sort()
        return p
    }

    /// Files in the agent folder that the new index does not name. Only names this app gives are ever returned, so
    /// nothing else in the folder can be moved to the trash.
    static func stale(_ existing: [(id: Int64, name: String)], used: Set<Int64>) -> [Int64] {
        let ours = ["agent-index-v1", "agent-items-v1-", "agent-text-v1-", "agent-pictures-v1-", "agent-files-v1-", "agent-fits-v1-", "agent-duplicates-v1-", "agent-results-v1"]
        return existing.filter { e in !used.contains(e.id) && ours.contains { e.name.hasPrefix($0) } }.map(\.id)
    }

    /// A list file of this export by its whole name (also with the number Drime adds on a clash). Only these are ever
    /// deleted for good after they were replaced, never pictures, changes or folders.
    static func erasable(_ name: String) -> Bool {
        let clash = #"( ?\(\d+\)| ?\d{1,3})?"#
        let one = "agent-index-v1\(clash)(\\.json)?\(clash)\\.deflate|agent-results-v1\(clash)\\.json"
        let many = "agent-(items|text|pictures|files|fits)-v1-[0-9.]+-[0-9a-f]{12}\(clash)(\\.json)?\(clash)\\.deflate|agent-duplicates-v1-[0-9a-f]{12}\(clash)(\\.json)?\(clash)\\.deflate"
        return name.range(of: "^(\(one)|\(many))$", options: .regularExpression) != nil
    }
}
