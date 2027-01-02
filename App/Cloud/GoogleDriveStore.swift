import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Google Drive with the "drive.file" permission: Fotos sees only what it made itself, in a folder "Fotos". Drive knows
/// files by ID and lets two have one name, so a name is looked for before a file is made, and of two made at the same
/// moment the later one takes itself back. Not yet tried against the real service.
actor GoogleDriveStore: CloudStore {
    static let folder = "Fotos"
    private static let api = URL(string: "https://www.googleapis.com/drive/v3")!, uploads = URL(string: "https://www.googleapis.com/upload/drive/v3")!
    private static let folderType = "application/vnd.google-apps.folder"
    private static let fields = "id,name,parents,size,mimeType,md5Checksum,sha256Checksum,createdTime"
    private let tokens: any CloudTokens, http: any CloudHTTP
    /// A file goes up in parts of this size (a multiple of 256 KiB)
    private let part: Int
    private var folders: [String: String] = [:]     // path below Fotos' folder → ID

    init(tokens: any CloudTokens, http: any CloudHTTP, part: Int = 8 << 20) {
        self.tokens = tokens
        self.http = http
        self.part = part
    }

    private struct Item: Decodable {
        var id: String
        var name: String?
        var parents: [String]?
        var size: String?
        var mimeType: String?
        var md5Checksum: String?
        var sha256Checksum: String?
        var createdTime: String?
        var bytes: Int64 { size.flatMap { Int64($0) } ?? 0 }
    }

    // MARK: Requests

    private static func check(_ data: Data, _ status: Int) throws {
        switch status {
        case 200...204: return
        case 401: throw CloudError.signedOut
        case 404: throw CloudError.notFound
        case 403:
            struct Refused: Decodable {
                struct Why: Decodable { struct One: Decodable { let reason: String? }; let errors: [One]? }
                let error: Why
            }
            let why = (try? JSONDecoder().decode(Refused.self, from: data))?.error.errors?.compactMap(\.reason) ?? []
            if why.contains("storageQuotaExceeded") { throw CloudError.full }
            if why.contains(where: { $0.lowercased().contains("ratelimit") }) { throw CloudError.offline }
            throw CloudError.failed(403)
        case 429, 500...: throw CloudError.offline
        default: throw CloudError.failed(status)
        }
    }
    @discardableResult
    private func call(_ method: String, _ path: String, _ query: [(String, String)] = [], body: [String: Any]? = nil) async throws -> Data {
        var r = CloudRequest.make(Self.api, path, query, method: method)
        if let body {
            r.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (d, status) = try await tokens.signed(r, status: \.1) { try await http.data($0) }
        try Self.check(d, status)
        return d
    }
    private func item(_ data: Data) throws -> Item { try JSONDecoder().decode(Item.self, from: data) }

    private func list(_ q: String) async throws -> [Item] {
        struct Page: Decodable { let files: [Item]; let nextPageToken: String? }
        var out: [Item] = [], next: String?
        repeat {
            var query = [("q", q), ("fields", "nextPageToken,files(\(Self.fields))"), ("pageSize", "1000")]
            if let next { query.append(("pageToken", next)) }
            let page = try JSONDecoder().decode(Page.self, from: try await call("GET", "files", query))
            out += page.files
            next = page.nextPageToken
        } while next != nil
        return out
    }
    /// Those of a name in a folder, the oldest first
    private func named(_ name: String, in parent: String, folder: Bool) async throws -> [Item] {
        let quoted = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        return try await list("name = '\(quoted)' and '\(parent)' in parents and mimeType \(folder ? "=" : "!=") '\(Self.folderType)' and trashed = false")
            .sorted { ($0.createdTime ?? "", $0.id) < ($1.createdTime ?? "", $1.id) }
    }

    /// nil: there is no such folder, and it was not to be made
    private func folderID(_ path: String, make: Bool) async throws -> String? {
        if let id = folders[path] { return id }
        var parent = "root", name = Self.folder
        if !path.isEmpty {
            let split = CloudRequest.split(path)
            guard let up = try await folderID(split.folder, make: make) else { return nil }
            parent = up; name = split.name
        }
        var id = try await named(name, in: parent, folder: true).first?.id
        if id == nil, make {
            id = try item(try await call("POST", "files", [("fields", "id")], body: ["name": name, "parents": [parent], "mimeType": Self.folderType])).id
        }
        folders[path] = id
        return id
    }

    // MARK: CloudStore

    func files() async throws -> [CloudFile] {
        guard let root = try await folderID("", make: false) else { return [] }
        let all = try await list("trashed = false")
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        /// nil: not below Fotos' folder
        func path(_ i: Item, depth: Int = 0) -> String? {
            guard let name = i.name, let parent = i.parents?.first, depth < 40 else { return nil }
            if parent == root { return name }
            return byID[parent].flatMap { path($0, depth: depth + 1) }.map { "\($0)/\(name)" }
        }
        return all.filter { $0.mimeType != Self.folderType }.compactMap { i in path(i).map { CloudFile(id: i.id, path: $0, size: i.bytes) } }
    }

    func file(at path: String) async throws -> CloudFile? {
        let (up, name) = CloudRequest.split(path)
        guard let parent = try await folderID(up, make: false), let i = try await named(name, in: parent, folder: false).first else { return nil }
        return CloudFile(id: i.id, path: path, size: i.bytes)
    }

    func create(_ source: URL, at path: String) async throws -> CloudFile {
        let (up, name) = CloudRequest.split(path)
        guard let parent = try await folderID(up, make: true) else { throw CloudError.notFound }
        if !(try await named(name, in: parent, folder: false)).isEmpty { throw CloudError.nameTaken }
        let size = try CloudRequest.size(source)
        var start = CloudRequest.make(Self.uploads, "files", [("uploadType", "resumable"), ("fields", Self.fields)], method: "POST")
        start.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        start.setValue(String(size), forHTTPHeaderField: "X-Upload-Content-Length")
        start.httpBody = try JSONSerialization.data(withJSONObject: ["name": name, "parents": [parent]])
        let (status, session) = try await tokens.signed(start, status: \.0) { try await http.start($0) }
        try Self.check(Data(), status)
        guard let session else { throw CloudError.integrity }

        var offset: Int64 = 0, made: Item?
        repeat {
            let chunk = try CloudRequest.part(of: source, from: offset, length: part)
            defer { try? FileManager.default.removeItem(at: chunk) }
            let end = min(offset + Int64(part), size)
            var r = URLRequest(url: session)
            r.httpMethod = "PUT"
            r.setValue(size == 0 ? "bytes */0" : "bytes \(offset)-\(end - 1)/\(size)", forHTTPHeaderField: "Content-Range")
            let (d, status) = try await tokens.signed(r, status: \.1) { try await http.upload($0, body: chunk) }
            // 308: send the next part
            if status != 308 { try Self.check(d, status); made = try item(d) }
            offset = end
        } while offset < size
        guard let made else { throw CloudError.integrity }

        // made by another device at the same moment: the older one keeps the name
        if let first = try await named(name, in: parent, folder: false).first, first.id != made.id {
            try await purge(CloudFile(id: made.id, path: path, size: size))
            throw CloudError.nameTaken
        }
        return CloudFile(id: made.id, path: path, size: made.bytes)
    }

    func digest(of file: CloudFile) async throws -> FileDigest {
        let i = try item(try await call("GET", "files/\(file.id)", [("fields", Self.fields)]))
        return FileDigest(size: i.bytes, sha256: i.sha256Checksum, md5: i.md5Checksum)
    }

    func download(_ file: CloudFile, to url: URL) async throws {
        let r = CloudRequest.make(Self.api, "files/\(file.id)", [("alt", "media")])
        let status = try await tokens.signed(r, status: { $0 }) { try await http.download($0, to: url) }
        guard status == 200 else { throw status == 404 ? CloudError.notFound : status == 401 ? .signedOut : .offline }
    }

    func move(_ file: CloudFile, to path: String) async throws -> CloudFile {
        let (up, name) = CloudRequest.split(path)
        guard let parent = try await folderID(up, make: true) else { throw CloudError.notFound }
        if try await named(name, in: parent, folder: false).contains(where: { $0.id != file.id }) { throw CloudError.nameTaken }
        let old = try item(try await call("GET", "files/\(file.id)", [("fields", "id,parents")])).parents ?? []
        var query = [("fields", "id")]
        if old != [parent] { query += [("addParents", parent), ("removeParents", old.joined(separator: ","))] }
        try await call("PATCH", "files/\(file.id)", query, body: ["name": name])
        return CloudFile(id: file.id, path: path, size: file.size)
    }

    /// For good: a delete passes by Drive's bin
    func purge(_ file: CloudFile) async throws {
        do { try await call("DELETE", "files/\(file.id)") }
        catch CloudError.notFound {}
    }

    // Drive's bin doesn't tell when a file of a personal account went in: Fotos' own trash is used.
    nonisolated var hasTrash: Bool { false }
    func trashed() async throws -> [CloudTrashed] { [] }
    func trash(_ file: CloudFile) async throws { throw CloudError.notFound }
    func restore(_ file: CloudFile) async throws { throw CloudError.notFound }
}
