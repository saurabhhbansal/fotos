import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// pCloud, signed in with an OAuth token. Fotos keeps to its own folder. A new file is never written over another one: pCloud would
/// do that by itself (docs.pcloud.com/methods/file/uploadfile.html), as would its rename, which is why a move is a copy that
/// refuses a taken name and a delete. Not yet tried against the real service.
actor PCloudStore: CloudStore {
    static let folder = "Fotos"
    private let root: String
    /// "api.pcloud.com" (accounts in the US) or "eapi.pcloud.com" (Europe): the sign-in says which
    private let base: URL, token: String, http: any CloudHTTP
    private var made = Set<String>()

    init(token: String, host: String, folder: String = PCloudStore.folder, http: any CloudHTTP) {
        root = folder
        base = URL(string: "https://\(host)")!
        self.token = token
        self.http = http
    }

    private struct Meta: Decodable {
        var name: String?
        var isfolder: Bool?
        var fileid: Int64?
        var size: Int64?
        var contents: [Meta]?
    }

    // MARK: Requests

    private func signed(_ r: URLRequest) -> URLRequest {
        var r = r
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return r
    }
    /// pCloud answers 200 with its own code in the body.
    private static func check(_ data: Data, _ status: Int) throws {
        guard status == 200 else { throw status == 429 || status >= 500 ? CloudError.offline : CloudError.failed(status) }
        struct Code: Decodable { let result: Int }
        switch try JSONDecoder().decode(Code.self, from: data).result {
        case 0: return
        case 1000, 2000, 2094: throw CloudError.signedOut
        case 2002, 2005, 2009: throw CloudError.notFound
        case 2004: throw CloudError.nameTaken
        case 2008: throw CloudError.full
        case 2041, 4000, 5000, 5001: throw CloudError.offline
        case let code: throw CloudError.failed(code)
        }
    }
    private func call<T: Decodable>(_ method: String, _ query: [(String, String)], _ type: T.Type) async throws -> T {
        let (d, status) = try await http.data(signed(CloudRequest.make(base, method, query)))
        try Self.check(d, status)
        return try JSONDecoder().decode(T.self, from: d)
    }
    private struct Nothing: Decodable {}
    private struct One: Decodable { let metadata: Meta }

    private func full(_ path: String) -> String { path.isEmpty ? "/\(root)" : "/\(root)/\(path)" }

    private func makeFolders(_ path: String) async throws {
        var here = ""
        for name in [root] + path.split(separator: "/").map(String.init) {
            here += "/\(name)"
            if made.contains(here) { continue }
            _ = try await call("createfolderifnotexists", [("path", here)], Nothing.self)
            made.insert(here)
        }
    }

    // MARK: CloudStore

    func files() async throws -> [CloudFile] {
        let root: Meta
        do { root = try await call("listfolder", [("path", full("")), ("recursive", "1"), ("noshares", "1")], One.self).metadata }
        catch CloudError.notFound { return [] }
        var out: [CloudFile] = []
        func walk(_ folder: Meta, _ path: String) {
            for e in folder.contents ?? [] {
                guard let name = e.name else { continue }
                let p = path.isEmpty ? name : "\(path)/\(name)"
                if e.isfolder == true { walk(e, p) } else if let id = e.fileid { out.append(CloudFile(id: String(id), path: p, size: e.size ?? 0)) }
            }
        }
        walk(root, "")
        return out
    }

    func file(at path: String) async throws -> CloudFile? {
        do {
            let m = try await call("stat", [("path", full(path))], One.self).metadata
            guard m.isfolder != true, let id = m.fileid else { return nil }
            return CloudFile(id: String(id), path: path, size: m.size ?? 0)
        } catch CloudError.notFound { return nil }
    }

    func create(_ source: URL, at path: String) async throws -> CloudFile {
        let (folder, name) = CloudRequest.split(path)
        try await makeFolders(folder)
        let r = CloudRequest.make(base, "uploadfile", [("path", full(folder)), ("filename", name), ("renameifexists", "1"), ("nopartial", "1")], method: "PUT")
        let (d, status) = try await http.upload(signed(r), body: source)
        try Self.check(d, status)
        struct Uploaded: Decodable { let metadata: [Meta] }
        guard let m = try JSONDecoder().decode(Uploaded.self, from: d).metadata.first, let id = m.fileid, let got = m.name else { throw CloudError.integrity }
        let made = CloudFile(id: String(id), path: folder.isEmpty ? got : "\(folder)/\(got)", size: m.size ?? 0)
        guard CloudRequest.sameName(got, name) else {
            try await purge(made)       // our own upload, stored beside the file that has the name
            throw CloudError.nameTaken
        }
        return CloudFile(id: made.id, path: path, size: made.size)
    }

    func digest(of file: CloudFile) async throws -> FileDigest {
        // sha256 in Europe only, md5 in the US only, sha1 in both
        struct Sums: Decodable { var sha256: String?; var sha1: String?; var md5: String?; let metadata: Meta }
        let s = try await call("checksumfile", [("fileid", file.id)], Sums.self)
        return FileDigest(size: s.metadata.size ?? 0, sha256: s.sha256, sha1: s.sha1, md5: s.md5)
    }

    func download(_ file: CloudFile, to url: URL) async throws {
        struct Link: Decodable { let hosts: [String]; let path: String }
        let link = try await call("getfilelink", [("fileid", file.id)], Link.self)
        guard let host = link.hosts.first, let address = URL(string: "https://\(host)\(link.path)") else { throw CloudError.notFound }
        let status = try await http.download(URLRequest(url: address), to: url)     // the address is the permission
        guard status == 200 else { throw status == 404 || status == 410 ? CloudError.notFound : CloudError.offline }
    }

    func move(_ file: CloudFile, to path: String) async throws -> CloudFile {
        try await makeFolders(CloudRequest.split(path).folder)
        let m = try await call("copyfile", [("fileid", file.id), ("topath", full(path)), ("noover", "1")], One.self).metadata
        guard let id = m.fileid else { throw CloudError.integrity }
        try await purge(file)
        return CloudFile(id: String(id), path: path, size: m.size ?? file.size)
    }

    func purge(_ file: CloudFile) async throws {
        do { _ = try await call("deletefile", [("fileid", file.id)], Nothing.self) }
        catch CloudError.notFound {}
    }

    // pCloud's API for its trash is not documented: Fotos' own is used.
    nonisolated var hasTrash: Bool { false }
    func trashed() async throws -> [CloudTrashed] { [] }
    func trash(_ file: CloudFile) async throws { throw CloudError.notFound }
    func restore(_ file: CloudFile) async throws { throw CloudError.notFound }
}
