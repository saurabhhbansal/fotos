import Foundation

// swiftc -parse-as-library Shared/FileNames.swift App/Drime/BackupLocation.swift App/Drime/DeviceList.swift App/Cloud/{SharedLibrary,DeletionLog,CloudStore,CloudPlan,CopyRules,LibraryMatch}.swift scripts/check-clouds.swift -o /tmp/check-clouds && /tmp/check-clouds

nonisolated(unsafe) var failed = 0
func expect(_ ok: Bool, _ what: String) { if !ok { failed += 1; print("FAILED: \(what)") } }

/// A stand-in for a cloud: text IDs, names that clash, with or without a trash, and it can fail. A file's content is its SHA-256.
actor FakeCloud: CloudStore {
    nonisolated let hasTrash: Bool
    private var live: [String: (path: String, content: String)] = [:]
    private var bin: [String: (path: String, content: String, at: Double)] = [:]
    private var next = 0
    var outage: CloudError?
    var spoil = false               // stores something else than it was sent
    var takenMeanwhile: String?     // another device creates this path just before ours
    var now = 1_000_000.0

    init(trash: Bool) { hasTrash = trash }
    func set(outage e: CloudError?) { outage = e }
    func set(spoil s: Bool) { spoil = s }
    func set(takenMeanwhile p: String?) { takenMeanwhile = p }
    func set(now t: Double) { now = t }
    var paths: [String] { live.values.map(\.path).sorted() }
    var count: Int { live.count + bin.count }

    private func up() throws { if let outage { throw outage } }
    private func newID() -> String { next += 1; return "f-\(next)/x" }
    private func entry(_ id: String, _ path: String) -> CloudFile { CloudFile(id: id, path: path, size: 1) }
    private func id(at path: String) -> String? { live.first { $0.value.path == path }?.key }
    @discardableResult
    func add(_ path: String, _ content: String) -> CloudFile {
        let id = newID(); live[id] = (path, content)
        return entry(id, path)
    }

    func files() throws -> [CloudFile] { try up(); return live.map { entry($0.key, $0.value.path) }.sorted { $0.path < $1.path } }
    func file(at path: String) throws -> CloudFile? { try up(); return id(at: path).map { entry($0, path) } }
    func create(_ source: URL, at path: String) throws -> CloudFile {
        try up()
        if takenMeanwhile == path { takenMeanwhile = nil; add(path, "theirs") }
        if id(at: path) != nil { throw CloudError.nameTaken }
        let content = try String(contentsOf: source, encoding: .utf8)
        return add(path, spoil ? "broken" : content)
    }
    func sha256(of file: CloudFile) throws -> String {
        try up()
        guard let f = live[file.id] else { throw CloudError.notFound }
        return f.content
    }
    func move(_ file: CloudFile, to path: String) throws -> CloudFile {
        try up()
        guard let f = live[file.id] else { throw CloudError.notFound }
        if id(at: path) != nil { throw CloudError.nameTaken }
        live[file.id] = (path, f.content)
        return entry(file.id, path)
    }
    func purge(_ file: CloudFile) throws { try up(); live[file.id] = nil; bin[file.id] = nil }
    func trashed() throws -> [CloudTrashed] {
        try up()
        return bin.map { CloudTrashed(file: entry($0.key, $0.value.path), path: $0.value.path, at: $0.value.at) }
    }
    func trash(_ file: CloudFile) throws {
        try up()
        guard hasTrash, let f = live.removeValue(forKey: file.id) else { throw CloudError.notFound }
        bin[file.id] = (f.path, f.content, now)
    }
    func restore(_ file: CloudFile) throws {
        try up()
        guard var f = bin.removeValue(forKey: file.id) else { throw CloudError.notFound }
        if id(at: f.path) != nil { f.path += " restored" }
        live[file.id] = (f.path, f.content)
    }
}

typealias Photo = CloudPlan.Photo

@main struct Check {
    static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("check-clouds-\(UUID().uuidString)")
    static func source(_ content: String) throws -> URL {
        let u = folder.appendingPathComponent(content)
        try Data(content.utf8).write(to: u)
        return u
    }
    /// What the planner is told about a cloud
    static func plan(_ photos: [Photo], _ cloud: FakeCloud, log: DeletionLog = DeletionLog(), held: [String: CloudPlan.Held] = [:], now: Double) async throws -> CloudPlan.Result {
        var files: [(file: CloudFile, sha256: String?)] = [], trashed: [(copy: CloudTrashed, sha256: String?)] = []
        for f in try await cloud.files() {
            let sha = try await cloud.sha256(of: f)
            if let t = CloudFiles.inOwnTrash(f) { trashed.append((t, sha)) } else { files.append((f, sha)) }
        }
        for t in try await cloud.trashed() { trashed.append((t, nil)) }
        return CloudPlan.make(photos, log: log.states, files: files, trashed: trashed, held: held, now: now)
    }

    static func main() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try library()
        deletions()
        try await files()
        try await planning()
        rules()
        matching()
        print(failed == 0 ? "clouds: all good" : "clouds: \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }

    static func library() throws {
        let text = """
        {"version": 1, "libraryId": "l", "createdAt": 10, "later": [1, 2.5], "clouds": [
          {"cloudId": "d", "kind": "drime", "addedAt": 10, "changedAt": 10},
          {"cloudId": "u", "kind": "usb", "device": "other", "changedAt": 11, "new": "x"}],
         "main": {"cloudId": "d", "changedAt": 10}}
        """
        guard var l = SharedLibrary.read(Data(text.utf8)) else { expect(false, "read"); return }
        func holds(_ l: SharedLibrary, device: String? = "me") -> Bool { l.holdsOriginals(device: device) { $0.kind == "drime" } }
        expect(l.id == "l" && l.main == "d" && l.clouds.count == 2, "read")
        expect(!holds(l), "Drime, and another phone's drive: nothing is held back")
        expect(holds(l, device: "other"), "its own drive can't be checked")
        let again = String(data: try l.data(), encoding: .utf8)!
        expect(again.contains("\"later\"") && again.contains("\"new\"") && again.contains("2.5"), "unknown fields stay")
        expect(SharedLibrary.read(try l.data()) == l, "the same after writing")

        var two = SharedLibrary(id: "later", now: 20)
        two.add(SharedLibrary.Cloud(id: "p", kind: "pCloud", now: 20))
        var one = l; one.add(two); two.add(l)
        expect(one.id == "l" && two.id == "l" && one.clouds == two.clouds && one.clouds.count == 3, "copies combined, the first library keeps its ID")
        expect(holds(one), "another device added pCloud")
        var gone = one.clouds.first { $0.id == "p" }!; gone.remove(now: 30)
        one.add(gone)
        expect(!holds(one), "a removed cloud holds nothing back")
        one.add(two)
        expect(!holds(one), "an older copy doesn't bring it back")
        one.setMain("p", now: 40); two.add(one)
        expect(two.main == "p", "the later choice of the main cloud")

        let newer = SharedLibrary.read(Data(#"{"version": 2, "clouds": []}"#.utf8))
        expect(newer.map { holds($0) } == true, "a newer version of the file")
        let odd = SharedLibrary.read(Data(#"{"version": 1, "clouds": [{"cloud": "?"}]}"#.utf8))
        expect(odd.map { holds($0) } == true && odd.map { String(data: (try? $0.data()) ?? Data(), encoding: .utf8)!.contains("\"cloud\"") } == true, "an entry nobody understands")
        l.add(SharedLibrary())
        expect(!holds(SharedLibrary()) && !holds(l), "nothing said")
        for bad in ["", "[]", "{}", "{\"clouds\": []}", "{\"version\": 1}", "x"] { expect(SharedLibrary.read(Data(bad.utf8)) == nil, "no library: \(bad)") }
        expect(SharedLibrary.matches("fotos-library.json") && SharedLibrary.matches("Fotos-Library (1).json") && !SharedLibrary.matches("fotos-library-old.json"), "names")
    }

    static func deletions() {
        var a = DeletionLog(), b = DeletionLog()
        a.add(.delete, photo: "1", at: 10); a.add(.delete, photo: "2", at: 10); a.add(.purge, photo: "3", at: 10)
        b.add(.restore, photo: "1", at: 20); b.add(.restore, photo: "2", at: 10); b.add(.delete, photo: "3", at: 10)
        var one = a; one.add(b); var two = b; two.add(a)
        expect(one.states == two.states, "in any order")
        expect(one.states["1"]?.action == .restore && one.states["2"]?.action == .restore && one.states["3"]?.action == .delete, "later wins; at once the one that loses less")
        let n = one.entries.count
        one.add(a)
        expect(one.entries.count == n, "nothing twice")
        let newer = DeletionLog.read(Data(#"{"version": 1, "entries": [{"photo": "1", "action": "delete", "at": 1}, {"photo": "1", "action": "archive", "at": 2}, 3]}"#.utf8))
        expect(newer?.states["1"]?.action == .restore && newer?.entries.count == 3, "an unknown action removes nothing and stays")
        let written = (try? one.data()).flatMap(DeletionLog.read)
        expect(written?.states == one.states && written?.entries.count == n, "the log is the same after writing")
        expect(DeletionLog.matches(DeletionLog.name(of: "abc")) && DeletionLog.matches("fotos-deletions-abc (1).json") && !DeletionLog.matches("fotos-devices.json"), "names")
    }

    static func files() async throws {
        expect(CloudFiles.numbered("a/b/IMG_1.JPG", 2) == "a/b/IMG_1 (2).JPG" && CloudFiles.numbered("x", 1) == "x (1)" && CloudFiles.numbered("a/x.jpg", 0) == "a/x.jpg", "numbered names")
        let cloud = FakeCloud(trash: false), path = "Camera uploads/iPhone/IMG_1.JPG"
        let theirs = await cloud.add(path, "old")
        let mine = try await CloudFiles.put(try source("new"), sha256: "new", at: path, in: cloud)
        expect(mine.path == "Camera uploads/iPhone/IMG_1 (1).JPG", "beside, never over")
        let kept = try await cloud.sha256(of: theirs)
        expect(kept == "old", "the other file is as it was")
        let same = try await CloudFiles.put(try source("new"), sha256: "new", at: path, in: cloud)
        expect(same.id == mine.id, "an upload whose answer got lost is not sent twice")
        let second = try await CloudFiles.put(try source("new"), sha256: "new", at: path, others: [mine.id], in: cloud)
        expect(second.id != mine.id && second.path.hasSuffix("IMG_1 (2).JPG"), "the same content as another photo")

        await cloud.set(takenMeanwhile: "Camera uploads/a.jpg")
        let raced = try await CloudFiles.put(try source("mine"), sha256: "mine", at: "Camera uploads/a.jpg", in: cloud)
        expect(raced.path == "Camera uploads/a (1).jpg", "a name taken at that moment")

        await cloud.set(spoil: true)
        let before = await cloud.count
        do { _ = try await CloudFiles.put(try source("b"), sha256: "b", at: "Camera uploads/b.jpg", in: cloud); expect(false, "spoilt upload counted") }
        catch { expect(error as? CloudError == .integrity, "spoilt upload: \(error)") }
        let after = await cloud.count
        expect(before == after, "and it is taken away again")
        await cloud.set(spoil: false)

        for e in [CloudError.offline, .signedOut, .full] {
            await cloud.set(outage: e)
            do { _ = try await CloudFiles.put(try source("c"), sha256: "c", at: "Camera uploads/c.jpg", in: cloud); expect(false, "put during \(e)") }
            catch { expect(error as? CloudError == e, "put during \(e): \(error)") }
        }
        await cloud.set(outage: nil)

        // Fotos' own trash, and the cloud's
        for trash in [false, true] {
            let c = FakeCloud(trash: trash)
            let f = await c.add("Camera uploads/p.jpg", "p")
            await c.set(now: 500)
            try await CloudFiles.trash(f, in: c, now: 500)
            let bin = trash ? try await c.trashed() : try await c.files().compactMap(CloudFiles.inOwnTrash)
            expect(bin.count == 1 && bin[0].path == "Camera uploads/p.jpg" && bin[0].at == 500, "in the trash (own: \(!trash))")
            guard let t = bin.first else { continue }
            expect(!CloudFiles.expired(t, now: 500 + 29 * 86_400) && CloudFiles.expired(t, now: 500 + 30 * 86_400), "30 days")
            await c.add("Camera uploads/p.jpg", "newer")
            try await CloudFiles.restore(t, in: c)
            let all = await c.paths
            expect(all.count == 2, "restored beside what took its name: \(all)")
        }
    }

    static func planning() async throws {
        let p = Photo(id: "1", sha256: "a", path: "Camera uploads/iPhone/1.jpg"), q = Photo(id: "2", sha256: "a", path: "Camera uploads/iPhone/2.jpg")
        let now = 10_000_000.0
        for trash in [false, true] {
            let cloud = FakeCloud(trash: trash)
            var r = try await plan([p], cloud, now: now)
            expect(r.actions == [.copy(photo: "1")], "new there")
            let f = await cloud.add(p.path, "a")
            r = try await plan([p, q], cloud, now: now)
            expect(r.actions == [.copy(photo: "2")], "one file is one photo: the same content can be two")
            let held = ["1": CloudPlan.Held(path: p.path, at: 100)]

            var log = DeletionLog(); log.add(.delete, photo: "1", at: 200)
            r = try await plan([p], cloud, log: log, held: held, now: now)
            expect(r.actions == [.trash(photo: "1", f)], "deleted in Fotos")
            await cloud.set(now: now)
            try await CloudFiles.trash(f, in: cloud, now: now)
            r = try await plan([p], cloud, log: log, held: held, now: now + 86_400)
            expect(r.actions.isEmpty, "in the trash")
            r = try await plan([p], cloud, log: log, held: held, now: now + 31 * 86_400)
            expect(r.actions.count == 1 && { if case .purge = r.actions.first { true } else { false } }(), "30 days later")

            log.add(.restore, photo: "1", at: 300)
            r = try await plan([p], cloud, log: log, held: held, now: now)
            expect({ if case .restore = r.actions.first { true } else { false } }(), "restored in Fotos (own trash: \(!trash))")

            // deleted outside Fotos: kept elsewhere, the owner decides
            r = try await plan([p], cloud, held: held, now: now)
            expect(r.actions == [.disappeared(photo: "1")], "gone into the trash without Fotos")
            let seen = try await plan([p], cloud, now: now)
            expect(seen.actions == [.disappeared(photo: "1")], "also for a device that never saw it there")
        }
        let cloud = FakeCloud(trash: true)
        var r = try await plan([p], cloud, held: ["1": .init(path: p.path, at: 100)], now: now)
        expect(r.actions == [.disappeared(photo: "1")], "gone without a trace")
        var log = DeletionLog(); log.add(.delete, photo: "1", at: 200)
        r = try await plan([p], cloud, log: log, now: now)
        expect(r.actions.isEmpty, "a deleted photo isn't copied to a cloud added later")
        log.add(.restore, photo: "1", at: 300)
        r = try await plan([p], cloud, log: log, held: ["1": .init(path: p.path, at: 100)], now: now)
        expect(r.actions == [.copy(photo: "1")], "restored and no longer in this cloud's trash: sent again")

        // moved on the cloud: found by its content
        await cloud.add("Camera uploads/elsewhere.jpg", "a")
        r = try await plan([p], cloud, held: ["1": .init(path: p.path, at: 100)], now: now)
        expect(r.actions.isEmpty, "moved, not gone")

        let many = (0..<100).map { Photo(id: "\($0)", sha256: "s\($0)", path: "Camera uploads/\($0).jpg") }
        let held = Dictionary(uniqueKeysWithValues: many.map { ($0.id, CloudPlan.Held(path: $0.path, at: 1)) })
        let empty = FakeCloud(trash: true)
        r = try await plan(many, empty, held: held, now: now)
        expect(r.broken && r.actions.isEmpty, "everything gone at once: broken, nothing is done")
        for ph in many.dropFirst(10) { await empty.add(ph.path, ph.sha256) }
        r = try await plan(many, empty, held: held, now: now)
        expect(!r.broken && r.actions.count == 10, "a few are gone")
    }

    static func rules() {
        typealias C = CopyRules.Copy
        let day = 86_400.0, now = 100 * day
        let ok = C(state: .ready, proven: true), missing = C(state: .ready, proven: false)
        expect(CopyRules.backed([missing]) == .none && CopyRules.backed([ok, missing]) == .some && CopyRules.backed([ok, ok]) == .all, "none, some, all")
        expect(CopyRules.mayFree([ok, ok], now: now) && !CopyRules.mayFree([ok, missing], now: now) && !CopyRules.mayFree([], now: now), "every cloud")
        let short = C(state: .failing(since: now - day), proven: false), long = C(state: .failing(since: now - 3 * day), proven: false)
        expect(!CopyRules.mayFree([ok, short], now: now) && CopyRules.mayFree([ok, long], now: now), "paused after three days")
        expect(!CopyRules.mayFree([long], now: now) && !CopyRules.mayFree([C(state: .failing(since: 0), proven: true)], now: now), "never without a copy that answers")
        expect(!CopyRules.mayFree([ok, C(state: .neverSignedIn, proven: false)], now: now), "not signed in: nothing, however long")
        expect(!CopyRules.mayFree([ok, C(state: .drive(plugged: false), proven: true)], now: now), "the drive must be plugged in")
        expect(!CopyRules.mayFree([ok, C(state: .drive(plugged: true), proven: false)], now: now), "and have the copy")
        expect(CopyRules.mayFree([C(state: .drive(plugged: true), proven: true)], now: now), "a drive alone")
        expect(CopyRules.only(on: "d", ["1": ["d"], "2": ["d", "p"], "3": ["p"]]) == ["1"], "only there")
    }

    static func matching() {
        let day = 86_400.0, now = 100 * day
        let mine = LibraryMatch.Mine(libraryID: "l", deviceID: "me", kind: "iPhone", hashes: Set((0..<100).map(String.init)))
        func folder(_ device: String? = "x", kind: String? = "iPhone", seen: Double? = 0, same: Int = 60, of n: Int = 80) -> LibraryMatch.Folder {
            .init(name: device ?? "old", deviceID: device, kind: kind, lastSeen: seen, hashes: Set((0..<same).map(String.init) + (same..<n).map { "y\($0)" }))
        }
        func match(_ f: [LibraryMatch.Folder], id: String? = "other") -> LibraryMatch.Result { LibraryMatch.match(libraryID: id, folders: f, mine: mine, now: now) }
        expect(match([folder()], id: "l") == .same, "the same ID")
        expect(match([], id: nil) == .empty, "nothing there")
        expect(match([folder("me", same: 0)]) == .almost(["me"]), "this device's own folder")
        expect(match([folder()]) == .almost(["x"]) && match([folder(nil, kind: nil, seen: nil)], id: nil) == .almost(["old"]), "mostly the same photos")
        expect(match([folder(kind: "iPad", same: 80)]) == .different, "never an iPad's with an iPhone's")
        expect(match([folder(seen: now - day)]) == .different, "in use")
        expect(match([folder(same: 39)]) == .different && match([folder(same: 40)]) == .almost(["x"]), "half of the smaller side")
        expect(match([folder(same: 19, of: 19)]) == .different, "too few to tell")
        expect(LibraryMatch.kind(platform: "ios", model: "iPad13,1") == "iPad" && LibraryMatch.kind(platform: "android", model: "Pixel") == "android"
            && LibraryMatch.kind(platform: "ios", model: "?") == nil, "kinds")
    }
}
