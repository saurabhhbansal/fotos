// Checks the backup and preview decisions without a simulator:
//   swiftc Shared/FileNames.swift App/Backup/FolderTrail.swift App/Drime/Departure.swift App/Backup/BackupRules.swift App/Backup/BackupScope.swift App/Core/PreviewPolicy.swift scripts/check-backup.swift -o /tmp/check-backup && /tmp/check-backup
import Foundation

@main struct Check {
    static var failures = 0
    static func expect(_ ok: Bool, _ what: String, line: Int = #line) {
        if !ok { failures += 1; print("FAILED line \(line): \(what)") }
    }

    /// A deletion that was cut off
    static func departures() {
        typealias I = Departure.Item
        let a = I(photos: ["a"], records: ["a"], files: [1, 2], hidden: []), b = I(photos: ["b", "b2"], records: ["b"], files: [3], hidden: [])
        let c = I(photos: [], records: [], files: [4], hidden: [])
        func due(_ i: [I], removed: Bool, _ present: Set<String>) -> [Int64] {
            Departure(id: "1", at: 1, items: i, removed: removed).due(present: present).flatMap(\.files)
        }
        expect(due([a, b, c], removed: true, []) == [1, 2, 3, 4], "Drime was out of reach: all of it")
        expect(due([a, b, c], removed: false, []) == [1, 2, 3, 4], "ended before the answer was noted")
        expect(due([a, b, c], removed: false, ["a", "b", "b2"]).isEmpty, "declined, or never answered: nothing, also not what is only in Drime")
        expect(due([a, b, c], removed: true, ["a"]) == [3, 4], "recovered in Photos meanwhile: it keeps its files")
        expect(due([a, b], removed: true, ["b2"]) == [1, 2], "one of its copies is there")
        expect(due([c], removed: false, []).isEmpty, "only in Drime, and nobody answered")
        let d = Departure(id: "1", at: 1, items: [a], removed: true)
        expect((try? JSONDecoder().decode(Departure.self, from: JSONEncoder().encode(d))) == d, "stored and read again")
    }

    /// Which albums are backed up
    static func scope() {
        typealias B = BackupScope
        typealias P = BackupScope.Pick
        expect(B.includes(only: false, picked: false, unsure: false) && !B.includes(only: false, picked: true, unsure: false), "all but some")
        expect(B.includes(only: true, picked: true, unsure: false) && !B.includes(only: true, picked: false, unsure: false), "only some")
        expect(!B.includes(only: false, picked: false, unsure: true), "an album to leave out can't be read: nothing goes out")

        var s = B.read(nil)
        expect(!s.limits && !s.isEmpty && s.summary == "All photos and videos", "after an update: everything, as before")
        s.picks.append(P(.videos))
        expect(s.limits && s.leftOut == [P(.videos)] && s.chosen == nil && s.summary == "All except Videos", "left out")
        s.only = true
        expect(s.isEmpty && s.limits && s.picks.isEmpty, "only what is chosen, and nothing is")
        s.picks = [P(.screenRecordings), P(album: "A/1", name: "Paris")]
        expect(s.summary == "Only Screen Recordings and Paris" && s.leftOut == [P(.videos)], "the other list is kept")
        expect(B.read(try! JSONEncoder().encode(s)) == s, "stored and read again")
        expect(B.read(Data("x".utf8)).isEmpty, "unreadable: nothing goes out")
        expect(P(.raw).kind == .raw && P(.raw).album == nil && P(album: "A/1", name: "").album == "A/1" && P(album: "A/1", name: "").kind == nil, "IDs")
        for (k, id) in zip(B.Kind.allCases, ["favorites", "videos", "screenshots", "screenRecordings", "selfies", "livePhotos", "portraits", "panoramas", "slomo",
                                             "timelapse", "cinematic", "bursts", "raw", "animated"]) { expect(P(k).id == "kind:" + id, "stored name of \(k)") }

        let paris = P(album: "A/1", name: "Paris"), there = [(id: "A/1", name: "Paris 2024"), (id: "A/2", name: "Paris"), (id: "A/3", name: "")]
        expect(B.find([paris, P(.raw)], in: there).albums == ["A/1"], "by ID, also when renamed")
        let moved = B.find([P(album: "Z", name: "Paris")], in: there)
        expect(moved.albums == ["A/2"] && moved.missing.isEmpty, "a new iPhone: by name")
        let gone = B.find([P(album: "Z", name: "Rome"), P(album: "Y", name: "")], in: there)
        expect(gone.albums.isEmpty && gone.missing.count == 2, "gone; an empty name matches nothing")
        expect(B.current([P(album: "Z", name: "Paris"), P(.raw), P(album: "Y", name: "Rome")], in: there)
               == [P(.raw), P(album: "A/2", name: "Paris"), P(album: "Y", name: "Rome")], "list brought up to date")
    }

    /// Hidden photos: which IDs count, and the list several iPhones share (`HiddenSync`)
    static func hidden() {
        typealias H = HiddenRules
        expect(H.isHidden("A", entries: [], flagged: ["A"]), "own flag")
        expect(!H.isHidden("A", entries: [7], flagged: []), "nothing flagged")
        expect(!H.isHidden("A", entries: [7], flagged: ["drime-8", "B"]), "another photo")
        expect(H.isHidden("A", entries: [7], flagged: ["drime-7"]), "known as a file in Drime before")
        expect(H.isHidden("A", entries: [7, 11], flagged: ["drime-11"]), "another form of the photo")
        expect(H.ids("A", entries: [7, 11]) == ["A", "drime-7", "drime-11"], "every ID")
        expect(!H.isHidden("A", entries: [7, 11], flagged: Set(["A", "drime-7", "drime-11", "C"]).subtracting(H.ids("A", entries: [7, 11]))), "shown again")
        expect(H.leftUnnoted(freed: false, present: false, snapshot: true, hidden: true, leaving: false, full: true), "removed, not noted")
        expect(!H.leftUnnoted(freed: false, present: true, snapshot: true, hidden: true, leaving: false, full: true), "prompt declined: still in Photos")
        expect(!H.leftUnnoted(freed: false, present: false, snapshot: true, hidden: true, leaving: false, full: false), "limited access: may still be there")
        expect(!H.leftUnnoted(freed: false, present: false, snapshot: true, hidden: false, leaving: false, full: true), "deleted by the owner, not hidden")
        expect(H.leftUnnoted(freed: false, present: false, snapshot: true, hidden: false, leaving: true, full: true), "freed, not noted")
        expect(!H.leftUnnoted(freed: false, present: true, snapshot: true, hidden: false, leaving: true, full: true), "free up declined")
        expect(!H.leftUnnoted(freed: true, present: false, snapshot: true, hidden: true, leaving: false, full: true), "noted")
        expect(H.time(after: nil, now: 5) == 5 && H.time(after: 9, now: 5) > 9, "always after the change it replaces")
        expect(H.shows(file: "A-v1.jpg", ["A"]) && !H.shows(file: "AB-v1.jpg", ["A"]) && !H.shows(file: "A-v1.jpg", []), "stored picture")

        typealias S = HiddenState
        func state(_ f: [(Int64, Bool, Double)]) -> S { var s = S(); for x in f { s.add(x.0, sha: "h\(x.0)", .init(hidden: x.1, at: x.2)) }; return s }
        func v1(_ e: [Int64], _ h: [String] = []) -> HiddenManifest {
            HiddenManifest.read(try! JSONSerialization.data(withJSONObject: ["version": 1, "entries": e, "hashes": h] as [String: Any]))!
        }
        func stored(_ s: S, _ t: Double) -> (manifest: HiddenManifest, written: Double) {
            (HiddenManifest.read(try! JSONEncoder().encode(s.manifest))!, t)   // as it comes back from Drime
        }
        func on(_ s: S, _ e: Int64) -> Bool? { s.entries[e]?.hidden }

        // written and read again: the same, and nothing new
        let one = state([(1, true, 10), (2, false, 20)])
        expect(S([stored(one, 30)]) == one, "round trip")
        expect(one.combined(with: S([stored(one, 30)])).changes.isEmpty, "own list is no news")
        expect(one.manifest.entries == [1] && one.manifest.hashes == ["h1"], "older versions read what is hidden now")

        // two iPhones
        let a = state([(1, true, 10)]), b = state([(2, true, 11)])
        let ab = a.combined(with: b)
        expect(on(ab.merged, 1) == true && on(ab.merged, 2) == true, "both lists are kept")
        expect(ab.changes.entries.keys.sorted() == [2], "only the other one's photo is news")
        expect(ab.merged == b.combined(with: a).merged, "same result on both")
        let later = state([(1, false, 50)])
        expect(on(a.combined(with: later).merged, 1) == false && on(later.combined(with: a).merged, 1) == false, "shown again later: on both")
        expect(on(state([(1, true, 60)]).combined(with: later).merged, 1) == true, "hidden again after that")
        expect(on(state([(1, true, 50)]).combined(with: later).merged, 1) == true, "same moment: hidden")
        // written at once: both copies count
        let both = S([stored(a, 100), stored(b, 101)])
        expect(on(both, 1) == true && on(both, 2) == true, "two copies in Drime")
        // three, in any order
        let c = state([(1, false, 5), (3, true, 1)])
        expect(a.combined(with: later).merged.combined(with: c).merged == c.combined(with: a).merged.combined(with: later).merged, "order does not matter")

        // the list of version 1
        let fresh = S().combined(with: S([(v1([1], ["x"]), 100)]))
        expect(on(fresh.changes, 1) == true && fresh.changes.flag([9], sha: ["x"])?.hidden == true, "after a reinstall: by file and by content")
        expect(on(state([(1, false, 0)]).combined(with: S([(v1([1]), 100)])).merged, 1) == false, "shown again before the app kept the time")
        expect(on(state([(1, false, 0)]).combined(with: state([(1, true, 100)])).merged, 1) == true, "but another iPhone's dated change counts")
        expect(on(state([(1, false, 50)]).combined(with: S([(v1([1]), 100)])).merged, 1) == true, "list of an older app written after that: in doubt hidden")
        expect(on(state([(1, false, 150)]).combined(with: S([(v1([1]), 100)])).merged, 1) == false, "shown again after that list")
        let old = S([(v1([1]), 100), (v1([1, 2]), 90)])
        expect(on(old, 1) == true && on(old, 2) == nil, "2.0.11 left all its copies behind: only the newest counts")
        expect(on(S([(v1([4]), 90), stored(a, 100)]), 4) == nil, "older than a copy of version 2: already combined in it")
        expect(on(S([(v1([4]), 110), stored(a, 100)]), 4) == true, "newer than it")
        expect(HiddenManifest.read(Data("{\"ver".utf8)) == nil && HiddenManifest.read(Data("[]".utf8)) == nil, "cut off: not an empty list")

        // content never shows a photo, and never speaks over what is known of its file
        let shown = state([(1, false, 50)])
        expect(shown.flag([9], sha: ["h1"]) == nil, "shown under another file: says nothing about this one")
        expect(state([(1, false, 50), (2, true, 60)]).flag([1], sha: ["h2"])?.hidden == false, "the file's own mark")
        expect(state([(1, true, 10), (2, false, 50)]).flag([1, 2])?.hidden == false, "one photo, several files: the later change")
        // two photos of one iPhone share a file: one hidden, one shown again
        let shared = state([(1, true, 10)]).keeping(state([(1, false, 50), (2, false, 5)]))
        expect(on(shared, 1) == true && on(shared, 2) == false, "a file stays hidden while one of its photos is")
    }

    /// What is known by its content only (docs/devices-format.md, section 8)
    static func hiddenContents() {
        typealias S = HiddenState
        func read(_ j: String, _ t: Double) -> (manifest: HiddenManifest, written: Double) { (HiddenManifest.read(Data(j.utf8))!, t) }
        func again(_ s: S, _ t: Double) -> S { S([(HiddenManifest.read(try! JSONEncoder().encode(s.manifest))!, t)]) }

        let plain = S([read(#"{"version":2,"entries":[1],"hashes":["h1"],"marks":[{"e":1,"s":"h1","h":true,"t":10}]}"#, 20)])
        expect(plain.manifest.contents == nil && !String(decoding: try! JSONEncoder().encode(plain.manifest), as: UTF8.self).contains("contents"), "nothing to say: the list stays as it was")

        let s = S([read(#"{"version":2,"entries":[],"hashes":["a"],"marks":[],"contents":[{"s":"a","h":true,"t":5},{"s":"b","h":false,"t":6}]}"#, 50)])
        expect(s.flag([9], sha: ["a"])?.at == 5 && s.flag([9], sha: ["b"]) == nil, "read with its own time; shown again says nothing")
        expect(s.manifest.contents?.map(\.s) == ["a", "b"] && again(s, 90) == s, "an unknown photo is written back as it was")
        expect(s.combined(with: again(s, 90)).changes.isEmpty, "no news, so nothing is written")
        let shown = S([read(#"{"version":2,"entries":[],"hashes":[],"marks":[],"contents":[{"s":"a","h":false,"t":7}]}"#, 60)])
        expect(s.combined(with: shown).merged.hashes["a"]?.hidden == false && shown.combined(with: s).merged.hashes["a"]?.hidden == false, "the later change counts, on both")
        let same = S([read(#"{"version":2,"entries":[],"hashes":[],"marks":[],"contents":[{"s":"a","h":false,"t":5}]}"#, 60)])
        expect(s.combined(with: same).merged.hashes["a"]?.hidden == true, "same time: hidden")

        // only in `hashes`: a list of version 1 that was taken over without a time
        let bare = S([read(#"{"version":2,"entries":[2],"hashes":["h2","x"],"marks":[{"e":2,"s":"h2","h":true,"t":10}]}"#, 30)])
        expect(bare.flag([9], sha: ["x"])?.hidden == true && bare.hashes["x"]?.at == 30, "hidden, dated by the file")
        expect(bare.hashes["h2"]?.at == 10, "not what a mark speaks of")
        let dated = S().combined(with: bare).merged
        expect(dated.manifest.contents == [HiddenContent(s: "x", h: true, t: 30)] && again(dated, 99).hashes["x"]?.at == 30, "from then on with a time, which no longer moves")
        // content and file don't agree: both are kept
        let apart = S([read(#"{"version":2,"entries":[],"hashes":["h1"],"marks":[{"e":1,"s":"h1","h":false,"t":10}],"contents":[{"s":"h1","h":true,"t":40}]}"#, 50)])
        expect(apart.entries[1]?.hidden == false && again(apart, 60) == apart, "a mark and a later word about the content")
    }

    /// Is a file in Drime really out of the trash?
    static func trail() {
        func answer(_ t: FolderTrail, _ tree: [Int64: FolderTrail.Folder], from p: Int64?) -> (there: Bool, asked: [Int64]) {
            var t = t, asked: [Int64] = []
            while true {
                switch t.next(from: p) {
                case .there: return (true, asked)
                case .gone: return (false, asked)
                case .ask(let id): asked.append(id); t.learn(id, tree[id] ?? .gone)
                }
            }
        }
        let tree: [Int64: FolderTrail.Folder] = [1: .inside(nil), 2: .inside(1), 3: .inside(2)]
        expect(answer(FolderTrail(), tree, from: nil) == (true, []), "at the top")
        expect(answer(FolderTrail(), tree, from: 3) == (true, [3, 2, 1]), "every folder is there, each asked once")
        expect(answer(FolderTrail(trashed: [2]), tree, from: 3) == (false, [3]), "a folder above is in the trash")
        expect(answer(FolderTrail(trashed: [1]), tree, from: 3) == (false, [3, 2]), "the one at the top is")
        expect(!answer(FolderTrail(), [3: .inside(2)], from: 3).there, "a folder can't be found")
        expect(!answer(FolderTrail(), [3: .gone], from: 3).there, "marked as deleted")
        expect(!answer(FolderTrail(), [3: .inside(4), 4: .inside(3)], from: 3).there, "a ring ends")
        var t = FolderTrail(trashed: [5])
        t.learn(5, .inside(nil))
        expect(t.next(from: 5) == .gone, "the trash has the last word")
    }

    /// Drime replaces a file when another one of its name comes
    static func fileNames() {
        typealias N = FileNames
        let sha = "0123ABCD" + String(repeating: "e", count: 56)
        expect(N.own("IMG_1.HEIC", sha: sha) == "IMG_1-0123abcd.HEIC", "marked by its content")
        expect(N.own(N.own("IMG_1.HEIC", sha: sha), sha: sha) == "IMG_1-0123abcd.HEIC", "once only")
        expect(N.own("photo", sha: sha) == "photo-0123abcd" && N.own("", sha: sha) == "IMG-0123abcd", "no extension, no name")
        expect(N.own("image.jpg", sha: sha) != N.own("image.jpg", sha: String(repeating: "f", count: 64)), "two pictures of one name")
        let long = N.own(String(repeating: "ä", count: 150) + ".jpeg", sha: sha)
        expect(long.hasSuffix("-0123abcd.jpeg") && long.utf8.count <= 200, "a long name keeps the mark")

        let files = [N.There(id: 1, name: "IMG_1.HEIC", sha: sha), N.There(id: 2, name: "img_1.MOV", sha: nil, video: true), N.There(id: 3, name: "IMG_2.JPG", sha: nil)]
        func moves(_ w: Set<String>, _ f: [N.There]) -> [String] { N.makingRoom(for: w, among: f).map { "\($0.id) \($0.name)" } }
        expect(moves(["IMG_3.HEIC"], files).isEmpty, "nobody is in the way")
        expect(moves(["img_1.heic"], files) == ["1 IMG_1-0123abcd.HEIC", "2 img_1-0123abcd.MOV"], "picture and motion step aside together")
        expect(moves(["IMG_1.MOV"], files) == ["1 IMG_1-0123abcd.HEIC", "2 img_1-0123abcd.MOV"], "also when only the motion is in the way")
        expect(moves(["IMG_2.JPG"], files) == ["3 IMG_2-3.JPG"], "its content is not known: its ID")
        expect(moves(["IMG_1.HEIC"], files + [N.There(id: 4, name: "IMG_1-0123ABCD.heic", sha: sha)]) == ["1 IMG_1-1.HEIC", "2 img_1-1.MOV"], "the new name is taken as well")
        expect(moves(["IMG_1.HEIC", "IMG_1-0123abcd.HEIC"], [files[0]]) == ["1 IMG_1-1.HEIC"], "never a name that is about to be taken")
        expect(N.rounds(["a", "b", "A", "a"]) { [$0] } == [["a", "b"], ["A"], ["a"]], "each name once in a request")
        expect(N.rounds([["a", "a.mov"], ["b", "A.MOV"]]) { $0 }.count == 2, "the motion counts as well")
        expect(N.numbered("a.jpg") { !["a.jpg", "a (1).jpg"].contains($0) } == "a (2).jpg", "numbered")
    }

    /// Files that only Hide uploads
    static func parts() {
        typealias F = PhotoFile
        expect(F.nameInDrime("IMG_1.HEIC", "IMG_1.DNG", sha: "0123456789ab") == "IMG_1-01234567.DNG", "a name of its own")
        expect(F.nameInDrime("", "Adjustments.plist", sha: "0123456789ab") == "IMG-01234567.plist", "nameless")
        expect(F.nameInDrime("IMG_1.JPG", "IMG_1", sha: "0123456789ab") == "IMG_1-01234567", "no extension")
        expect(F.isPart("IMG_1-01234567.DNG", sha: "0123456789ab") && !F.isPart("IMG_1.DNG", sha: "0123456789ab") && !F.isPart("a-.DNG", sha: ""), "recognised by it")
        expect(F.attempts([1]) == [[1]], "plain photo: one way")
        expect(F.attempts([1, 4]) == [[1, 4]], "RAW + JPEG: never without the RAW")
        expect(F.attempts([1, 4, 7, 5, 8]) == [[1, 4, 7, 5, 8], [1, 4, 7, 5], [1, 4]], "edited: all, without the base, without the edit")
        expect(F.attempts([1, 9, 7, 5, 10]) == [[1, 9, 7, 5, 10], [1, 9]], "edited Live Photo")
        let sent = PhotoFile(type: 4, entry: 7, hash: "h", sha: "a", name: "A.DNG"), under = PhotoFile(frame: 2, type: 1, sha: "b", name: "B.JPG")
        let found = F.found([sent, under], in: ["a": (9, "x"), "b": (8, "y")])
        expect(found[0] == sent && found[1].entry == 8 && found[1].hash == "y" && found[1].frame == 2, "only a file on its way is looked for")
        expect(F.found([under], in: [:]) == [under], "not there yet")
        let a = UUID().uuidString, b = UUID().uuidString, c = UUID().uuidString
        let file = Data([1, 2]) + Data(a.utf8) + Data([0, 3]) + Data(b.utf8) + Data([4]) + Data(a.utf8)
        expect(BurstID.replaced(file, [a, b], with: c) == Data([1, 2]) + Data(c.utf8) + Data([0, 3]) + Data(c.utf8) + Data([4]) + Data(c.utf8), "every burst ID replaced, nothing else")
        expect(BurstID.replaced(BurstID.replaced(file, [a], with: c), [c], with: a) == file, "and back")
        expect(BurstID.replaced(file, ["short"], with: c) == file && BurstID.replaced(Data(), [a], with: c).isEmpty, "never another length")
        expect((try? JSONDecoder().decode([PhotoFile].self, from: JSONEncoder().encode([sent, under]))) == [sent, under], "codable")
    }

    static func main() {
        departures()
        typealias R = BackupRules
        // what needs a backup
        func need(_ m: Double?, _ r: Double?, freed: Bool = false, copy: Bool = false, shared: Bool = false) -> R.Need {
            R.need(modified: m, record: r, freed: freed, compressedCopy: copy, sharedAlbum: shared)
        }
        expect(need(100, nil) == .original, "new item")
        expect(need(nil, nil) == .original, "new item without dates")
        expect(need(100, nil, copy: true) == .nothing, "compressed copy")
        expect(need(100, nil, shared: true) == .nothing, "shared album")
        expect(need(100, 100) == .nothing, "backed up")
        expect(need(100.9, 100) == .nothing, "rounding")
        expect(need(200, 100) == .changed, "changed since")
        expect(need(200, 0) == .changed, "edit not uploaded yet")
        expect(need(200, 100, freed: true) == .nothing, "freed")
        expect(need(nil, 100) == .nothing, "no modification date")
        // an edit that Photos no longer shows
        expect(R.oldEdit(nil, new: 2, here: nil, several: false) == .none && R.oldEdit(2, new: 2, here: true, several: false) == .none, "nothing replaced")
        expect(R.oldEdit(1, new: 2, here: true, several: false) == .trash, "a newer edit")
        expect(R.oldEdit(1, new: nil, here: true, several: false) == .trash, "reverted, made here")
        expect(R.oldEdit(1, new: nil, here: false, several: false) == .form && R.oldEdit(1, new: nil, here: nil, several: false) == .form, "reverted, made elsewhere or not known: stays")
        expect(R.oldEdit(1, new: 2, here: true, several: true) == .form && R.oldEdit(1, new: nil, here: true, several: true) == .form, "another device may show it")
        expect(R.afterChange(hasOriginal: true, hasRendition: false) == .noteOnly, "favorite only")
        expect(R.afterChange(hasOriginal: true, hasRendition: true) == .upload, "edit")
        expect(R.afterChange(hasOriginal: false, hasRendition: false) == .upload, "unreadable: not settled")

        // leaving Photos (Hide, Free Up Space)
        expect(R.mayLeavePhotos(burst: false, hasAlternatePhoto: false), "plain photo may leave")
        expect(!R.mayLeavePhotos(burst: true, hasAlternatePhoto: false), "Free Up Space leaves a burst: its other frames are nowhere else")
        expect(!R.mayLeavePhotos(burst: false, hasAlternatePhoto: true), "and a RAW+JPEG: the RAW is nowhere else")
        trail()
        fileNames()
        expect(R.unlisted([1, 2, 3], listed: [1], found: [2: 100_000], now: 100_500) == [3], "listed, or found elsewhere a while ago: not asked about")
        expect(R.unlisted([1, 2, 3], listed: [1], found: [2: 100_000], now: 190_000) == [2, 3], "asked again after a day")

        let proofs = [FileProof(entry: 1, sha: "a"), FileProof(entry: 2, sha: "b")]
        expect(R.proven([1, 2, nil], by: proofs), "original and motion proven")
        expect(!R.proven([1, 2, 3], by: proofs), "a new edit has to be proven, too")
        expect(!R.proven([1, nil, nil], by: nil) && !R.proven([1, nil, nil], by: []), "never proven")

        hidden()
        hiddenContents()
        parts()

        // retries
        expect(R.retryDelay(.network, attempts: 9) == 0, "network at once")
        expect((1...7).map { R.retryDelay(.other, attempts: $0) } == [900, 3600, 14400, 57600, 86400, 86400, 86400], "backoff")
        expect(R.retryDelay(.file, attempts: .max) == 86400, "no overflow")
        let now = Date(timeIntervalSince1970: 1_000_000)
        func issue(_ k: BackupIssue.Kind, _ n: Int, ago: Double) -> BackupIssue {
            BackupIssue(localID: "a", name: "n", kind: k, reason: "r", attempts: n, last: now.addingTimeInterval(-ago))
        }
        expect(!issue(.other, 1, ago: 899).due(now) && issue(.other, 1, ago: 900).due(now), "due after 15 min")
        expect(issue(.network, 5, ago: 0).due(now), "network due")
        expect(!R.endsRun(.server, inARow: 3) && R.endsRun(.server, inARow: 4) && !R.endsRun(.file, inARow: 99), "ends run")

        // reasons
        expect(R.reason(domain: "PHPhotosErrorDomain", code: 3164, text: "x").kind == .icloud, "iCloud")
        expect(R.reason(domain: "CloudPhotoLibraryErrorDomain", code: 1005, text: "x").kind == .icloud, "iCloud daemon")
        expect(R.reason(domain: NSPOSIXErrorDomain, code: 28, text: "x").kind == .phoneStorage, "disk full")
        expect(R.reason(domain: NSURLErrorDomain, code: -1005, text: "x").kind == .network, "network")
        expect(R.reason(domain: "Odd", code: 7, text: "").text.contains("Odd 7"), "never an empty reason")
        // names of uploads under way
        var names = UploadNames()
        expect(names.reserve("IMG_1.HEIC", in: 1, for: "a/main", taken: []) == "IMG_1.HEIC", "free")
        expect(names.reserve("img_1.heic", in: 1, for: "b/main", taken: []) == "img_1 (1).heic", "another one is sending that name")
        expect(names.reserve("IMG_1.HEIC", in: 1, for: "c/main", taken: ["img_1 (2).heic"]) == "IMG_1 (3).HEIC", "neither sending nor in Drime")
        expect(names.reserve("IMG_1.HEIC", in: 2, for: "b/main", taken: []) == "IMG_1.HEIC", "another folder")
        expect(names.reserve("IMG_1.HEIC", in: 1, for: "a/main", taken: []) == "IMG_1.HEIC", "the same upload once more")
        names.release("a/main")
        expect(names.reserve("IMG_1.HEIC", in: 1, for: "d/main", taken: []) == "IMG_1.HEIC", "free again")
        names = UploadNames()
        names.hold("IMG_7.HEIC", in: 1, for: "a/main")
        expect(names.reserve("img_7.heic", in: 1, for: "b/main", taken: []) == "img_7 (1).heic", "iOS went on sending it while the app was closed")
        expect(names.reserve("IMG_7.HEIC", in: 1, for: "a/main", taken: []) == "IMG_7.HEIC", "the same photo gets it again")
        names.hold("img_7.heic", in: 1, for: "c/main")
        expect(names.reserve("IMG_7.HEIC", in: 1, for: "a/main", taken: []) == "IMG_7.HEIC", "a name in use is not taken away")
        names = UploadNames()
        expect(names.reserve("scan", in: 1, for: "a/main", taken: ["scan"]) == "scan (1)", "no extension")
        expect(R.uploadName("IMG_1.HEIC", ext: "jpg", fallback: "F") == "IMG_1.HEIC", "name kept")
        expect(R.uploadName("", ext: "heic", fallback: "F") == "F.heic", "nameless")
        expect(R.uploadName("scan", ext: "png", fallback: "F") == "scan.png", "extension added")
        expect(R.uploadName(".jpg", ext: "jpg", fallback: "F") == "F.jpg", "dot file")

        // the stored form survives a round trip
        let i = issue(.icloud, 2, ago: 5)
        expect((try? JSONDecoder().decode([BackupIssue].self, from: JSONEncoder().encode([i]))) == [i], "codable")

        // the hidden list's file in Drime
        typealias H = HiddenListFile
        expect(H.matches("drime-photos-hidden.json") && H.matches(".drime-photos-hidden.json"), "both names")
        expect(H.matches("drime-photos-hidden (1).json") && !H.matches("drime-photos-hidden ().json") && !H.matches("drime-photos-hidden (a).json"), "numbered, beside a damaged one")
        expect(!H.matches("drime-photos-hidden.jpg") && !H.matches("drime-photos-hidden-backup.json") && !H.matches("a.json"), "other files")
        expect(H.newest([]) == nil, "no list")
        expect(H.newest([(id: 5, modified: 200), (id: 9, modified: 100)]) == 5, "newest by date")
        expect(H.newest([(id: 5, modified: nil), (id: 9, modified: nil)]) == 9, "newest by entry")

        // the order while the time may end at any moment: (id, length)
        let mixed: [(String, Double)] = [("long", 900), ("p1", 0), ("short", 12), ("p2", 0), ("mid", 45), ("short2", 12)]
        expect(BackupRules.forShortTime(mixed, hurried: false) { $0.1 }.map(\.0) == ["p1", "p2", "short", "short2", "mid", "long"], "photos first, long videos last")
        expect(BackupRules.forShortTime(mixed, hurried: true) { $0.1 }.map(\.0) == ["p1", "p2", "short", "short2", "mid"], "half a minute: no long video")
        expect(BackupRules.forShortTime([("v", 900)], hurried: false) { $0.1 }.count == 1, "nothing is forgotten")

        // the longer time, with its Live Activity
        func long(_ uploading: Bool, _ waiting: Int?, left: Int = 1, listing: Bool = false) -> Bool {
            BackupRules.deservesLongTime(uploading: uploading, left: left, waiting: waiting, listing: listing, enough: 10)
        }
        expect(!long(false, 0) && !long(false, 9), "a look for new photos needs none")
        expect(long(false, 10) && long(false, nil), "a large backup and the first one go on")
        expect(long(true, 1) && long(true, 0), "uploads go on")
        expect(!long(true, 0, left: 0), "not for the moment after the last one")
        expect(long(false, 1, listing: true) && !long(false, 0, listing: true), "a full listing goes on when a photo waits")

        // what the Lock Screen says at the end
        func end(_ waiting: Int?, sending: Int = 0, failed: Bool = false, backup: Bool = true) -> BackupRules.Ending {
            BackupRules.ending(backup: backup, failed: failed, waiting: waiting, sending: sending)
        }
        expect(end(0) == .done && end(nil) == .done, "everything is in Drime: done")
        expect(end(3) == .paused, "Wi-Fi or the charger went away with items left: paused, not done")
        expect(end(3, sending: 3) == .done && end(4, sending: 3) == .paused, "what iOS sends by itself is not waiting for the app")
        expect(end(3, failed: true) == .stopped && end(0, failed: true) == .stopped, "a backup that failed is never done")
        expect(end(3, failed: true, backup: false) == .done, "hiding is done, whatever the backup does")

        // compressed copies: the order they are added in
        let made: [(String, Date?)] = [("c", now), ("b", now.addingTimeInterval(-60)), ("a", now), ("d", nil), ("e", now.addingTimeInterval(-3600))]
        expect(BackupRules.oldestFirst(made, date: \.1, id: \.0).map(\.0) == ["d", "e", "b", "a", "c"], "copies oldest first, the same order every time")

        scope()

        // what goes out next: in order, a video only when no other is on its way
        var out = Outbox(["v1", "p1", "v2", "p2", "v3"]) { $0.hasPrefix("v") }
        expect(out.next(videoToo: true) == "v1" && out.next(videoToo: false) == "p1" && out.next(videoToo: false) == "p2", "photos pass a waiting video")
        expect(out.next(videoToo: false) == nil && out.next(videoToo: true) == "v2" && out.next(videoToo: true) == "v3" && out.next(videoToo: true) == nil, "then the videos")
        var inOrder = Outbox(["p1", "v1", "p2"]) { $0.hasPrefix("v") }
        expect([true, true, true].map { inOrder.next(videoToo: $0) } == ["p1", "v1", "p2"], "otherwise in order")

        // large previews
        typealias P = PreviewPolicy
        func e(_ id: String, _ p: P.Place, days: Double, _ size: Int = 10) -> P.Entry {
            P.Entry(id: id, place: p, used: now.addingTimeInterval(-days * 86400), size: size)
        }
        func gone(_ list: [P.Entry], _ present: Set<String>, limit: Int? = nil, keep: Bool = false) -> [String] {
            P.removable(list, present: present, limit: limit, keepAll: keep, now: now)
        }
        expect(gone([e("a", .onIPhone("L1"), days: 3)], ["L1"]) == ["a"], "on the iPhone: leftover")
        expect(gone([e("a", .onIPhone("L1"), days: 3)], []) == [], "not proven in Photos: kept")
        expect(gone([e("a", .onIPhone("L1"), days: 0.5)], ["L1"]) == [], "fresh: kept")
        expect(gone([e("a", .copyInPhotos("C1"), days: 3)], ["C1"], keep: true) == ["a"], "copy in Photos: leftover")
        expect(gone([e("a", .copyInPhotos("C1"), days: 3)], ["L1"]) == [], "copy missing: kept")
        expect(gone([e("a", .onlyHere, days: 999, 1000)], [], limit: 0) == [], "only offline picture: always kept")
        let cloud = [e("old", .inDrime, days: 9, 40), e("new", .inDrime, days: 1, 40), e("mid", .inDrime, days: 5, 40)]
        expect(gone(cloud, []) == [], "no limit")
        expect(gone(cloud, [], limit: 120) == [], "at the limit")
        expect(gone(cloud, [], limit: 100) == ["old"], "oldest first")
        expect(gone(cloud, [], limit: 0) == ["old", "mid", "new"], "none")
        expect(gone(cloud, [], limit: 0, keep: true) == [], "keep offline")
        expect(gone(cloud + [e("x", .onlyHere, days: 99, 500)], [], limit: 120) == [], "protected bytes don't count")
        expect(gone([e("u", .unknown, days: 31)], [], keep: true) == ["u"], "orphan after a month")
        expect(gone([e("u", .unknown, days: 29)], [], keep: true) == [], "orphan kept for a while")
        expect(P.startLimit(cached: 0) == 2 && P.startLimit(cached: 3 << 30) == 10 && P.startLimit(cached: 40 << 30) == 0, "first limit")

        print(failures == 0 ? "backup rules OK" : "\(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
