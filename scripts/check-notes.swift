import Foundation

// swiftc -parse-as-library Shared/FileNames.swift App/Drime/DeviceList.swift App/Drime/BackupLocation.swift App/Drime/LibraryNotes.swift scripts/check-notes.swift -o /tmp/check-notes && /tmp/check-notes

nonisolated(unsafe) var failed = 0
func expect(_ ok: Bool, _ what: String) { if !ok { failed += 1; print("FAILED: \(what)") } }

@main struct Check {
    static func notes(_ s: String) -> LibraryNotes { LibraryNotes.read(Data(s.utf8)) ?? { print("FAILED: read \(s)"); exit(1) }() }
    static func json(_ n: LibraryNotes) throws -> [String: Any] { try JSONSerialization.jsonObject(with: n.data()) as! [String: Any] }

    static func main() throws {
        let a = notes("""
        {"version": 1, "later": {"x": [1, 2.5, null, true]}, "stacks": {"s": {"photos": {"5": [true, 1]}}},
         "photos": {"5": {"hash": "AA", "favorite": [true, 10.5], "description": ["Lake", 11], "place": [[1.5, 2], 3], "rating": [4, 9], "editedFile": [{"e": 9, "s": "b", "k": "c"}, 2]}},
         "albums": {"one": {"name": ["Trip", 1], "created": [1700000000000, 1], "order": ["asc", 2], "cover": [6, 2], "excluded": [true, 2],
                            "photos": {"5": [true, 1], "6": [true, 1], "7": [false, 2]}},
                    "two": {"name": ["Gone", 1], "deleted": [true, 5], "photos": {"5": [true, 1]}}}}
        """)
        // the file: everything stays
        expect(LibraryNotes.read(try a.data()) == a, "the same after writing")
        let raw = try json(a)
        expect(raw["later"] != nil && raw["stacks"] != nil && raw["version"] as? Int == 1, "unknown parts stay")
        for bad in ["", "[]", "x", "{\"photos\": 1}", "{\"version\":1,\"pho"] { expect(LibraryNotes.read(Data(bad.utf8)) == nil, "no notes: \(bad)") }
        expect(notes("{}").isEmpty && !a.isEmpty && notes("{}").writable && !notes("{\"version\": 2}").writable, "empty, and a later version")
        expect(LibraryNotes.matches("fotos-android.json") && LibraryNotes.matches("fotos-android (2).json") && !LibraryNotes.matches("fotos-android-old.json"), "names")

        // albums
        let l = a.albums
        expect(l.count == 1 && l[0].name == "Trip" && l[0].photos == [5, 6] && !l[0].newestFirst && l[0].cover == 6 && l[0].excluded, "an album, without the deleted one")
        expect(l.first?.created == Date(timeIntervalSince1970: 1_700_000_000), "made when")
        var b = a
        b.set(album: "one", [6], inside: false, now: 0); b.set(album: "one", [8], inside: true, now: 50); b.set(album: "one", "name", .string("Journey"), now: 0)
        b.set(album: "none", "name", .string("x"), now: 1)
        expect(b.albums.count == 1 && b.albums[0].photos == [5, 8] && b.albums[0].name == "Journey", "changed, also with a slow clock")

        // combining: leaf by leaf, in any order
        var c = a
        c.set(album: "one", [7], inside: true, now: 40); c.set(album: "one", "deleted", .bool(true), now: 60)
        var x = b, y = c
        expect(x.add(c) && y.add(b) && x == y, "the same from both sides")
        expect(x.albums.isEmpty && !x.add(b) && !x.add(c), "deleted there; nothing new the second time")
        var same1 = notes("{\"photos\": {\"1\": {\"favorite\": [true, 5]}}}"), same2 = notes("{\"photos\": {\"1\": {\"favorite\": [false, 5]}}}")
        let before = same1
        same1.add(same2); same2.add(before)
        expect(same1 == same2 && same1.said("favorite", .init(main: 1), [:])?.value == .bool(true), "at the same time: one answer")

        // photos
        let same = a.byContent()
        expect(a.said("favorite", .init(main: 5), same)?.value == .bool(true), "its own file")
        expect(a.said("description", .init(main: 77, sha: "aa"), same)?.value == .string("Lake"), "another file of the same content")
        expect(a.said("description", .init(main: 77, all: [5]), same)?.value == .string("Lake"), "another form of it")
        expect(a.said("description", .init(main: 77), same) == nil, "nothing about others")
        var d = a
        d.say("favorite", .bool(false), .init(main: 77, sha: "aa"), same, now: 1)
        let now = d.byContent()
        expect(d.said("favorite", .init(main: 77), now)?.value == .bool(false) && d.said("favorite", .init(main: 5), now)?.value == .bool(false), "said about both files")
        expect(d.said("description", .init(main: 77), now)?.value == .string("Lake") && d.said("rating", .init(main: 77), now) != nil, "what was said before came along")
        expect(d.said("favorite", .init(main: 77), now)!.at > 10.5, "later than before")
        d.say("description", .null, .init(main: 5), now, now: 100)
        expect(LibraryNotes.read(try d.data())?.said("description", .init(main: 5), [:])?.value == .null, "a caption taken away")
        d.say("favorite", .bool(true), .init(main: 9, all: [10], sha: "cc"), now, now: 100)
        expect(d.said("favorite", .init(main: 9), [:])?.value == .bool(true) && d.content(9) == "cc" && d.said("favorite", .init(main: 10), [:]) == nil, "a new one, under its original")

        // agreeing
        typealias W = PhotoWords
        func fav(_ h: Bool, _ t: Bool, _ b: Bool) -> Bool { W.agree(here: W(favorite: h), there: W(favorite: t), base: W(favorite: b)).favorite }
        expect(fav(true, false, false) && fav(false, true, false), "never met: a favorite on one side is one on both")
        expect(!fav(false, true, true) && !fav(true, false, true) && !fav(false, false, true) && fav(true, true, false), "taken away on either side")
        func cap(_ h: String?, _ t: String?, _ b: String?) -> String? { W.agree(here: W(caption: h), there: W(caption: t), base: W(caption: b)).caption }
        expect(cap("a", nil, nil) == "a" && cap(nil, "a", nil) == "a" && cap("a", "a", nil) == "a", "one side has a caption")
        expect(cap("b", "a", "a") == "b" && cap("a", "b", "a") == "b" && cap(nil, "a", "a") == nil && cap("a", "", "a") == nil, "changed on one side")
        expect(cap("a", "b", nil) == "a\nb" && cap("a", "a\nb", nil) == "a\nb" && cap("a\nb", "b", nil) == "a\nb", "changed on both: nothing is lost, nor said twice")
        expect(cap("b", nil, "a") == "b" && cap(nil, "b", "a") == "b", "taken away here, changed there")

        // albums of Apple's Photos
        var p = a
        p.make(album: "p", name: "Berlin", created: Date(timeIntervalSince1970: 5), now: 7); p.make(album: "one", name: "x", created: Date(), now: 99)
        let made = p.albums.first { $0.id == "p" }
        expect(made?.apple == true && made?.name == "Berlin" && made?.created == Date(timeIntervalSince1970: 5) && p.albums.contains { $0.name == "Trip" && !$0.apple }, "a new entry, never over another")
        expect(p.isDeleted(album: "p") == false && p.isDeleted(album: "two") == true && p.isDeleted(album: "q") == nil, "deleted or never there")
        func moves(_ h: Set<String>, _ t: Set<String>, _ b: Set<String>, _ k: Set<String> = ["1", "2", "3"]) -> AlbumLink.Moves { AlbumLink.moves(here: h, there: t, base: b, known: k) }
        expect(moves(["1", "2"], ["2", "3"], []) == .init(tellAdded: ["1"], add: ["3"]), "never met: both have all")
        expect(moves(["1"], ["1", "2"], ["1", "2"]) == .init(tellRemoved: ["2"]) && moves(["1", "2"], ["1"], ["1", "2"]) == .init(remove: ["2"]), "taken out on either side")
        expect(!moves([], ["1", "9"], ["1", "9"], ["2"]).tells, "gone from Photos or hidden: not taken out")
        expect(AlbumLink.deleted(["a", "b"], there: ["b", "c"]) == ["a"] && AlbumLink.deleted(["a", "b"], there: ["c"]).isEmpty && AlbumLink.deleted([], there: ["c"]).isEmpty, "one deleted; another library")

        // many
        var big = LibraryNotes(); let start = Date()
        for i in 0..<5_000 { big.say("favorite", .bool(true), .init(main: Int64(i), sha: "\(i)"), [:], now: 1.5) }
        let round = LibraryNotes.read(try big.data())
        expect(round == big && Date().timeIntervalSince(start) < 20, "5,000 favorites in \(Date().timeIntervalSince(start)) s")
        print(failed == 0 ? "notes: all fine" : "notes: \(failed) failed"); exit(failed == 0 ? 0 : 1)
    }
}
