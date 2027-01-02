import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(FoundationXML)
import FoundationXML
#endif

/// A bucket of S3-compatible storage: AWS, Backblaze B2, Cloudflare R2, FileLu and others. Files lie under "Fotos/".
/// S3 replaces an object by itself, so a new file is looked for first and then written on the condition that nothing has its
/// name (`If-None-Match`), where the service knows that condition (Backblaze does not). Not yet tried against a real service.
actor S3Store: CloudStore {
    /// The most one request copies
    private static let copyLimit: Int64 = 5 << 30
    private let endpoint: URL, bucket: String, signer: S3Signer, http: any CloudHTTP
    /// Where Fotos' files lie (the live check takes a folder of its own)
    private let top: String
    /// A larger file goes up in parts of this size (S3 wants 5 MiB or more)
    private let part: Int

    init(endpoint: URL, bucket: String, signer: S3Signer, folder: String = "Fotos", http: any CloudHTTP, part: Int = 16 << 20) {
        self.top = folder + "/"
        self.endpoint = endpoint
        self.bucket = bucket
        self.signer = signer
        self.http = http
        self.part = part
    }

    // MARK: Requests

    private func request(_ method: String, _ key: String = "", _ query: [(String, String)] = []) -> URLRequest {
        var c = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        c.percentEncodedPath = "/" + S3Signer.encoded(bucket) + (key.isEmpty ? "" : "/" + S3Signer.encoded(key, keepingSlashes: true))
        if !query.isEmpty {
            c.percentEncodedQuery = query.map { "\(S3Signer.encoded($0.0))=\(S3Signer.encoded($0.1))" }.joined(separator: "&")
        }
        var r = URLRequest(url: c.url!)
        r.httpMethod = method
        return r
    }

    private func send(_ r: URLRequest, body: Data? = nil) async throws -> (Data, Int) {
        var r = r
        r.httpBody = body
        signer.sign(&r, payload: signer.hex(signer.sha256(body ?? Data())), at: Date())
        return try await http.data(r)
    }
    /// A file as the body: signed without its checksum, which the answer is checked with afterwards
    private func send(_ r: URLRequest, file: URL) async throws -> (Data, Int) {
        var r = r
        signer.sign(&r, payload: "UNSIGNED-PAYLOAD", at: Date())
        return try await http.upload(r, body: file)
    }

    private static func error(_ data: Data, _ status: Int) -> CloudError {
        let code = S3XML.read(data)?.text("Code") ?? ""
        if code.localizedCaseInsensitiveContains("cap_exceeded") || code == "QuotaExceeded" { return .full }
        switch status {
        case 401, 403: return .signedOut
        case 404: return .notFound
        case 412: return .nameTaken
        case 507: return .full
        case 409, 429, 500...: return .offline
        default: return .failed(status)
        }
    }
    /// The answer's XML. Copying and finishing an upload can fail with a status of 200.
    private static func answer(_ data: Data, _ status: Int) throws -> S3XML {
        guard (200..<300).contains(status), let xml = S3XML.read(data) else { throw error(data, status) }
        guard xml.name != "Error" else { throw error(data, 500) }
        return xml
    }
    /// The service does not know the condition, or the request
    private static func unknown(_ data: Data, _ status: Int) -> Bool { status == 501 || S3XML.read(data)?.text("Code") == "NotImplemented" }

    // MARK: Listing

    private struct Listed { let key: String, size: Int64, tag: String }

    private func list(_ prefix: String, token: String? = nil, most: Int = 1000) async throws -> (files: [Listed], next: String?) {
        var query = [("list-type", "2"), ("prefix", prefix), ("max-keys", "\(most)")]
        if let token { query.append(("continuation-token", token)) }
        let (d, status) = try await send(request("GET", "", query))
        let xml = try Self.answer(d, status)
        let files = xml.all("Contents").compactMap { c -> Listed? in
            guard let key = c.text("Key"), let size = c.text("Size").flatMap(Int64.init) else { return nil }
            return Listed(key: key, size: size, tag: (c.text("ETag") ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
        }
        return (files, xml.text("IsTruncated") == "true" ? xml.text("NextContinuationToken") : nil)
    }
    /// The object of exactly this key: it is the first of those that begin with it
    private func object(_ key: String) async throws -> Listed? {
        try await list(key, most: 1).files.first { $0.key == key }
    }
    private func file(_ key: String, size: Int64) -> CloudFile {
        CloudFile(id: key, path: String(key.dropFirst(top.count)), size: size)
    }

    // MARK: CloudStore

    func files() async throws -> [CloudFile] {
        var out: [CloudFile] = [], token: String?
        repeat {
            let page = try await list(top, token: token)
            out += page.files.filter { !$0.key.hasSuffix("/") }.map { file($0.key, size: $0.size) }
            token = page.next
        } while token != nil
        return out
    }

    func file(at path: String) async throws -> CloudFile? {
        try await object(top + path).map { file($0.key, size: $0.size) }
    }

    func create(_ source: URL, at path: String) async throws -> CloudFile {
        let key = top + path, size = try CloudRequest.size(source)
        if try await object(key) != nil { throw CloudError.nameTaken }
        if size <= part {
            var r = request("PUT", key)
            r.setValue("*", forHTTPHeaderField: "If-None-Match")
            var (d, status) = try await send(r, file: source)
            if Self.unknown(d, status) { (d, status) = try await send(request("PUT", key), file: source) }
            guard status == 200 else { throw Self.error(d, status) }
        } else {
            let length = Self.partLength(size, atLeast: part)
            try await inParts(key, count: Int((size + Int64(length) - 1) / Int64(length)), new: true) { n, upload in
                let chunk = try CloudRequest.part(of: source, from: Int64(n - 1) * Int64(length), length: length)
                defer { try? FileManager.default.removeItem(at: chunk) }
                let (d, status) = try await self.send(self.request("PUT", key, [("partNumber", "\(n)"), ("uploadId", upload)]), file: chunk)
                guard status == 200 else { throw Self.error(d, status) }
            }
        }
        return file(key, size: size)
    }

    /// An upload has 10 000 parts at most
    private static func partLength(_ size: Int64, atLeast: Int) -> Int { max(atLeast, Int(size / 9_999) + 1) }

    /// An object made of parts. `send` sends one (numbered from 1); `new`: only where nothing has the name.
    private func inParts(_ key: String, count: Int, new: Bool, send one: (Int, String) async throws -> Void) async throws {
        let (d, status) = try await send(request("POST", key, [("uploads", "")]))
        guard let upload = try Self.answer(d, status).text("UploadId") else { throw CloudError.integrity }
        do {
            for n in 1...count { try await one(n, upload) }
            // the parts' tags, which finishing the upload names
            var tags: [String] = [], marker = "0"
            while true {
                let (d, status) = try await send(request("GET", key, [("uploadId", upload), ("part-number-marker", marker)]))
                let xml = try Self.answer(d, status)
                tags += xml.all("Part").compactMap { p in
                    guard let n = p.text("PartNumber"), let tag = p.text("ETag") else { return nil }
                    return "<Part><PartNumber>\(n)</PartNumber><ETag>\(tag)</ETag></Part>"
                }
                guard xml.text("IsTruncated") == "true", let next = xml.text("NextPartNumberMarker") else { break }
                marker = next
            }
            guard tags.count == count else { throw CloudError.integrity }
            let body = Data("<CompleteMultipartUpload>\(tags.joined())</CompleteMultipartUpload>".utf8)
            var finish = request("POST", key, [("uploadId", upload)])
            if new { finish.setValue("*", forHTTPHeaderField: "If-None-Match") }
            var (done, code) = try await send(finish, body: body)
            if new, Self.unknown(done, code) { (done, code) = try await send(request("POST", key, [("uploadId", upload)]), body: body) }
            _ = try Self.answer(done, code)
        } catch {
            _ = try? await send(request("DELETE", key, [("uploadId", upload)]))
            throw error
        }
    }

    func digest(of file: CloudFile) async throws -> FileDigest {
        guard let o = try await object(file.id) else { throw CloudError.notFound }
        // the tag is the MD5 of an object that went up in one piece; of one in parts it ends in "-<count>" and says nothing
        let md5 = o.tag.count == 32 && o.tag.allSatisfy(\.isHexDigit) ? o.tag : nil
        return FileDigest(size: o.size, md5: md5)
    }

    func download(_ file: CloudFile, to url: URL) async throws {
        var r = request("GET", file.id)
        signer.sign(&r, payload: signer.hex(signer.sha256(Data())), at: Date())
        let status = try await http.download(r, to: url)
        guard status == 200 else { throw Self.error(Data(), status) }
    }

    /// S3 has no move: a copy, and the first one is removed when the copy is there
    func move(_ file: CloudFile, to path: String) async throws -> CloudFile {
        let key = top + path
        if try await object(key) != nil { throw CloudError.nameTaken }
        guard let source = try await object(file.id) else { throw CloudError.notFound }
        let from = "/\(S3Signer.encoded(bucket))/\(S3Signer.encoded(file.id, keepingSlashes: true))"
        if source.size <= Self.copyLimit {
            var r = request("PUT", key)
            r.setValue(from, forHTTPHeaderField: "x-amz-copy-source")
            let (d, status) = try await send(r)
            _ = try Self.answer(d, status)
        } else {
            let length: Int64 = 1 << 30
            try await inParts(key, count: Int((source.size + length - 1) / length), new: false) { n, upload in
                var r = self.request("PUT", key, [("partNumber", "\(n)"), ("uploadId", upload)])
                r.setValue(from, forHTTPHeaderField: "x-amz-copy-source")
                r.setValue("bytes=\(Int64(n - 1) * length)-\(min(source.size, Int64(n) * length) - 1)", forHTTPHeaderField: "x-amz-copy-source-range")
                let (d, status) = try await self.send(r)
                _ = try Self.answer(d, status)
            }
        }
        guard try await object(key)?.size == source.size else { throw CloudError.integrity }
        try await purge(file)
        return self.file(key, size: source.size)
    }

    /// For good: on a bucket that keeps versions (Backblaze always does) every version of it
    func purge(_ file: CloudFile) async throws {
        var after: [(String, String)] = []
        while true {
            let (d, status) = try await send(request("GET", "", [("versions", ""), ("prefix", file.id)] + after))
            if Self.unknown(d, status) { break }
            let xml = try Self.answer(d, status)
            guard xml.name == "ListVersionsResult" else { break }
            for v in xml.all("Version") + xml.all("DeleteMarker") where v.text("Key") == file.id {
                let (d, status) = try await send(request("DELETE", file.id, [("versionId", v.text("VersionId") ?? "null")]))
                guard (200..<300).contains(status) || status == 404 else { throw Self.error(d, status) }
            }
            guard xml.text("IsTruncated") == "true", let key = xml.text("NextKeyMarker") else { return }
            after = [("key-marker", key)] + (xml.text("NextVersionIdMarker").map { [("version-id-marker", $0)] } ?? [])
        }
        let (d, status) = try await send(request("DELETE", file.id))
        guard (200..<300).contains(status) || status == 404 else { throw Self.error(d, status) }
    }

    // S3 has no trash: Fotos' own is used.
    nonisolated var hasTrash: Bool { false }
    func trashed() async throws -> [CloudTrashed] { [] }
    func trash(_ file: CloudFile) async throws { throw CloudError.notFound }
    func restore(_ file: CloudFile) async throws { throw CloudError.notFound }
}

/// One element of an S3 answer
struct S3XML {
    var name: String
    var content = ""
    var children: [S3XML] = []

    /// The text of the first child of this name
    func text(_ name: String) -> String? { children.first { $0.name == name }?.content }
    func all(_ name: String) -> [S3XML] { children.filter { $0.name == name } }

    static func read(_ data: Data) -> S3XML? {
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        return !data.isEmpty && parser.parse() ? reader.root : nil
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var open: [S3XML] = [], root: S3XML?
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            open.append(S3XML(name: name))
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if !open.isEmpty { open[open.count - 1].content += string }
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard let done = open.popLast() else { return }
            if open.isEmpty { root = done } else { open[open.count - 1].children.append(done) }
        }
    }
}
