import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Dropbox, through an app with its own folder ("App folder" access), so paths start there. A new file is added in strict
/// conflict mode: Dropbox refuses a taken name instead of renaming or replacing. Not yet tried against the real service.
actor DropboxStore: CloudStore {
    private static let api = URL(string: "https://api.dropboxapi.com/2")!, content = URL(string: "https://content.dropboxapi.com/2")!
    private let tokens: any CloudTokens, http: any CloudHTTP
    /// A larger file goes up in parts of this size (a multiple of 4 MiB)
    private let part: Int

    init(tokens: any CloudTokens, http: any CloudHTTP, part: Int = 48 << 20) {
        self.tokens = tokens
        self.http = http
        self.part = part
    }

    private struct Meta: Decodable {
        var tag: String?
        var id: String?
        var size: Int64?
        var path_display: String?
        var content_hash: String?
        enum CodingKeys: String, CodingKey { case tag = ".tag", id, size, path_display, content_hash }
    }

    // MARK: Requests

    private static func check(_ data: Data, _ status: Int) throws {
        switch status {
        case 200: return
        case 401: throw CloudError.signedOut
        case 409:
            struct Refused: Decodable { let error_summary: String }
            let why = (try? JSONDecoder().decode(Refused.self, from: data))?.error_summary ?? ""
            if why.contains("conflict") { throw CloudError.nameTaken }
            if why.contains("not_found") { throw CloudError.notFound }
            if why.contains("insufficient_space") { throw CloudError.full }
            if why.contains("too_many_write_operations") { throw CloudError.offline }
            throw CloudError.failed(409)
        case 507: throw CloudError.full
        case 429, 500...: throw CloudError.offline
        default: throw CloudError.failed(status)
        }
    }
    private func rpc<T: Decodable>(_ method: String, _ body: [String: Any], _ type: T.Type) async throws -> T {
        var r = URLRequest(url: Self.api.appendingPathComponent(method))
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (d, status) = try await tokens.signed(r, status: \.1) { try await http.data($0) }
        try Self.check(d, status)
        return try JSONDecoder().decode(T.self, from: d)
    }
    /// A header carries ASCII only: everything else as JSON's \u, in UTF-16 units
    static func plainHeader(_ o: [String: Any]) -> String {
        let json = String(decoding: (try? JSONSerialization.data(withJSONObject: o, options: .sortedKeys)) ?? Data(), as: UTF8.self)
        return json.utf16.map { $0 < 0x7f ? String(UnicodeScalar(UInt8($0))) : String(format: "\\u%04x", Int($0)) }.joined()
    }
    private func request(_ method: String, _ arg: [String: Any]) -> URLRequest {
        var r = URLRequest(url: Self.content.appendingPathComponent(method))
        r.httpMethod = "POST"
        r.setValue(Self.plainHeader(arg), forHTTPHeaderField: "Dropbox-API-Arg")
        return r
    }
    private func send(_ method: String, _ arg: [String: Any], body: URL) async throws -> Data {
        var r = request(method, arg)
        r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (d, status) = try await tokens.signed(r, status: \.1) { try await http.upload($0, body: body) }
        try Self.check(d, status)
        return d
    }

    // MARK: CloudStore

    private static func file(_ m: Meta, at path: String? = nil) -> CloudFile? {
        guard m.tag ?? "file" == "file", let id = m.id, let p = path ?? m.path_display.map({ String($0.drop { $0 == "/" }) }) else { return nil }
        return CloudFile(id: id, path: p, size: m.size ?? 0)
    }

    func files() async throws -> [CloudFile] {
        struct Page: Decodable { let entries: [Meta]; let cursor: String; let has_more: Bool }
        var page = try await rpc("files/list_folder", ["path": "", "recursive": true, "limit": 2000], Page.self)
        var out = page.entries.compactMap { Self.file($0) }
        while page.has_more {
            page = try await rpc("files/list_folder/continue", ["cursor": page.cursor], Page.self)
            out += page.entries.compactMap { Self.file($0) }
        }
        return out
    }

    func file(at path: String) async throws -> CloudFile? {
        do { return Self.file(try await rpc("files/get_metadata", ["path": "/\(path)"], Meta.self), at: path) }
        catch CloudError.notFound { return nil }
    }

    func create(_ source: URL, at path: String) async throws -> CloudFile {
        let size = try CloudRequest.size(source)
        let commit: [String: Any] = ["path": "/\(path)", "mode": "add", "autorename": false, "strict_conflict": true, "mute": true]
        let answer: Data
        if size <= part {
            answer = try await send("files/upload", commit, body: source)
        } else {
            func piece(_ offset: Int64) throws -> URL { try CloudRequest.part(of: source, from: offset, length: part) }
            var chunk = try piece(0)
            defer { try? FileManager.default.removeItem(at: chunk) }
            struct Started: Decodable { let session_id: String }
            let session = try JSONDecoder().decode(Started.self, from: try await send("files/upload_session/start", ["close": false], body: chunk)).session_id
            var offset = Int64(part)
            while size - offset > Int64(part) {
                try? FileManager.default.removeItem(at: chunk)
                chunk = try piece(offset)
                _ = try await send("files/upload_session/append_v2", ["cursor": ["session_id": session, "offset": offset], "close": false], body: chunk)
                offset += Int64(part)
            }
            try? FileManager.default.removeItem(at: chunk)
            chunk = try piece(offset)
            answer = try await send("files/upload_session/finish", ["cursor": ["session_id": session, "offset": offset], "commit": commit], body: chunk)
        }
        guard let made = Self.file(try JSONDecoder().decode(Meta.self, from: answer), at: path) else { throw CloudError.integrity }
        return made
    }

    func digest(of file: CloudFile) async throws -> FileDigest {
        let m = try await rpc("files/get_metadata", ["path": file.id], Meta.self)
        return FileDigest(size: m.size ?? 0, dropbox: m.content_hash)
    }

    func download(_ file: CloudFile, to url: URL) async throws {
        let r = request("files/download", ["path": file.id])
        let status = try await tokens.signed(r, status: { $0 }) { try await http.download($0, to: url) }
        guard status == 200 else { throw status == 409 ? CloudError.notFound : status == 401 ? .signedOut : .offline }
    }

    private struct Moved: Decodable { let metadata: Meta }

    func move(_ file: CloudFile, to path: String) async throws -> CloudFile {
        let m = try await rpc("files/move_v2", ["from_path": file.id, "to_path": "/\(path)", "autorename": false], Moved.self).metadata
        guard let moved = Self.file(m, at: path) else { throw CloudError.integrity }
        return moved
    }

    /// Dropbox keeps what is deleted for at least 30 days by itself
    func purge(_ file: CloudFile) async throws {
        do { _ = try await rpc("files/delete_v2", ["path": file.id], Moved.self) }
        catch CloudError.notFound {}
    }

    // Dropbox has no list of deleted files to restore from: Fotos' own trash is used.
    nonisolated var hasTrash: Bool { false }
    func trashed() async throws -> [CloudTrashed] { [] }
    func trash(_ file: CloudFile) async throws { throw CloudError.notFound }
    func restore(_ file: CloudFile) async throws { throw CloudError.notFound }
}
