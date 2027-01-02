import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Koofr (koofr.eu), signed in with the person's email and an app password they make in Koofr. Fotos keeps to its own folder.
/// The calls are those of Koofr's own client (github.com/koofr/go-koofrclient). Not yet tried against the real service.
actor KoofrStore: CloudStore {
    static let folder = "Fotos"
    private let root: String
    private let base: URL, authorization: String, http: any CloudHTTP
    private var mountID: String?
    private var made = Set<String>()

    init(email: String, appPassword: String, folder: String = KoofrStore.folder, base: URL = URL(string: "https://app.koofr.net")!, http: any CloudHTTP) {
        root = folder
        self.base = base
        self.http = http
        authorization = "Basic " + Data("\(email):\(appPassword)".utf8).base64EncodedString()
    }

    private struct Info: Decodable {
        let name: String, type: String
        var size: Int64?
        /// MD5
        var hash: String?
        var children: [Info]?
        var isFolder: Bool { type == "dir" }
    }

    // MARK: Requests

    private func signed(_ r: URLRequest) -> URLRequest {
        var r = r
        r.setValue(authorization, forHTTPHeaderField: "Authorization")
        return r
    }
    private static func check(_ status: Int) throws {
        switch status {
        case 200, 201, 204, 206: return
        case 401, 403: throw CloudError.signedOut
        case 404: throw CloudError.notFound
        case 409: throw CloudError.nameTaken
        case 413, 507: throw CloudError.full
        case 429, 500...599: throw CloudError.offline
        default: throw CloudError.failed(status)
        }
    }
    private func send(_ r: URLRequest) async throws -> Data {
        let (d, status) = try await http.data(signed(r))
        try Self.check(status)
        return d
    }
    private func mount() async throws -> String {
        if let mountID { return mountID }
        struct Mounts: Decodable { struct Mount: Decodable { let id: String; var isPrimary: Bool? }; let mounts: [Mount] }
        let m = try JSONDecoder().decode(Mounts.self, from: try await send(CloudRequest.make(base, "api/v2/mounts")))
        guard let id = m.mounts.first(where: { $0.isPrimary == true })?.id else { throw CloudError.notFound }
        mountID = id
        return id
    }
    private func request(_ what: String, _ path: String, method: String = "GET", api: String = "api/v2") async throws -> URLRequest {
        CloudRequest.make(base, "\(api)/mounts/\(try await mount())/files/\(what)", [("path", path)], method: method)
    }
    /// Below the account's root
    private func full(_ path: String) -> String { path.isEmpty ? "/\(root)" : "/\(root)/\(path)" }

    private func info(_ path: String) async throws -> Info? {
        do { return try JSONDecoder().decode(Info.self, from: try await send(try await request("info", full(path)))) }
        catch CloudError.notFound { return nil }
    }
    /// Makes Fotos' folder and those above a file, one level at a time.
    private func makeFolders(_ path: String) async throws {
        var parent = "", rest = ([root] + path.split(separator: "/").map(String.init))[...]
        while let name = rest.popFirst() {
            let here = "\(parent)/\(name)"
            if !made.contains(here) {
                var r = try await request("folder", parent.isEmpty ? "/" : parent, method: "POST")
                r.setValue("application/json", forHTTPHeaderField: "Content-Type")
                r.httpBody = try JSONSerialization.data(withJSONObject: ["name": name])
                do { _ = try await send(r) } catch CloudError.nameTaken {}      // it is there
                made.insert(here)
            }
            parent = here
        }
    }

    // MARK: CloudStore

    func files() async throws -> [CloudFile] {
        let tree: Info
        do { tree = try JSONDecoder().decode(Info.self, from: try await send(try await request("tree", full("")))) }
        catch CloudError.notFound { return [] }
        var out: [CloudFile] = []
        func walk(_ folder: Info, _ path: String) {
            for e in folder.children ?? [] {
                let p = path.isEmpty ? e.name : "\(path)/\(e.name)"
                if e.isFolder { walk(e, p) } else { out.append(CloudFile(id: p, path: p, size: e.size ?? 0)) }
            }
        }
        walk(tree, "")
        return out
    }

    func file(at path: String) async throws -> CloudFile? {
        guard let i = try await info(path), !i.isFolder else { return nil }
        return CloudFile(id: path, path: path, size: i.size ?? 0)
    }

    func create(_ source: URL, at path: String) async throws -> CloudFile {
        let (folder, name) = CloudRequest.split(path)
        try await makeFolders(folder)
        let boundary = "fotos-\(UUID().uuidString)"
        let body = try CloudRequest.multipart(source, name: name, boundary: boundary)
        defer { try? FileManager.default.removeItem(at: body) }
        // never "overwrite": a taken name makes Koofr give the new file another one
        var r = CloudRequest.make(base, "content/api/v2/mounts/\(try await mount())/files/put",
                                  [("path", full(folder)), ("filename", name), ("info", "true"), ("overwrite", "false")], method: "POST")
        r.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let (d, status) = try await http.upload(signed(r), body: body)
        try Self.check(status)
        let i = try JSONDecoder().decode(Info.self, from: d)
        guard CloudRequest.sameName(i.name, name) else {
            // stored beside the file that has the name: our own upload, taken away again
            try await remove(folder.isEmpty ? i.name : "\(folder)/\(i.name)")
            throw CloudError.nameTaken
        }
        return CloudFile(id: path, path: path, size: i.size ?? 0)
    }

    func digest(of file: CloudFile) async throws -> FileDigest {
        guard let i = try await info(file.path), !i.isFolder else { throw CloudError.notFound }
        return FileDigest(size: i.size ?? 0, md5: i.hash.flatMap { $0.isEmpty ? nil : $0 })
    }

    func download(_ file: CloudFile, to url: URL) async throws {
        let r = try await request("get", full(file.path), api: "content/api/v2")
        try Self.check(try await http.download(signed(r), to: url))
    }

    func move(_ file: CloudFile, to path: String) async throws -> CloudFile {
        // Koofr's client says nothing about a move onto a file: looked first
        if try await info(path) != nil { throw CloudError.nameTaken }
        try await makeFolders(CloudRequest.split(path).folder)
        var r = try await request("move", full(file.path), method: "PUT")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["toMountId": try await mount(), "toPath": full(path)])
        _ = try await send(r)
        return CloudFile(id: path, path: path, size: file.size)
    }

    func purge(_ file: CloudFile) async throws { try await remove(file.path) }

    private func remove(_ path: String) async throws {
        do { _ = try await send(try await request("remove", full(path), method: "DELETE")) }
        catch CloudError.notFound {}
    }

    // Koofr's trash keeps a free account's files 7 days only: Fotos' own is used.
    nonisolated var hasTrash: Bool { false }
    func trashed() async throws -> [CloudTrashed] { [] }
    func trash(_ file: CloudFile) async throws { throw CloudError.notFound }
    func restore(_ file: CloudFile) async throws { throw CloudError.notFound }
}
