// What one Fotos app hands to another (App/Backup/MoveBox.swift).
// swiftc -parse-as-library App/Backup/MoveBox.swift scripts/check-move.swift -o /tmp/check-move && /tmp/check-move
import Foundation
import SQLite3

@main enum CheckMove {
    static func main() throws {
        func check(_ ok: Bool, _ what: String) { if !ok { print("FAILED: \(what)"); exit(1) } }
        func fails(_ p: MoveBox.Problem, _ what: String, _ work: () throws -> Void) {
            do { try work(); check(false, what) } catch { check(error as? MoveBox.Problem == p, "\(what): \(error)") }
        }
        let fm = FileManager.default, top = fm.temporaryDirectory.appendingPathComponent("check-move-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: top) }
        func write(_ d: Data, _ path: String) throws {
            let u = top.appendingPathComponent(path)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try d.write(to: u)
        }
        func read(_ path: String) -> Data? { try? Data(contentsOf: top.appendingPathComponent(path)) }

        // the old app, with a database that is open and has not written everything into its file yet
        let big = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try write(big, "old/Drime/video-copies/ü.mov"); try write(Data(), "old/Drime/empty.json"); try write(Data([1]), "old/offline/preview/ab/ab_1")
        try write(Data([2]), "old/offline/thumbnail/ab/ab_1"); try write(Data([3]), "old/diagnose/x.json"); try write(Data([4]), "old/launch.plist")
        try write(Data([5]), "old/later/new.json"); try write(Data([6]), "inbox/share-inbox/a.data")
        let seen = Date(timeIntervalSince1970: 1_700_000_000)
        try fm.setAttributes([.modificationDate: seen], ofItemAtPath: top.appendingPathComponent("old/offline/preview/ab/ab_1").path)
        var db: OpaquePointer?
        check(sqlite3_open(top.appendingPathComponent("old/Drime/library.sqlite").path, &db) == SQLITE_OK, "a database")
        sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE backup (id TEXT); INSERT INTO backup VALUES ('a'), ('b');", nil, nil, nil)

        let old = top.appendingPathComponent("old")
        let all = MoveBox.files(in: old, as: MoveBox.support, only: MoveBox.goes) + MoveBox.files(in: top.appendingPathComponent("inbox"), as: MoveBox.shared)
        check(Set(all.map(\.name)) == ["support/Drime/video-copies/ü.mov", "support/Drime/empty.json", "support/Drime/library.sqlite", "support/offline/preview/ab/ab_1",
                                      "support/offline/thumbnail/ab/ab_1", "support/later/new.json", "shared/share-inbox/a.data"], "what goes along: \(all.map(\.name))")
        check(!MoveBox.files(in: old, as: MoveBox.support, only: MoveBox.goes, skip: ["offline/preview"]).contains { $0.name.contains("preview") }, "large previews can stay behind")
        let info = MoveBox.Info(build: 12, app: "old", saved: 5, photos: ["p1"]), settings = Data("settings".utf8), box = top.appendingPathComponent("box")
        try MoveBox.pack(info, settings: settings, files: all, to: box, temporary: top)

        // the new one: nothing is touched before it is put in place
        let staged = top.appendingPathComponent("new/move-in"), new = top.appendingPathComponent("new")
        try write(Data([9]), "new/Drime/library.sqlite"); try write(Data([9]), "new/Drime/library.sqlite-wal"); try write(Data([8]), "new/leistung.log")
        var asked: Data?
        let got = try MoveBox.unpack(box, into: staged, build: 12, check: { asked = $1 })
        check(got == info && asked == settings && MoveBox.isReady(staged) && read("new/Drime/library.sqlite") == Data([9]), "laid out, nothing replaced yet")
        // ended in the middle: a part has moved already
        try fm.createDirectory(at: new.appendingPathComponent("later"), withIntermediateDirectories: true)
        try fm.removeItem(at: new.appendingPathComponent("later")); try fm.moveItem(at: staged.appendingPathComponent("support/later"), to: new.appendingPathComponent("later"))
        try MoveBox.place(staged, support: new, shared: top.appendingPathComponent("group"))
        try MoveBox.place(staged, support: new, shared: top.appendingPathComponent("group"))
        MoveBox.clear(staged)
        check(read("new/Drime/video-copies/ü.mov") == big && read("new/Drime/empty.json") == Data() && read("new/later/new.json") == Data([5]) && read("group/share-inbox/a.data") == Data([6]), "every byte")
        check(read("new/Drime/library.sqlite-wal") == nil && read("new/leistung.log") == Data([8]) && !fm.fileExists(atPath: staged.path), "nothing left of what was replaced")
        let when = try fm.attributesOfItem(atPath: new.appendingPathComponent("offline/preview/ab/ab_1").path)[.modificationDate] as? Date
        check(when == seen, "when a preview was last looked at")
        var copy: OpaquePointer?, st: OpaquePointer?
        sqlite3_open(new.appendingPathComponent("Drime/library.sqlite").path, &copy)
        sqlite3_prepare_v2(copy, "SELECT count(*) FROM backup", -1, &st, nil)
        check(sqlite3_step(st) == SQLITE_ROW && sqlite3_column_int(st, 0) == 2, "the database, with what was not in its file yet")
        sqlite3_finalize(st); sqlite3_close(copy); sqlite3_close(db)

        // ended by iOS while it was read, or between setting the old aside and putting the new in its place
        for n in ["new/.move-in.unpack-1/support/a", "new/.move-in.old-1/ready", "new/.other/keep"] { try write(Data([1]), n) }
        MoveBox.sweep(beside: staged)
        check(read("new/.move-in.unpack-1/support/a") == nil && read("new/.move-in.old-1/ready") == nil && read("new/.other/keep") != nil, "leftovers of an import go")
        try MoveBox.unpack(box, into: staged, build: 12)
        try fm.moveItem(at: new.appendingPathComponent("Drime"), to: new.appendingPathComponent(".Drime.move-old-1"))
        MoveBox.sweep(beside: staged)
        check(fm.fileExists(atPath: new.appendingPathComponent(".Drime.move-old-1").path), "set aside: kept until everything is in its place")
        try MoveBox.place(staged, support: new, shared: top.appendingPathComponent("group"))
        check(read("new/Drime/video-copies/ü.mov") == big && !fm.fileExists(atPath: new.appendingPathComponent(".Drime.move-old-1").path), "then it goes")
        MoveBox.clear(staged)

        // broken, cut off, foreign or newer: refused, and nothing is left lying around
        let whole = try Data(contentsOf: box), bad = top.appendingPathComponent("bad")
        func refused(_ d: Data, _ p: MoveBox.Problem, _ what: String, build: Int = 12) throws {
            try d.write(to: bad)
            fails(p, what) { try MoveBox.unpack(bad, into: staged, build: build) }
            check(!fm.fileExists(atPath: staged.path), "\(what): cleaned up")
        }
        var flipped = whole; flipped[whole.count / 2] ^= 1
        try refused(flipped, .damaged, "one bit"); try refused(whole.dropLast(1), .damaged, "cut off"); try refused(whole.prefix(1_000), .damaged, "only the beginning")
        try refused(whole + Data([0]), .damaged, "something behind it")
        try refused(Data("something else entirely".utf8), .notOurs, "another file"); try refused(Data(), .notOurs, "an empty file")
        try refused(whole, .newer, "from a newer app", build: 11)
        for n in ["support/../x", "support", "support//x", "/etc/x", "other/x", "support/Drime/../../x", "shared/zugang.json", "support/move-in/x", ""] { check(!MoveBox.safe(n), "not a place: \(n)") }

        // sign-ins and what belongs to one app only stay behind, everything else goes, also what is new later
        for k in ["agents.link", "agents.setup", "devices.inKeychain", "spotlight.account", "move.away", "log.front", "NSWindow", "AppleLanguages", "backup.continueWorks", "drime.reconnect.told", "gallery.history"] { check(!MoveBox.settingGoes(k), "stays: \(k)") }
        for k in ["devices.id", "drime.account", "backup.consented", "backup.enabled", "pinned", "people.allowed", "whatsnew.seen", "something.new"] { check(MoveBox.settingGoes(k), "goes: \(k)") }
        print("move: ok")
    }
}
