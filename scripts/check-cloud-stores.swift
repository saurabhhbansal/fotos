import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The cloud and drive connections against stand-ins, written from their documentation and clients. What a real
// account does differently only a real account shows (docs/cloud-checks.md).
// swiftc -parse-as-library App/Cloud/{CloudStore,CloudHTTP,CloudAuth,CloudHashes,KoofrStore,PCloudStore,DropboxStore,OneDriveStore,GoogleDriveStore,S3Signer,S3Store,USBStore}.swift scripts/check-cloud-stores.swift -o /tmp/check-cloud-stores && /tmp/check-cloud-stores

nonisolated(unsafe) var failed = 0
func expect(_ ok: Bool, _ what: String) { if !ok { failed += 1; print("FAILED: \(what)") } }

/// Stand-in checksums: what matters is that both sides compute the same. An MD5 looks like one: S3 tells it in a tag.
func sum(_ kind: String, _ d: Data) -> String {
    kind == "md5" ? testSHA256(d).prefix(16).map { String(format: "%02x", $0) }.joined() : "\(kind)-\(d.base64EncodedString())"
}
let hasher: FileHasher = { url in
    let d = try Data(contentsOf: url)
    return FileDigest(size: Int64(d.count), sha256: sum("sha256", d), sha1: sum("sha1", d), md5: sum("md5", d), dropbox: sum("dropbox", d),
                      quickXor: Data(sum("quickxor", d).utf8).map { String(format: "%02x", $0) }.joined())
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
    func start(_ request: URLRequest) async throws -> (Int, URL?) { (400, nil) }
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
    func start(_ request: URLRequest) async throws -> (Int, URL?) { (400, nil) }
}

/// A token the stand-in accepts only after it was renewed once
actor FakeTokens: CloudTokens {
    private(set) var renewed = 0
    var fresh: Bool
    init(stale: Bool = false) { fresh = !stale }
    func token(renew: Bool) async throws -> String {
        if renew { renewed += 1; fresh = true }
        return fresh ? "good" : "stale"
    }
}

class Account: Disk, @unchecked Sendable {
    var ids: [String: String] = ["": "root"]        // folder → ID
    var sessions: [String: (path: String, data: Data, fail: Bool)] = [:]
    func id(folder p: String) -> String { if let i = ids[p] { return i }; let i = "d\(ids.count)"; ids[p] = i; return i }
    func folder(id: String) -> String? { folders.first { self.id(folder: $0) == id } }
    func make(_ p: String) { var here = ""; for c in p.split(separator: "/") { here += "/\(c)"; folders.insert(here) } }
    func path(file id: Int64?) -> String? { files.first { $0.value.id == id }?.key }
    func signedIn(_ r: URLRequest) -> Bool { r.value(forHTTPHeaderField: "Authorization") == "Bearer good" }
    func body(_ r: URLRequest) -> [String: Any] { r.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:] }
    /// "bytes 2-3/5" → (2, 5)
    func range(_ r: URLRequest) -> (from: Int, of: Int) {
        let p = (r.value(forHTTPHeaderField: "Content-Range") ?? "").dropFirst(6).split { $0 == "-" || $0 == "/" }.compactMap { Int($0) }
        return p.count == 3 ? (p[0], p[2]) : (-1, -1)
    }
}

final class FakeDropbox: Account, CloudHTTP, @unchecked Sendable {
    private func meta(_ p: String) -> [String: Any] {
        if let f = files[p] { return [".tag": "file", "id": "id:\(f.id)", "name": name(p), "path_display": p, "size": f.data.count, "content_hash": sum("dropbox", f.data)] }
        return [".tag": "folder", "id": id(folder: p), "name": name(p), "path_display": p]
    }
    private func no(_ why: String) -> (Data, Int) { (json(["error_summary": why]), 409) }
    private func find(_ s: String) -> String? { s.hasPrefix("id:") ? path(file: Int64(s.dropFirst(3))) : taken(s) ? s : nil }
    private func commit(_ p: String, _ d: Data, _ arg: [String: Any]) -> (Data, Int) {
        var p = p
        if taken(p) {
            if arg["mode"] as? String == "add", arg["autorename"] as? Bool == false, arg["strict_conflict"] as? Bool == true { return no("path/conflict/file/..") }
            p = free(p)
        }
        make(parent(p)); _ = store(p, d)
        return (json(meta(p)), 200)
    }
    private func page(_ from: Int) -> (Data, Int) {
        let all = (folders.filter { !$0.isEmpty }.sorted() + files.keys.sorted())
        let next = min(from + 2, all.count)
        return (json(["entries": all[from..<next].map(meta), "cursor": "\(next)", "has_more": next < all.count]), 200)
    }
    private func answer(_ r: URLRequest, body sent: Data?) -> (Data, Int) {
        let url = r.url!.path
        log.append(url)
        if let status { return (Data(), status) }
        if !signedIn(r) { return (Data(), 401) }
        var arg = body(r)
        if let h = r.value(forHTTPHeaderField: "Dropbox-API-Arg") {
            expect(h.allSatisfy(\.isASCII), "Dropbox: an ASCII header")
            arg = try! JSONSerialization.jsonObject(with: Data(h.utf8)) as! [String: Any]
        }
        let at = arg["path"] as? String ?? ""
        switch url {
        case "/2/files/list_folder": return page(0)
        case "/2/files/list_folder/continue": return page(Int(arg["cursor"] as! String)!)
        case "/2/files/get_metadata": return find(at).map { (json(meta($0)), 200) } ?? no("path/not_found/..")
        case "/2/files/upload": return commit(at, sent!, arg)
        case "/2/files/upload_session/start":
            let s = "s\(sessions.count)"; sessions[s] = ("", sent!, false)
            return (json(["session_id": s]), 200)
        case "/2/files/upload_session/append_v2", "/2/files/upload_session/finish":
            let c = arg["cursor"] as! [String: Any], s = c["session_id"] as! String
            if sessions[s]!.data.count != c["offset"] as! Int { return no("lookup_failed/incorrect_offset/..") }
            sessions[s]!.data.append(sent!)
            if url.hasSuffix("append_v2") { return (Data("null".utf8), 200) }
            let to = arg["commit"] as! [String: Any]
            return commit(to["path"] as! String, sessions[s]!.data, to)
        case "/2/files/download": return find(at).map { (files[$0]!.data, 200) } ?? no("path/not_found/..")
        case "/2/files/move_v2":
            guard let from = find(arg["from_path"] as! String) else { return no("from_lookup/not_found/..") }
            let to = arg["to_path"] as! String
            if taken(to) { return no("to/conflict/file/..") }
            make(parent(to)); files[to] = files[from]; files[from] = nil
            return (json(["metadata": meta(to)]), 200)
        case "/2/files/delete_v2":
            guard let p = find(at) else { return no("path_lookup/not_found/..") }
            let m = meta(p); files[p] = nil
            return (json(["metadata": m]), 200)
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
    func start(_ request: URLRequest) async throws -> (Int, URL?) { (400, nil) }
}

final class FakeOneDrive: Account, CloudHTTP, @unchecked Sendable {
    /// OneDrive tells its own checksum only
    private func item(file p: String) -> [String: Any] {
        let f = files[p]!
        return ["id": "\(f.id)", "name": name(p), "size": f.data.count, "file": ["hashes": ["quickXorHash": Data(sum("quickxor", f.data).utf8).base64EncodedString()]],
                "@microsoft.graph.downloadUrl": "https://dl.test/\(f.id)"]
    }
    private func item(folder p: String) -> [String: Any] { ["id": id(folder: p), "name": p.isEmpty ? "root" : name(p), "folder": [String: String]()] }
    private func add(_ p: String, _ d: Data, fail: Bool) -> (Data, Int) {
        var p = p
        if taken(p) {
            if fail { return (json(["error": ["code": "nameAlreadyExists"]]), 409) }
            p = free(p)
        }
        make(parent(p)); _ = store(p, d)
        return (json(item(file: p)), 201)
    }
    private func answer(_ r: URLRequest, body sent: Data?) -> (Data, Int) {
        let method = r.httpMethod ?? "GET", url = r.url!, q = query(r)
        log.append("\(method) \(url.host!)\(url.path)")
        if let status { return (Data(), status) }
        if url.host == "up.test" {
            expect(r.value(forHTTPHeaderField: "Authorization") == nil, "OneDrive: no token on the upload address")
            let s = url.lastPathComponent, (from, total) = range(r)
            if sessions[s]!.data.count != from { return (Data(), 416) }
            sessions[s]!.data.append(sent!)
            return sessions[s]!.data.count < total ? (json(["nextExpectedRanges": ["\(sessions[s]!.data.count)-"]]), 202)
                : add(sessions[s]!.path, sessions[s]!.data, fail: sessions[s]!.fail)
        }
        if url.host == "dl.test" { return path(file: Int64(url.lastPathComponent)).map { (files[$0]!.data, 200) } ?? (Data(), 404) }
        if !signedIn(r) { return (Data(), 401) }
        let path = String(url.path.dropFirst("/v1.0/me/drive/".count))
        let replaces = q["@microsoft.graph.conflictBehavior"] != "fail"
        if path == "special/approot" { return (json(item(folder: "")), 200) }
        if path.hasPrefix("special/approot:") {
            var p = String(path.dropFirst("special/approot:".count)), action = ""
            for a in ["content", "createUploadSession"] where p.hasSuffix(":/\(a)") { action = a; p = String(p.dropLast(a.count + 2)) }
            switch action {
            case "content": return add(p, sent!, fail: !replaces)
            case "createUploadSession":
                let s = "s\(sessions.count)"
                sessions[s] = (p, Data(), (body(r)["item"] as? [String: Any])?["@microsoft.graph.conflictBehavior"] as? String == "fail")
                return (json(["uploadUrl": "https://up.test/\(s)"]), 200)
            default:
                if files[p] != nil { return (json(item(file: p)), 200) }
                return folders.contains(p) ? (json(item(folder: p)), 200) : (Data(), 404)
            }
        }
        let parts = path.split(separator: "/").map(String.init)     // items/<id>[/children]
        if parts.count == 3, parts[2] == "children" {
            guard let f = folder(id: parts[1]) else { return (Data(), 404) }
            if method == "POST" {
                let new = "\(f)/\(body(r)["name"] as! String)"
                if taken(new) { return (Data(), 409) }
                folders.insert(new)
                return (json(item(folder: new)), 201)
            }
            let c = children(f), all = c.folders.map { item(folder: $0) } + c.files.map { item(file: $0) }
            let from = Int(q["skip"] ?? "0")!, next = min(from + 2, all.count)
            var out: [String: Any] = ["value": Array(all[from..<next])]
            if next < all.count { out["@odata.nextLink"] = "https://graph.microsoft.com/v1.0/me/drive/items/\(parts[1])/children?skip=\(next)" }
            return (json(out), 200)
        }
        guard parts.count == 2, let p = self.path(file: Int64(parts[1])) else { return (Data(), 404) }
        switch method {
        case "GET": return (json(item(file: p)), 200)
        case "PATCH":
            let b = body(r), to = "\(folder(id: (b["parentReference"] as! [String: String])["id"]!)!)/\(b["name"] as! String)"
            if taken(to) && !replaces { return (Data(), 409) }
            files[to] = files[p]; files[p] = nil
            return (json(item(file: to)), 200)
        case "DELETE": files[p] = nil; return (Data(), 204)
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
    func start(_ request: URLRequest) async throws -> (Int, URL?) { (400, nil) }
}

/// Drive keeps two files of one name: a second one is kept here under its path and "\u{1}"
final class FakeGoogle: Account, CloudHTTP, @unchecked Sendable {
    /// Another device's upload of the same name, which arrives while ours does and is the older one
    var rival: Data?
    private func plain(_ p: String) -> String { String(name(p).prefix { $0 != "\u{1}" }) }
    private func item(file p: String) -> [String: Any] {
        let f = files[p]!
        return ["id": "f\(f.id)", "name": plain(p), "parents": [id(folder: parent(p))], "size": "\(f.data.count)", "mimeType": "image/jpeg",
                "createdTime": p.hasSuffix("\u{1}") ? "2000" : "2001-\(1000 + f.id)", "md5Checksum": sum("md5", f.data), "sha256Checksum": sum("sha256", f.data)]
    }
    private func item(folder p: String) -> [String: Any] {
        ["id": id(folder: p), "name": name(p), "parents": [id(folder: parent(p))], "mimeType": "application/vnd.google-apps.folder", "createdTime": "2000"]
    }
    private func found(_ q: String) -> [[String: Any]] {
        let everything = folders.filter { !$0.isEmpty }.sorted().map { item(folder: $0) } + files.keys.sorted().map { item(file: $0) }
        guard q.hasPrefix("name = '"), let end = q.range(of: "' and '") else { return everything }
        let name = q[q.index(q.startIndex, offsetBy: 8)..<end.lowerBound].replacingOccurrences(of: "\\'", with: "'").replacingOccurrences(of: "\\\\", with: "\\")
        let parent = String(q[end.upperBound...].prefix { $0 != "'" }), wantsFolder = q.contains("mimeType = ")
        return everything.filter {
            $0["name"] as? String == name && ($0["parents"] as? [String]) == [parent] && ($0["mimeType"] as? String == "application/vnd.google-apps.folder") == wantsFolder
        }
    }
    private func answer(_ r: URLRequest, body sent: Data?) -> (Data, Int) {
        let method = r.httpMethod ?? "GET", url = r.url!, q = query(r)
        log.append("\(method) \(url.path)")
        if let status { return (Data(), status) }
        if !signedIn(r) { return (Data(), 401) }
        if url.path.hasPrefix("/up/") {
            let s = url.lastPathComponent, (from, total) = range(r)
            if sessions[s]!.data.count != from { return (Data(), 400) }
            sessions[s]!.data.append(sent!)
            if sessions[s]!.data.count < total { return (Data(), 308) }
            var at = sessions[s]!.path
            if let rival { _ = store(at + "\u{1}", rival); self.rival = nil }
            while files[at] != nil { at += "\u{2}" }
            _ = store(at, sessions[s]!.data)
            return (json(item(file: at)), 200)
        }
        let path = url.path.dropFirst("/drive/v3/files".count).split(separator: "/").map(String.init)
        if path.isEmpty {
            if method == "POST" {
                let b = body(r), new = "\(folder(id: (b["parents"] as! [String])[0])!)/\(b["name"] as! String)"
                folders.insert(new)
                return (json(["id": id(folder: new)]), 200)
            }
            let all = found(q["q"]!), from = Int(q["pageToken"] ?? "0")!, next = min(from + 2, all.count)
            var out: [String: Any] = ["files": Array(all[from..<next])]
            if next < all.count { out["nextPageToken"] = "\(next)" }
            return (json(out), 200)
        }
        guard let p = self.path(file: Int64(path[0].dropFirst())) else { return (Data(), 404) }
        switch method {
        case "GET": return q["alt"] == "media" ? (files[p]!.data, 200) : (json(item(file: p)), 200)
        case "PATCH":
            let to = "\(q["addParents"].flatMap { folder(id: $0) } ?? parent(p))/\(body(r)["name"] as! String)"
            let f = files[p]; files[p] = nil; files[to] = f
            return (json(["id": path[0]]), 200)
        case "DELETE": files[p] = nil; return (Data(), 204)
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
    func start(_ request: URLRequest) async throws -> (Int, URL?) {
        if let status { return (status, nil) }
        if !signedIn(request) { return (401, nil) }
        let b = body(request), s = "s\(sessions.count)"
        sessions[s] = ("\(folder(id: (b["parents"] as! [String])[0])!)/\(b["name"] as! String)", Data(), false)
        return (200, URL(string: "https://www.googleapis.com/up/\(s)"))
    }
}

/// The token address of a sign-in
final class FakeSignIn: CloudHTTP, @unchecked Sendable {
    var bodies: [String] = []
    var answer = (#"{"access_token":"a1","expires_in":3600,"refresh_token":"r2"}"#, 200)
    func data(_ request: URLRequest) async throws -> (Data, Int) {
        bodies.append(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
        return (Data(answer.0.utf8), answer.1)
    }
    func upload(_ request: URLRequest, body: URL) async throws -> (Data, Int) { (Data(), 400) }
    func download(_ request: URLRequest, to url: URL) async throws -> Int { 400 }
    func start(_ request: URLRequest) async throws -> (Int, URL?) { (400, nil) }
}
final class Kept: @unchecked Sendable { var tokens: [String] = [] }

/// QuickXorHash by its description, bit by bit: to check the fast one against
func slowXor(_ d: [UInt8]) -> [UInt8] {
    var bits = [Bool](repeating: false, count: 160)
    for (i, byte) in d.enumerated() { for b in 0..<8 where byte >> b & 1 == 1 { bits[(i * 11 + b) % 160].toggle() } }
    var out = (0..<20).map { n in (0..<8).reduce(UInt8(0)) { $0 | (bits[n * 8 + $1] ? 1 << $1 : 0) } }
    for b in 0..<8 { out[12 + b] ^= UInt8(truncatingIfNeeded: UInt64(d.count) >> (8 * b)) }
    return out
}

/// SHA-256 as the standard writes it: the app's comes from Apple, which Linux does not have
func testSHA256(_ data: Data) -> Data {
    let k: [UInt32] = [0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
        0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152,
        0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb,
        0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c,
        0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2]
    var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    var m = [UInt8](data); m.append(0x80)
    while m.count % 64 != 56 { m.append(0) }
    m += (0..<8).map { UInt8(truncatingIfNeeded: (UInt64(data.count) * 8) >> (56 - 8 * $0)) }
    func r(_ x: UInt32, _ n: UInt32) -> UInt32 { x >> n | x << (32 - n) }
    for at in stride(from: 0, to: m.count, by: 64) {
        var w = (0..<16).map { i in (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(m[at + i * 4 + $1]) } }
        for i in 16..<64 {
            let s0 = r(w[i-15], 7) ^ r(w[i-15], 18) ^ w[i-15] >> 3, s1 = r(w[i-2], 17) ^ r(w[i-2], 19) ^ w[i-2] >> 10
            w.append(w[i-16] &+ s0 &+ w[i-7] &+ s1)
        }
        var v = h
        for i in 0..<64 {
            let t1 = v[7] &+ (r(v[4], 6) ^ r(v[4], 11) ^ r(v[4], 25)) &+ ((v[4] & v[5]) ^ (~v[4] & v[6])) &+ k[i] &+ w[i]
            let t2 = (r(v[0], 2) ^ r(v[0], 13) ^ r(v[0], 22)) &+ ((v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2]))
            v = [t1 &+ t2, v[0], v[1], v[2], v[3] &+ t1, v[4], v[5], v[6]]
        }
        for i in 0..<8 { h[i] = h[i] &+ v[i] }
    }
    return Data(h.flatMap { x in (0..<4).map { UInt8(truncatingIfNeeded: x >> (24 - 8 * $0)) } })
}

/// One bucket. Keys are kept as paths ("/Fotos/…"), each with its versions.
final class FakeS3: Disk, CloudHTTP, @unchecked Sendable {
    /// Backblaze refuses `If-None-Match`; R2 lists no versions
    var knowsCondition = true, knowsVersions = true
    var versions: [String: [String]] = [:]
    var uploads: [String: (key: String, parts: [Int: Data])] = [:]
    /// Another device's object, arriving between our look and our upload
    var rival: Data?

    private func xml(_ s: String, _ status: Int = 200) -> (Data, Int) { (Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\(s)".utf8), status) }
    private func no(_ code: String, _ status: Int) -> (Data, Int) { xml("<Error><Code>\(code)</Code></Error>", status) }
    private func escaped(_ s: String) -> String { s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;") }
    private func tag(_ d: Data) -> String { sum("md5", d) }
    private func put(_ key: String, _ data: Data) {
        _ = store(key, data)
        versions[key, default: []].append("v\(versions.values.joined().count)-\(key.count)")
    }

    private func answer(_ r: URLRequest, body: Data?) -> (Data, Int) {
        let method = r.httpMethod ?? "GET", q = query(r)
        let path = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)!.percentEncodedPath
        log.append("\(method) \(q.keys.sorted().joined(separator: ","))")
        if let status { return (Data(), status) }
        expect(r.value(forHTTPHeaderField: "Authorization")?.hasPrefix("AWS4-HMAC-SHA256 Credential=key/") == true, "S3: signed")
        expect(path.unicodeScalars.allSatisfy { "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/%".unicodeScalars.contains($0) }, "S3: the path encoded as signed: \(path)")
        let key = String(path.removingPercentEncoding!.dropFirst("/bucket".count))

        if method == "GET" && key.isEmpty {
            if q["versions"] != nil {
                if !knowsVersions { return no("NotImplemented", 501) }
                let all = versions.keys.sorted().filter { $0.dropFirst().hasPrefix(q["prefix"]!) }.flatMap { k in versions[k]!.map { (k, $0) } }
                // one at a time, to be paged through
                let from = q["version-id-marker"].flatMap { m in all.firstIndex { $0.1 > m } } ?? (q["version-id-marker"] == nil ? 0 : all.count)
                let page = all.dropFirst(from).prefix(1)
                let more = from + 1 < all.count
                return xml("<ListVersionsResult><IsTruncated>\(more)</IsTruncated>" + page.map { "<Version><Key>\(escaped(String($0.0.dropFirst())))</Key><VersionId>\($0.1)</VersionId></Version>" }.joined()
                    + (more ? "<NextKeyMarker>\(escaped(String(page.last!.0.dropFirst())))</NextKeyMarker><NextVersionIdMarker>\(page.last!.1)</NextVersionIdMarker>" : "") + "</ListVersionsResult>")
            }
            let all = files.keys.filter { $0.dropFirst().hasPrefix(q["prefix"]!) }.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
            let from = Int(q["continuation-token"] ?? "0")!, most = min(Int(q["max-keys"]!)!, 2), next = min(from + most, all.count)
            return xml("<ListBucketResult>" + all[from..<next].map { k in
                "<Contents><Key>\(escaped(String(k.dropFirst())))</Key><Size>\(files[k]!.data.count)</Size><ETag>&quot;\(tag(files[k]!.data))\(files[k]!.data.count > 0 && multipart.contains(k) ? "-2" : "")&quot;</ETag></Contents>"
            }.joined() + "<IsTruncated>\(next < all.count)</IsTruncated>" + (next < all.count ? "<NextContinuationToken>\(next)</NextContinuationToken>" : "") + "</ListBucketResult>")
        }
        switch method {
        case "GET":
            if let u = q["uploadId"] {
                let parts = uploads[u]!.parts.sorted { $0.key < $1.key }.filter { $0.key > Int(q["part-number-marker"]!)! }
                return xml("<ListPartsResult>" + parts.prefix(2).map { "<Part><PartNumber>\($0.key)</PartNumber><ETag>&quot;\(tag($0.value))&quot;</ETag></Part>" }.joined()
                    + "<IsTruncated>\(parts.count > 2)</IsTruncated>" + (parts.count > 2 ? "<NextPartNumberMarker>\(parts[1].key)</NextPartNumberMarker>" : "") + "</ListPartsResult>")
            }
            return files[key].map { ($0.data, 200) } ?? no("NoSuchKey", 404)
        case "PUT":
            var data = body ?? Data()
            if let from = r.value(forHTTPHeaderField: "x-amz-copy-source") {
                guard let source = files[String(from.removingPercentEncoding!.dropFirst("/bucket".count))] else { return no("NoSuchKey", 404) }
                data = source.data
                if let range = r.value(forHTTPHeaderField: "x-amz-copy-source-range") {
                    let p = range.dropFirst(6).split(separator: "-").map { Int($0)! }
                    data = data.subdata(in: p[0]..<(p[1] + 1))
                }
            }
            if let u = q["uploadId"] { uploads[u]!.parts[Int(q["partNumber"]!)!] = data; return (Data(), 200) }
            if r.value(forHTTPHeaderField: "If-None-Match") != nil && !knowsCondition { return no("NotImplemented", 501) }
            if let rival { put(key, rival); self.rival = nil }
            if r.value(forHTTPHeaderField: "If-None-Match") != nil && files[key] != nil { return no("PreconditionFailed", 412) }
            put(key, data)
            return r.value(forHTTPHeaderField: "x-amz-copy-source") != nil ? xml("<CopyObjectResult><ETag>x</ETag></CopyObjectResult>") : (Data(), 200)
        case "POST":
            if q["uploads"] != nil {
                let u = "u\(uploads.count)"; uploads[u] = (key, [:])
                return xml("<InitiateMultipartUploadResult><UploadId>\(u)</UploadId></InitiateMultipartUploadResult>")
            }
            let u = uploads[q["uploadId"]!]!
            if r.value(forHTTPHeaderField: "If-None-Match") != nil && !knowsCondition { return no("NotImplemented", 501) }
            if r.value(forHTTPHeaderField: "If-None-Match") != nil && files[key] != nil { return no("PreconditionFailed", 412) }
            expect(String(decoding: r.httpBody!, as: UTF8.self).components(separatedBy: "<PartNumber>").count - 1 == u.parts.count, "S3: every part named")
            put(key, u.parts.sorted { $0.key < $1.key }.reduce(Data()) { $0 + $1.value })
            multipart.insert(key); uploads[q["uploadId"]!] = nil
            return xml("<CompleteMultipartUploadResult><ETag>x-2</ETag></CompleteMultipartUploadResult>")
        case "DELETE":
            if let u = q["uploadId"] { uploads[u] = nil; return (Data(), 204) }
            if let v = q["versionId"] {
                versions[key]?.removeAll { $0 == v }
                if versions[key]?.isEmpty != false { versions[key] = nil; files[key] = nil }
            } else { files[key] = nil; if !knowsVersions { versions[key] = nil } }
            return (Data(), 204)
        default: return (Data(), 400)
        }
    }
    var multipart: Set<String> = []

    func data(_ request: URLRequest) async throws -> (Data, Int) { answer(request, body: request.httpBody) }
    func upload(_ request: URLRequest, body: URL) async throws -> (Data, Int) { answer(request, body: try Data(contentsOf: body)) }
    func download(_ request: URLRequest, to url: URL) async throws -> Int {
        let (d, s) = answer(request, body: nil)
        if s == 200 { try d.write(to: url) }
        return s
    }
    func start(_ request: URLRequest) async throws -> (Int, URL?) { (400, nil) }
}

/// A "drive" in a folder of this machine: what lies on it is what the test sees
final class Drive: Disk, @unchecked Sendable {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("drive-\(UUID().uuidString)")
    override init() {
        super.init()
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override var files: [String: (id: Int64, data: Data)] {
        get {
            var out: [String: (id: Int64, data: Data)] = [:]
            for p in (try? FileManager.default.subpathsOfDirectory(atPath: root.path)) ?? [] {
                if let d = FileManager.default.contents(atPath: root.appendingPathComponent(p).path) { out["/\(p)"] = (0, d) }
            }
            return out
        }
        set { }
    }
    override func store(_ path: String, _ data: Data) -> Int64 {
        let u = root.appendingPathComponent(String(path.dropFirst()))
        try! FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! data.write(to: u)
        return 0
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
    static func usb(_ store: any CloudStore, _ drive: Drive) async throws {
        try await behaves(store, drive, "USB", answers: false)
        // names a Windows drive would not take, and one that looks like an encoded one
        for path in ["Camera uploads/iPhone/Trip: why? 100% %41./a*b|c.jpg ", "Camera uploads/iPhone/plain.jpg"] {
            let made = try await put("x \(path)", path, store)
            let listed = try await store.files()
            expect(made.path == path && listed.contains(made), "USB: the name comes back as it was: \(made) \(listed.map(\.path))")
        }
        expect(drive.files.keys.allSatisfy { k in !k.contains { "\"*:<>?|".contains($0) } }, "USB: written as the drive takes it: \(drive.files.keys.sorted())")
        // what a copy that was cut off left, and a Mac's notes
        _ = drive.store("/Fotos/Camera uploads/.fotos-1.part", Data("half".utf8))
        _ = drive.store("/Fotos/Camera uploads/._x.jpg", Data("note".utf8))
        let listed = try await store.files()
        expect(!listed.contains { $0.path.contains(".part") || $0.path.contains("._") } && drive.files["/Fotos/Camera uploads/.fotos-1.part"] == nil, "USB: leftovers: \(listed.map(\.path))")
        // pulled out: nothing is taken for gone, and nothing is written on this machine instead
        try FileManager.default.removeItem(at: drive.root)
        var got = await error { _ = try await store.files() }
        expect(got == .offline, "USB: not there: \(String(describing: got))")
        got = await error { _ = try await put("y", "y.jpg", store) }
        expect(got == .offline && !FileManager.default.fileExists(atPath: drive.root.path), "USB: nothing made where the drive was: \(String(describing: got))")
    }

    static func behaves(_ store: any CloudStore, _ disk: Disk, _ who: String, top: String = "/Fotos", answers: Bool = true) async throws {
        let empty = try await store.files()
        expect(empty.isEmpty, "\(who): nothing there at first")
        // names that a query or a form could garble
        let path = "Camera uploads/iPhone 17 Pro/Trip & sea + “sun” é.jpg"
        let first = try await put("one", path, store)
        expect(first.path == path && disk.files["\(top)/\(path)"]?.data == Data("one".utf8), "\(who): stored under its name, in Fotos' folder: \(disk.files.keys.sorted())")
        let again = try await put("one", path, store)
        expect(disk.files.count == 1 && again.path == path, "\(who): the same file is not sent twice")
        let second = try await put("two", path, store)
        expect(second.path == "Camera uploads/iPhone 17 Pro/Trip & sea + “sun” é (1).jpg", "\(who): beside: \(second.path)")
        expect(disk.files["\(top)/\(path)"]?.data == Data("one".utf8), "\(who): the first one is as it was")
        let content = try await read(second, store)
        expect(content == "two", "\(who): read back")

        // a name taken between the look and the upload
        let (u, _) = try source("mine")
        if !top.isEmpty { disk.folders.insert(top) }
        disk.folders.insert("\(top)/Camera uploads")
        _ = disk.store("\(top)/Camera uploads/r.jpg", Data("theirs".utf8))
        let count = disk.files.count
        let e = await error { _ = try await store.create(u, at: "Camera uploads/r.jpg") }
        expect(e == .nameTaken && disk.files.count == count && disk.files["\(top)/Camera uploads/r.jpg"]?.data == Data("theirs".utf8),
               "\(who): never replaced, and nothing left beside it: \(String(describing: e)) \(disk.files.keys.sorted())")

        disk.spoil = true
        let bad = await error { _ = try await put("bad", "Camera uploads/s.jpg", store) }
        disk.spoil = false
        expect(bad == .integrity && disk.files["\(top)/Camera uploads/s.jpg"] == nil, "\(who): a spoilt upload doesn't count: \(String(describing: bad))")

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
        expect(disk.files["\(top)/\(path)"]?.data == Data("three".utf8) && paths.contains("\(top)/Camera uploads/iPhone 17 Pro/Trip & sea + “sun” é (2).jpg"),
               "\(who): restored beside what took its name: \(paths.sorted())")
        let gone = try await store.file(at: "Camera uploads/none.jpg")
        expect(gone == nil, "\(who): nothing there")
        if let f = try await store.file(at: path) {
            try await store.purge(f)
            try await store.purge(f)
            expect(disk.files["\(top)/\(path)"] == nil, "\(who): gone for good, also when asked twice")
        } else { expect(false, "\(who): found") }

        for (status, want) in [(503, CloudError.offline), (429, .offline)] where answers {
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
        // files in parts of two bytes, and in one piece
        for part in [2, 1 << 20] {
            let d = FakeDropbox(), tokens = FakeTokens(stale: true)
            try await behaves(DropboxStore(tokens: tokens, http: d, part: part), d, "Dropbox \(part)", top: "")
            let renewals = await tokens.renewed
            expect(renewals == 1, "Dropbox: a refused token is renewed once: \(renewals)")
            expect(d.log.contains("/2/files/upload_session/append_v2") == (part == 2), "Dropbox: in parts")

            let o = FakeOneDrive()
            try await behaves(OneDriveStore(tokens: FakeTokens(), http: o, part: part), o, "OneDrive \(part)", top: "")
            expect(o.log.contains { $0.hasPrefix("PUT up.test") } == (part == 2), "OneDrive: in parts")

            let g = FakeGoogle()
            try await behaves(GoogleDriveStore(tokens: FakeTokens(), http: g, part: part), g, "Google Drive \(part)")
        }

        // Google Drive keeps two of one name: ours, the later one, is taken back
        let g = FakeGoogle(), drive = GoogleDriveStore(tokens: FakeTokens(), http: g, part: 2)
        g.rival = Data("theirs".utf8)
        let (u, _) = try source("mine")
        got = await error { _ = try await drive.create(u, at: "Camera uploads/same.jpg") }
        expect(got == .nameTaken && g.files.values.map(\.data) == [Data("theirs".utf8)], "Google Drive: the older one keeps the name: \(String(describing: got)) \(g.files.count)")

        expect(DropboxStore.plainHeader(["path": "/é😀"]) == #"{"path":"\/\u00e9\ud83d\ude00"}"#, "Dropbox: other letters as \\u: \(DropboxStore.plainHeader(["path": "/é😀"]))")

        let signIn = FakeSignIn(), kept = Kept()
        let t = RefreshedTokens(url: RefreshedTokens.microsoft, clientID: "id", refresh: "r 1&", http: signIn) { kept.tokens.append($0) }
        let one = try await t.token(renew: false), two = try await t.token(renew: false)
        expect(one == "a1" && two == "a1" && signIn.bodies == ["grant_type=refresh_token&refresh_token=r%201%26&client_id=id"], "sign-in: asked once: \(signIn.bodies)")
        _ = try await t.token(renew: true)
        expect(signIn.bodies.last?.contains("refresh_token=r2&") == true && kept.tokens == ["r2"], "sign-in: the new lasting token is kept and used")
        signIn.answer = (#"{"error":"invalid_grant"}"#, 400)
        got = await error { _ = try await t.token(renew: true) }
        expect(got == .signedOut, "sign-in: access taken back")

        var bytes: [UInt8] = []
        for i in 0..<1000 { bytes.append(UInt8(truncatingIfNeeded: i &* 31 &+ i / 7)) }
        for n in [0, 1, 11, 159, 160, 161, 1000] {
            var whole = QuickXorHash(), pieces = QuickXorHash()
            whole.update(bytes[0..<n])
            var at = 0
            for step in [7, 160, 1, 333, 1000] where at < n { pieces.update(bytes[at..<min(n, at + step)]); at += step }
            expect(whole.final() == slowXor(Array(bytes[0..<n])) && pieces.final() == whole.final(), "QuickXorHash of \(n) bytes")
        }
        // AWS's own examples of a signed request (the API's "Signature Calculations" page)
        expect(testSHA256(Data("abc".utf8)).prefix(4) == Data([0xba, 0x78, 0x16, 0xbf]), "the test's SHA-256")
        let signer = S3Signer(keyID: "AKIAIOSFODNN7EXAMPLE", secret: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", region: "us-east-1", sha256: { testSHA256($0) })
        let when = Date(timeIntervalSince1970: 1_369_353_600), nothing = signer.hex(testSHA256(Data()))     // 24 May 2013
        for (address, range, signature) in [("https://examplebucket.s3.amazonaws.com/test.txt", "bytes=0-9", "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"),
                                            ("https://examplebucket.s3.amazonaws.com/?max-keys=2&prefix=J", "", "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7"),
                                            ("https://examplebucket.s3.amazonaws.com/?lifecycle", "", "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543")] {
            var r = URLRequest(url: URL(string: address)!)
            if !range.isEmpty { r.setValue(range, forHTTPHeaderField: "Range") }
            signer.sign(&r, payload: nothing, at: when)
            let told = r.value(forHTTPHeaderField: "Authorization") ?? ""
            expect(told.hasSuffix("Signature=\(signature)"), "S3 signature for \(address): \(told)")
        }

        // as AWS answers, as Backblaze does (no condition), as R2 does (no versions); in one piece and in parts
        for (condition, versions, part) in [(true, true, 1 << 20), (false, true, 2), (true, false, 2)] {
            let s = FakeS3()
            s.knowsCondition = condition; s.knowsVersions = versions
            let store = S3Store(endpoint: URL(string: "https://s3.test")!, bucket: "bucket", signer: S3Signer(keyID: "key", secret: "secret", region: "r", sha256: { testSHA256($0) }), http: s, part: part)
            try await behaves(store, s, "S3 \(condition) \(versions) \(part)")
            expect(s.uploads.isEmpty, "S3: no upload left half done: \(s.uploads.keys)")
        }
        // a name taken between the look and the upload: refused where the service knows the condition, in both kinds of upload
        for part in [2, 1 << 20] {
            let s = FakeS3()
            let store = S3Store(endpoint: URL(string: "https://s3.test")!, bucket: "bucket", signer: S3Signer(keyID: "key", secret: "secret", region: "r", sha256: { testSHA256($0) }), http: s, part: part)
            if part > 2 {
                s.rival = Data("theirs".utf8)
                let (u, _) = try source("mine")
                got = await error { _ = try await store.create(u, at: "a.jpg") }
                expect(got == .nameTaken && s.files["/Fotos/a.jpg"]?.data == Data("theirs".utf8), "S3: the condition holds: \(String(describing: got))")
            }
            // every version of an object goes
            let made = try await put("new", "b.jpg", store)
            s.versions["/Fotos/b.jpg"]!.insert("v-old", at: 0)
            s.versions["/Fotos/b.jpg2"] = ["v-other"]
            try await store.purge(made)
            expect(s.versions["/Fotos/b.jpg"] == nil && s.files["/Fotos/b.jpg"] == nil && s.versions["/Fotos/b.jpg2"] != nil, "S3: every version, and no other key's: \(s.versions)")
        }

        do {
            let d = Drive()
            let drive = USBStore(root: d.root, hash: hasher) { from, to in
                if d.spoil { try Data("spoilt".utf8).write(to: to) } else { try FileManager.default.copyItem(at: from, to: to) }
            }
            try await usb(drive, d)
        }
        print(failed == 0 ? "cloud connections: all good" : "cloud connections: \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
