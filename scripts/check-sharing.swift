import Foundation

// Compile alongside App/Sharing/SharedManifest.swift. Runs without a simulator, a network or an account.
@main
enum CheckSharing {
    static func main() {
        typealias Item = SharedManifest.Item
        func file(_ id: Int64, _ name: String, _ type: String, taken: Double? = nil) -> SharedFile {
            SharedFile(id: id, hash: "h\(id)", name: name, type: type, mime: nil, size: 1,
                       captured: taken.map { Date(timeIntervalSince1970: $0) }, modified: nil, created: nil, thumbnail: nil)
        }

        // Several people write at once: each has a file of their own, and any reading order gives the same album.
        let a = SharedManifest(writer: 1, writerName: "A", items: [Item(entry: 10, added: 5, taken: 100), Item(entry: 11, added: 6, taken: 90)])
        let b = SharedManifest(writer: 2, writerName: "B", items: [Item(entry: 10, added: 4, ratio: 1.5), Item(entry: 12, added: 7, taken: 95)])
        let c = SharedManifest(writer: 3, writerName: nil, items: [Item(entry: 10, taken: 777, ratio: 9), Item(entry: 13)])
        let all = SharedMerge.merge([a, b, c])
        for order in [[a, c, b], [b, a, c], [b, c, a], [c, a, b], [c, b, a], [a, b, c, a, b]] {
            precondition(SharedMerge.merge(order) == all)
        }
        precondition(all.count == 4 && all[10]?.writer == 2 && all[10]?.item.taken == 100 && all[10]?.item.ratio == 1.5)
        precondition(SharedMerge.merge([]).isEmpty)

        // Rewriting the own file: old notes kept, new ones added, what left the folder dropped, others untouched.
        let next = a.updated(adding: [Item(entry: 20, added: 9)], present: [10, 12])
        precondition(next.items.map(\.entry) == [10, 20] && next.writer == 1)
        precondition(next.updated(adding: [], present: [10, 20]) == next)

        // Odd, hostile and future files
        let odd = Data(#"{"version":7,"writer":4,"writerName":"X\u202e\nY","new":[1],"items":[{"entry":1,"taken":1e300,"ratio":-3,"durationMs":-1,"live":1,"offset":999999},{"entry":"no"},5,null,{"entry":-2},{"entry":3,"ratio":0.75,"extra":{}}]}"#.utf8)
        let m = SharedManifest.read(odd)!
        precondition(m.version == 7 && m.writerName == "X Y" && m.items.map(\.entry) == [1, 3])
        precondition(m.items[0] == Item(entry: 1) && m.items[1].ratio == 0.75)
        for bad in ["", "[]", "nonsense", "{\"items\":"] { precondition(SharedManifest.read(Data(bad.utf8)) == nil) }
        precondition(SharedManifest.read(Data("{}".utf8))?.items.isEmpty == true)
        precondition(SharedManifest.read(Data(count: Int(SharedManifest.maxBytes) + 1)) == nil)
        let round = try! JSONDecoder().decode(SharedManifest.self, from: JSONEncoder().encode(next))
        precondition(round == next)
        precondition(SharedManifest.isManifest("drime-photos-album-12 (1).json", of: 12))
        precondition(!SharedManifest.isManifest("drime-photos-album-123.json", of: 12))
        precondition(!SharedManifest.isManifest("notes.json") && SharedManifest.isManifest(SharedManifest.fileName(writer: 5), of: 5))

        // The folder is the truth: notes about files that are not in it show nothing; no notes at all works too.
        let files = [file(1, "IMG_1.HEIC", "image", taken: 50), file(2, "IMG_1.MOV", "video", taken: 50), file(3, "b.mp4", "video", taken: 40),
                     file(4, "notes.txt", "text"), file(5, "IMG_9 (copy).HEIC", "file", taken: 30), file(6, "clip.mov", "video", taken: 20)]
        let plain = SharedRow.build(files, notes: [:])
        precondition(plain.map(\.file.id) == [6, 5, 3, 1] && plain.last?.liveID == 2)
        let notes = SharedMerge.merge([SharedManifest(writer: 1, writerName: nil, items: [
            Item(entry: 5, added: 1, taken: 10, offset: 3600, live: 6), Item(entry: 1, added: 1, live: 3), Item(entry: 99, added: 1, live: 2),
            Item(entry: 3, durationMs: 1500)])])
        let noted = SharedRow.build(files, notes: notes)
        precondition(noted.map(\.file.id) == [5, 1, 2] && noted[0].liveID == 6 && noted[1].liveID == 3 && noted[0].offset == 3600)
        // a video cannot be claimed as motion by two photos
        let greedy = SharedMerge.merge([SharedManifest(writer: 1, writerName: nil, items: [Item(entry: 1, live: 2), Item(entry: 5, live: 2)])])
        precondition(SharedRow.build(files, notes: greedy).filter { $0.liveID == 2 }.count == 1)
        var evil = file(7, "x.jpg", "image"); evil.hash = "../up"
        precondition(SharedRow.build([evil], notes: [:]).isEmpty)

        // Names and addresses
        precondition(SharedText.title("  a\n\tb\u{202E}c \u{0}", fallback: "x") == "a b c")
        precondition(SharedText.title("\u{200F}\n", fallback: "x") == "x")
        precondition(SharedText.title(String(repeating: "é", count: 5000), fallback: "x").count <= 80)
        precondition(SharedText.title("Family 👨‍👩‍👧", fallback: "x") == "Family 👨‍👩‍👧")
        precondition(SharedText.folderName("../a/b\\c", fallback: "x") == "-a-b-c" && SharedText.folderName(" .. ", fallback: "x") == "x")
        for (raw, clean) in [("IMG_1 (copy).HEIC", "IMG_1.HEIC"), ("IMG_1 (copy 2) (1).HEIC", "IMG_1.HEIC"), ("a (copy) (copy).mov", "a.mov"),
                             ("a (2).jpg", "a (2).jpg"), ("IMG_1", "IMG_1"), (" (copy).jpg", "(copy).jpg")] {
            precondition(SharedText.fileName(raw) == clean, "\(raw) → \(SharedText.fileName(raw))")
        }
        for ok in ["a@b.example", " First.Last+x@Mail.Example \n"] { precondition(SharedText.email(ok) != nil) }
        precondition(SharedText.email("Ab@MAIL.Example") == "Ab@mail.example")
        for bad in ["", "a", "a@b", "@b.example", "a@", "a@b..example", "a b@c.example", "a@b.example,c@d.example", "a@b@c.example",
                    "<a@b.example>", "a@-b.example", "ä@b.example", String(repeating: "a", count: 250) + "@b.example"] {
            precondition(SharedText.email(bad) == nil, bad)
        }

        // What may be trashed, and which copies count
        precondition(SharedSafety.removable([1, 2, 3, 4], inFolder: [2, 3, 4], backup: [3]) == [2, 4])
        precondition(SharedSafety.check(sources: [1], copies: [(id: 9, parent: 5)], folder: 5) == .ok([9]))
        precondition(SharedSafety.check(sources: [1], copies: [(id: 9, parent: 6)], folder: 5) == .elsewhere([9]))
        precondition(SharedSafety.check(sources: [1, 2], copies: [(id: 9, parent: 5)], folder: 5) == .elsewhere([9]))
        precondition(SharedSafety.check(sources: [1], copies: [(id: 1, parent: 5)], folder: 5) == .none)
        print("Passed shared album merge, untrusted input, naming and removal checks")
    }
}
