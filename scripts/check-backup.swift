// Checks the backup and preview decisions without a simulator:
//   swiftc App/Backup/BackupRules.swift App/Core/PreviewPolicy.swift scripts/check-backup.swift -o /tmp/check-backup && /tmp/check-backup
import Foundation

@main struct Check {
    static var failures = 0
    static func expect(_ ok: Bool, _ what: String, line: Int = #line) {
        if !ok { failures += 1; print("FAILED line \(line): \(what)") }
    }

    static func main() {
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
        expect(R.afterChange(hasOriginal: true, hasRendition: false) == .noteOnly, "favorite only")
        expect(R.afterChange(hasOriginal: true, hasRendition: true) == .upload, "edit")
        expect(R.afterChange(hasOriginal: false, hasRendition: false) == .upload, "unreadable: not settled")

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
        expect(!H.matches("drime-photos-hidden.jpg") && !H.matches("drime-photos-hidden-backup.json") && !H.matches("a.json"), "other files")
        expect(H.newest([]) == nil, "no list")
        expect(H.newest([(id: 5, modified: 200), (id: 9, modified: 100)]) == 5, "newest by date")
        expect(H.newest([(id: 5, modified: nil), (id: 9, modified: nil)]) == 9, "newest by entry")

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
