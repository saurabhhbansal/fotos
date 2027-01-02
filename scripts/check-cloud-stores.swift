import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The Koofr and pCloud connections against stand-ins of their servers, written from their documentation and clients. What a real
// account does differently only a real account shows (docs/cloud-checks.md).
// swiftc -parse-as-library App/Cloud/{CloudStore,CloudHTTP,KoofrStore,PCloudStore}.swift scripts/check-cloud-stores.swift -o /tmp/check-cloud-stores && /tmp/check-cloud-stores

nonisolated(unsafe) var failed = 0
func expect(_ ok: Bool, _ what: String) { if !ok { failed += 1; print("FAILED: \(what)") } }

/// Stand-in checksums: what matters is that both sides compute the same
func sum(_ kind: String, _ d: Data) -> String { "\(kind)-\(d.base64EncodedString())" }
let hasher: FileHasher = { url in
    let d = try Data(contentsOf: url)
    return FileDigest(size: Int64(d.count), sha256: sum("sha256", d), sha1: sum("sha1", d), md5: sum("md5", d))
}

/// Files and folders of a pretend account. Paths start with "/".
class Disk: @unchecked Sendable {
    var files: [String: (id: Int64, data: Data)] = [:]
    var folders: Set<String> = [""]
    private var next: Int64 = 0
    var status: Int?            // every request is answered with this
    var spoil = false
    var log: [String] = []

    func store(_ path: String, _ data: Data) -> Int64 {
        next += 1
        files[path] = (next, spoil ? Data("spoilt".utf8) : data)
        return next
    }
    func taken(_ path: String) -> Bool { files[path] != nil || folders.contains(path) }
    /// As both do with a taken name
    func free(_ path: String) -> String {
        var n = 1, p = path
        while taken(p) {
            n += 1
            let u = URL(fileURLWithPath: path), ext = u.pathExtension
            let name = "\(u.deletingPathExtension().lastPathComponent) (\(n))" + (ext.isEmpty ? "" : ".\(ext)")
            p = "\(parent(path))/\(name)"
        }
        return p
    }
    func parent(_ path: String) -> String { String(path[..<path.lastIndex(of: "/")!]) }
    func name(_ path: String) -> String { String(path[path.index(after: path.lastIndex(of: "/")!)...]) }
    func children(_ folder: String) -> (folders: [String], files: [String]) {
        (folders.filter { !$0.isEmpty && parent($0) == folder }.sorted(), files.keys.filter { parent($0) == folder }.sorted())
    }
    func query(_ r: URLRequest) -> [String: String] {
        let items = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)!.percentEncodedQuery?.split(separator: "&") ?? []
        return Dictionary(uniqueKeysWithValues: items.map { i in
            let p = i.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { String($0).replacingOccurrences(of: "+", with: " ").removingPercentEncoding! }
            return (p[0], p.count > 1 ? p[1] : "")
        })
    }
    func json(_ o: Any) -> Data { try! JSONSerialization.data(withJSONObject: o) }
}

final class FakeKoofr: Disk, CloudHTTP, @unchecked Sendable {
    let login = "Basic " + Data("me@example.com:app".utf8).base64EncodedString()

    private func info(_ path: String) -> [String: Any]? {
        if let f = files[path] { return ["name": name(path), "type": "file", "size": f.data.count, "hash": sum("md5", f.data)] }
        if folders.contains(path) { return ["name": path.isEmpty ? "" : name(path), "type": "dir", "size": 0, "hash": ""] }
        return nil
    }
    private func tree(_ path: String) -> [String: Any] {
        var i = info(path)!
        let c = children(path)
        i["children"] = c.folders.map(tree) + c.files.map { info($0)! }
        return i
    }
    private func answer(_ r: URLRequest, body: Data?) -> (Data, Int) {
        let path = r.url!.path, q = query(r), method = r.httpMethod ?? "GET"
        log.append("\(method) \(path)")
        if let status { return (Data(), status) }
        if r.value(forHTTPHeaderField: "Authorization") != login { return (Data(), 401) }
        if path == "/api/v2/mounts" { return (json(["mounts": [["id": "other", "isPrimary": false], ["id": "m1", "isPrimary": true]]]), 200) }
        let p = q["path"] == "/" ? "" : q["path"] ?? ""
        switch (method, path) {
        case ("GET", "/api/v2/mounts/m1/files/info"): return info(p).map { (json($0), 200) } ?? (Data(), 404)
        case ("GET", "/api/v2/mounts/m1/files/tree"): return folders.contains(p) ? (json(tree(p)), 200) : (Data(), 404)
        case ("POST", "/api/v2/mounts/m1/files/folder"):
            let new = "\(p)/\((try! JSONSerialization.jsonObject(with: r.httpBody!) as! [String: String])["name"]!)"
            if !folders.contains(p) { return (Data(), 404) }
            if taken(new) { return (Data(), 409) }
            folders.insert(new)
            return (Data(), 201)
        case ("POST", "/content/api/v2/mounts/m1/files/put"):
            if !folders.contains(p) { return (Data(), 404) }
            // the file between the part's head and the closing boundary
            let head = body!.range(of: Data("\r\n\r\n".utf8))!, tail = body!.range(of: Data("\r\n--".utf8), options: .backwards)!
            let wanted = "\(p)/\(q["filename"]!)"
            let at = q["overwrite"] == "true" ? wanted : free(wanted)
            _ = store(at, body!.subdata(in: head.upperBound..<tail.lowerBound))
            return (json(info(at)!), 200)
        case ("GET", "/content/api/v2/mounts/m1/files/get"): return files[p].map { ($0.data, 200) } ?? (Data(), 404)
        case ("PUT", "/api/v2/mounts/m1/files/move"):
            let to = (try! JSONSerialization.jsonObject(with: r.httpBody!) as! [String: String])["toPath"]!
            guard let f = files[p], folders.contains(parent(to)) else { return (Data(), 404) }
            files[p] = nil; files[to] = f      // (overwrites: the app has to look first)
            return (Data(), 200)
        case ("DELETE", "/api/v2/mounts/m1/files/remove"):
            if files[p] == nil { return (Data(), 404) }
            files[p] = nil
            return (Data(), 200)
        default: return (Data(), 400)
        }
    }
    func data(_ request: URLRequest) async throws -> (Data, Int) { answer(request, body: nil) }
    func upload(_ request: URLRequest, body: URL) async throws -> (Data, Int) { answer(request, body: try Data(contentsOf: body)) }
    func download(_ request: URLRequest, to url: URL) async throws -> Int {
        let (d, s) = answer(request, body: nil)
        if s == 200 { try d.write(to: url) }
        return s
    }
}

final class FakePCloud: Disk, CloudHTTP, @unchecked Sendable {
    let europe: Bool
    var quiet = false           // no checksum at all
    init(europe: Bool) { self.europe = europe }

    private func meta(_ path: String, deep: Bool = false) -> [String: Any] {
        if let f = files[path] { return ["name": name(path), "isfolder": false, "fileid": f.id, "size": f.data.count] }
        var m: [String: Any] = ["name": path.isEmpty ? "/" : name(path), "isfolder": true, "folderid": 0]
        if deep { let c = children(path); m["contents"] = c.folders.map { meta($0, deep: true) } + c.files.map { meta($0) } }
        return m
    }
    private func path(id: String?) -> String? { files.first { String($0.value.id) == id }?.key }
    private func ok(_ o: [String: Any] = [:]) -> (Data, Int) { (json(o.merging(["result": 0]) { a, _ in a }), 200) }
    private func no(_ code: Int) -> (Data, Int) { (json(["result": code, "error": "x"]), 200) }

    private func answer(_ r: URLRequest, body: Data?) -> (Data, Int) {
        let method = r.url!.lastPathComponent, q = query(r)
        log.append(method)
        if let status { return (Data(), status) }
        if r.url!.host == "c1.pcloud.test" { return path(id: r.url!.lastPathComponent).map { (files[$0]!.data, 200) } ?? (Data(), 404) }
        if r.value(forHTTPHeaderField: "Authorization") != "Bearer token" { return no(2000) }
        switch method {
        case "createfolderifnotexists":
            let p = q["path"]!
            if !folders.contains(parent(p)) { return no(2002) }
            folders.insert(p)
            return ok()
        case "listfolder": return folders.contains(q["path"]!) ? ok(["metadata": meta(q["path"]!, deep: true)]) : no(2005)
        case "stat": return taken(q["path"]!) ? ok(["metadata": meta(q["path"]!)]) : no(2009)
        case "uploadfile":
            let folder = q["path"]!
            if !folders.contains(folder) { return no(2005) }
            let wanted = "\(folder)/\(q["filename"]!)"
            let at = q["renameifexists"] == "1" ? free(wanted) : wanted      // pCloud replaces unless told not to
            _ = store(at, body!)
            return ok(["metadata": [meta(at)]])
        case "checksumfile":
            guard let p = path(id: q["fileid"]) else { return no(2009) }
            let d = files[p]!.data
            var sums: [String: Any] = ["metadata": meta(p)]
            if !quiet {
                sums["sha1"] = sum("sha1", d)
                if europe { sums["sha256"] = sum("sha256", d) } else { sums["md5"] = sum("md5", d) }
            }
            return ok(sums)
        case "getfilelink": return path(id: q["fileid"]) != nil ? ok(["hosts": ["c1.pcloud.test"], "path": "/get/\(q["fileid"]!)"]) : no(2009)
        case "copyfile":
            guard let p = path(id: q["fileid"]) else { return no(2009) }
            let to = q["topath"]!
            if !folders.contains(parent(to)) { return no(2005) }
            if taken(to) && q["noover"] == "1" { return no(2004) }
            _ = store(to, files[p]!.data)
            return ok(["metadata": meta(to)])
        case "deletefile":
            guard let p = path(id: q["fileid"]) else { return no(2009) }
            files[p] = nil
            return ok()
        default: return no(1004)
        }
    }
    func data(_ request: URLRequest) async throws -> (Data, Int) { answer(request, body: nil) }
    func upload(_ request: URLRequest, body: URL) async throws -> (Data, Int) { answer(request, body: try Data(contentsOf: body)) }
    func download(_ request: URLRequest, to url: URL) async throws -> Int {
        let (d, s) = answer(request, body: nil)
        if s == 200 { try d.write(to: url) }
        return s
    }
}

@main struct Check {
    static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("check-stores-\(UUID().uuidString)")
    static func source(_ content: String) throws -> (URL, FileDigest) {
        let u = folder.appendingPathComponent(UUID().uuidString)
        try Data(content.utf8).write(to: u)
        return (u, try hasher(u))
    }
    static func put(_ content: String, _ path: String, _ store: any CloudStore) async throws -> CloudFile {
        let (u, d) = try source(content)
        return try await CloudFiles.put(u, is: d, at: path, in: store, hash: hasher)
    }
    static func read(_ file: CloudFile, _ store: any CloudStore) async throws -> String {
        let u = folder.appendingPathComponent(UUID().uuidString)
        try await store.download(file, to: u)
        return try String(contentsOf: u, encoding: .utf8)
    }
    static func error(_ work: () async throws -> Void) async -> CloudError? {
        do { try await work(); return nil } catch { return error as? CloudError }
    }

    /// What every cloud has to do
    static func behaves(_ store: any CloudStore, _ disk: Disk, _ who: String) async throws {
        let empty = try await store.files()
        expect(empty.isEmpty, "\(who): nothing there at first")
        // names that a query or a form could garble
        let path = "Camera uploads/iPhone 17 Pro/Trip & sea + “sun” é.jpg"
        let first = try await put("one", path, store)
        expect(first.path == path && disk.files["/Fotos/\(path)"]?.data == Data("one".utf8), "\(who): stored under its name, in Fotos' folder: \(disk.files.keys.sorted())")
        let again = try await put("one", path, store)
        expect(disk.files.count == 1 && again.path == path, "\(who): the same file is not sent twice")
        let second = try await put("two", path, store)
        expect(second.path == "Camera uploads/iPhone 17 Pro/Trip & sea + “sun” é (1).jpg", "\(who): beside: \(second.path)")
        expect(disk.files["/Fotos/\(path)"]?.data == Data("one".utf8), "\(who): the first one is as it was")
        let content = try await read(second, store)
        expect(content == "two", "\(who): read back")

        // a name taken between the look and the upload
        let (u, _) = try source("mine")
        disk.folders.formUnion(["/Fotos", "/Fotos/Camera uploads"])
        _ = disk.store("/Fotos/Camera uploads/r.jpg", Data("theirs".utf8))
        let count = disk.files.count
        let e = await error { _ = try await store.create(u, at: "Camera uploads/r.jpg") }
        expect(e == .nameTaken && disk.files.count == count && disk.files["/Fotos/Camera uploads/r.jpg"]?.data == Data("theirs".utf8),
               "\(who): never replaced, and nothing left beside it: \(String(describing: e)) \(disk.files.keys.sorted())")

        disk.spoil = true
        let bad = await error { _ = try await put("bad", "Camera uploads/s.jpg", store) }
        disk.spoil = false
        expect(bad == .integrity && disk.files["/Fotos/Camera uploads/s.jpg"] == nil, "\(who): a spoilt upload doesn't count: \(String(describing: bad))")

        // Fotos' trash
        let listed = try await store.files()
        expect(listed.map(\.path).contains(path) && listed.count == disk.files.count, "\(who): listed: \(listed.map(\.path))")
        guard let file = listed.first(where: { $0.path == path }) else { return }
        try await CloudFiles.trash(file, in: store, now: 500)
        let trashed = try await store.files().compactMap(CloudFiles.inOwnTrash)
        expect(trashed.count == 1 && trashed.first?.path == path && trashed.first?.at == 500, "\(who): in the trash: \(trashed)")
        guard let t = trashed.first else { return }
        _ = try await put("three", path, store)
        try await CloudFiles.restore(t, in: store)
        let paths = Set(disk.files.keys)
        expect(disk.files["/Fotos/\(path)"]?.data == Data("three".utf8) && paths.contains("/Fotos/Camera uploads/iPhone 17 Pro/Trip & sea + “sun” é (2).jpg"),
               "\(who): restored beside what took its name: \(paths.sorted())")
        let gone = try await store.file(at: "Camera uploads/none.jpg")
        expect(gone == nil, "\(who): nothing there")
        if let f = try await store.file(at: path) {
            try await store.purge(f)
            try await store.purge(f)
            expect(disk.files["/Fotos/\(path)"] == nil, "\(who): gone for good, also when asked twice")
        } else { expect(false, "\(who): found") }

        for (status, want) in [(503, CloudError.offline), (429, .offline)] {
            disk.status = status
            let got = await error { _ = try await store.files() }
            expect(got == want, "\(who): \(status) is \(want): \(String(describing: got))")
        }
        disk.status = nil
    }

    static func main() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let koofr = FakeKoofr()
        let k = KoofrStore(email: "me@example.com", appPassword: "app", http: koofr)
        try await behaves(k, koofr, "Koofr")
        koofr.status = 401
        var got = await error { _ = try await k.files() }
        expect(got == .signedOut, "Koofr: signed out")
        koofr.status = 507
        got = await error { _ = try await k.files() }
        expect(got == .full, "Koofr: full")
        koofr.status = nil
        got = await error { _ = try await KoofrStore(email: "me@example.com", appPassword: "old", http: koofr).files() }
        expect(got == .signedOut, "Koofr: a password that was removed")

        for europe in [true, false] {
            let fake = FakePCloud(europe: europe), who = "pCloud \(europe ? "EU" : "US")"
            let store = PCloudStore(token: "token", host: "api.pcloud.test", http: fake)
            try await behaves(store, fake, who)
            expect(!fake.log.contains("renamefile"), "\(who): its rename would replace a file")
            fake.quiet = true
            _ = try await put("read me", "Camera uploads/q.jpg", store)
            expect(fake.log.contains("getfilelink"), "\(who): read back without a checksum")
            fake.quiet = false
            got = await error { _ = try await PCloudStore(token: "old", host: "api.pcloud.test", http: fake).files() }
            expect(got == .signedOut, "\(who): signed out")
        }
        print(failed == 0 ? "cloud connections: all good" : "cloud connections: \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
