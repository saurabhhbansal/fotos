import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// OneDrive through Microsoft Graph, kept to the app's own folder (Files.ReadWrite.AppFolder). New files are made with
/// conflict behaviour "fail": a taken name is refused, never replaced. Not yet tried against the real service.
actor OneDriveStore: CloudStore {
    private static let base = "https://graph.microsoft.com/v1.0/"
    private static let approot = "me/drive/special/approot"
    private static let fail = "@microsoft.graph.conflictBehavior"
    private let tokens: any CloudTokens, http: any CloudHTTP
    /// A larger file goes up in parts of this size (a multiple of 320 KiB, at most 60 MiB)
    private let part: Int
    private var folders: [String: String] = [:]     // path → ID

    init(tokens: any CloudTokens, http: any CloudHTTP, part: Int = 10 << 20) {
        self.tokens = tokens
        self.http = http
        self.part = part
    }

    private struct Item: Decodable {
        struct File: Decodable {
            struct Hashes: Decodable { var quickXorHash: String?; var sha1Hash: String?; var sha256Hash: String? }
            var hashes: Hashes?
        }
        struct Folder: Decodable {}
        var id: String
        var name: String?
        var size: Int64?
        var file: File?
        var folder: Folder?
        var download: String?
        enum CodingKeys: String, CodingKey { case id, name, size, file, folder, download = "@microsoft.graph.downloadUrl" }
    }

    // MARK: Requests

    private static func encoded(_ path: String) -> String {
        var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~")
        return path.split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }.joined(separator: "/")
    }
    /// ".../approot:/Camera%20uploads/a.jpg:/content"
    private static func at(_ path: String, _ action: String = "") -> String {
        "\(approot):/\(encoded(path))" + (action.isEmpty ? "" : ":/\(action)")
    }
    private static func check(_ status: Int) throws {
        switch status {
        case 200...204: return
        case 401: throw CloudError.signedOut
        case 404: throw CloudError.notFound
        case 409, 412: throw CloudError.nameTaken
        case 507: throw CloudError.full
        case 429, 500...: throw CloudError.offline
        default: throw CloudError.failed(status)
        }
    }
    private func request(_ method: String, _ address: String, _ body: [String: Any]? = nil) throws -> URLRequest {
        guard let url = URL(string: address.hasPrefix("https://") ? address : Self.base + address) else { throw CloudError.failed(0) }
        var r = URLRequest(url: url)
        r.httpMethod = method
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return r
    }
    @discardableResult
    private func call(_ method: String, _ address: String, _ body: [String: Any]? = nil) async throws -> Data {
        let (d, status) = try await tokens.signed(try request(method, address, body), status: \.1) { try await http.data($0) }
        try Self.check(status)
        return d
    }
    private func item(_ data: Data) throws -> Item { try JSONDecoder().decode(Item.self, from: data) }

    // MARK: Folders

    private func folder(_ path: String) async throws -> String {
        if let id = folders[path] { return id }
        let id: String
        if path.isEmpty {
            id = try item(try await call("GET", Self.approot)).id
        } else {
            let (up, name) = CloudRequest.split(path)
            let parent = try await folder(up)
            do {
                id = try item(try await call("POST", "me/drive/items/\(parent)/children", ["name": name, "folder": [String: String](), Self.fail: "fail"])).id
            } catch CloudError.nameTaken {
                id = try item(try await call("GET", Self.at(path))).id
            }
        }
        folders[path] = id
        return id
    }

    // MARK: CloudStore

    func files() async throws -> [CloudFile] {
        struct Page: Decodable {
            let value: [Item]
            let next: String?
            enum CodingKeys: String, CodingKey { case value, next = "@odata.nextLink" }
        }
        var out: [CloudFile] = []
        var open = [(id: try await folder(""), path: "")]
        while let f = open.popLast() {
            var address: String? = "me/drive/items/\(f.id)/children?$top=999"
            while let a = address {
                let page = try JSONDecoder().decode(Page.self, from: try await call("GET", a))
                for i in page.value {
                    guard let name = i.name else { continue }
                    let path = f.path.isEmpty ? name : "\(f.path)/\(name)"
                    if i.folder != nil { open.append((i.id, path)) } else { out.append(CloudFile(id: i.id, path: path, size: i.size ?? 0)) }
                }
                address = page.next
            }
        }
        return out
    }

    func file(at path: String) async throws -> CloudFile? {
        do {
            let i = try item(try await call("GET", Self.at(path)))
            return i.folder != nil ? nil : CloudFile(id: i.id, path: path, size: i.size ?? 0)
        } catch CloudError.notFound { return nil }
    }

    func create(_ source: URL, at path: String) async throws -> CloudFile {
        let size = try CloudRequest.size(source)
        let made: Item
        if size <= part {
            var r = try request("PUT", Self.at(path, "content") + "?\(Self.fail)=fail")
            r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            let (d, status) = try await tokens.signed(r, status: \.1) { try await http.upload($0, body: source) }
            try Self.check(status)
            made = try item(d)
        } else {
            struct Session: Decodable { let uploadUrl: String }
            let session = try JSONDecoder().decode(Session.self, from: try await call("POST", Self.at(path, "createUploadSession"), ["item": [Self.fail: "fail"]]))
            var offset: Int64 = 0, last: Data?
            while offset < size {
                let chunk = try CloudRequest.part(of: source, from: offset, length: part)
                defer { try? FileManager.default.removeItem(at: chunk) }
                let end = min(offset + Int64(part), size)
                var r = try request("PUT", session.uploadUrl)     // the address is the permission: no token with it
                r.setValue("bytes \(offset)-\(end - 1)/\(size)", forHTTPHeaderField: "Content-Range")
                let (d, status) = try await http.upload(r, body: chunk)
                // 202: send the next part
                if status != 202 { try Self.check(status); last = d }
                offset = end
            }
            guard let last else { throw CloudError.integrity }
            made = try item(last)
        }
        return CloudFile(id: made.id, path: path, size: made.size ?? size)
    }

    func digest(of file: CloudFile) async throws -> FileDigest {
        let i = try item(try await call("GET", "me/drive/items/\(file.id)"))
        let h = i.file?.hashes
        return FileDigest(size: i.size ?? 0, sha256: h?.sha256Hash?.lowercased(), sha1: h?.sha1Hash?.lowercased(),
                          quickXor: h?.quickXorHash.flatMap { Data(base64Encoded: $0) }.map { $0.map { String(format: "%02x", $0) }.joined() })
    }

    func download(_ file: CloudFile, to url: URL) async throws {
        guard let link = try item(try await call("GET", "me/drive/items/\(file.id)")).download, let address = URL(string: link) else { throw CloudError.notFound }
        let status = try await http.download(URLRequest(url: address), to: url)     // the address is the permission
        guard status == 200 else { throw status == 404 ? CloudError.notFound : CloudError.offline }
    }

    func move(_ file: CloudFile, to path: String) async throws -> CloudFile {
        let (up, name) = CloudRequest.split(path)
        let parent = try await folder(up)
        try await call("PATCH", "me/drive/items/\(file.id)?\(Self.fail)=fail", ["parentReference": ["id": parent], "name": name])
        return CloudFile(id: file.id, path: path, size: file.size)
    }

    /// Goes to OneDrive's recycle bin, which empties itself
    func purge(_ file: CloudFile) async throws {
        do { try await call("DELETE", "me/drive/items/\(file.id)") }
        catch CloudError.notFound {}
    }

    // Graph can't list a personal account's recycle bin: Fotos' own trash is used.
    nonisolated var hasTrash: Bool { false }
    func trashed() async throws -> [CloudTrashed] { [] }
    func trash(_ file: CloudFile) async throws { throw CloudError.notFound }
    func restore(_ file: CloudFile) async throws { throw CloudError.notFound }
}
