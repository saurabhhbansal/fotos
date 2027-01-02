import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The requests of the cloud connections, and what they share.
// Foundation only – tested by scripts/check-cloud-stores.swift against stand-ins of the clouds' servers.

/// So that a test can answer in the cloud's place
protocol CloudHTTP: Sendable {
    func data(_ request: URLRequest) async throws -> (Data, Int)
    /// The body is the file
    func upload(_ request: URLRequest, body: URL) async throws -> (Data, Int)
    func download(_ request: URLRequest, to url: URL) async throws -> Int
    /// The status and the address in `Location`, where an upload in parts goes on
    func start(_ request: URLRequest) async throws -> (Int, URL?)
}

#if !os(Linux)
struct URLSessionHTTP: CloudHTTP {
    var session = URLSession.shared

    func data(_ request: URLRequest) async throws -> (Data, Int) {
        let (d, r) = try await reachable { try await session.data(for: request) }
        return (d, (r as? HTTPURLResponse)?.statusCode ?? 0)
    }
    func upload(_ request: URLRequest, body: URL) async throws -> (Data, Int) {
        let (d, r) = try await reachable { try await session.upload(for: request, fromFile: body) }
        return (d, (r as? HTTPURLResponse)?.statusCode ?? 0)
    }
    func download(_ request: URLRequest, to url: URL) async throws -> Int {
        let (file, r) = try await reachable { try await session.download(for: request) }
        let status = (r as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200 {
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: file, to: url)
        } else { try? FileManager.default.removeItem(at: file) }
        return status
    }
    func start(_ request: URLRequest) async throws -> (Int, URL?) {
        let (_, r) = try await reachable { try await session.data(for: request) }
        let answer = r as? HTTPURLResponse
        return (answer?.statusCode ?? 0, answer?.value(forHTTPHeaderField: "Location").flatMap { URL(string: $0) })
    }
    private func reachable<T: Sendable>(_ work: () async throws -> T) async throws -> T {
        do { return try await work() } catch let e as URLError where e.code != .cancelled { throw CloudError.offline }
    }
}
#endif

enum CloudRequest {
    static func size(_ file: URL) throws -> Int64 {
        Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
    }

    /// Part of a file as a file of its own (videos don't fit in memory). The caller removes it.
    static func part(of source: URL, from offset: Int64, length: Int) throws -> URL {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-part-\(UUID().uuidString)")
        _ = FileManager.default.createFile(atPath: out.path, contents: nil)
        let to = try FileHandle(forWritingTo: out), from = try FileHandle(forReadingFrom: source)
        defer { try? to.close(); try? from.close() }
        try from.seek(toOffset: UInt64(offset))
        var left = length
        while left > 0, let chunk = try from.read(upToCount: min(left, 4 << 20)), !chunk.isEmpty {
            try to.write(contentsOf: chunk)
            left -= chunk.count
        }
        return out
    }

    static func make(_ base: URL, _ path: String, _ query: [(String, String)] = [], method: String = "GET") -> URLRequest {
        var c = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            // a "+" in a file's name must not arrive as a space
            var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~/")
            c.percentEncodedQuery = query.map { k, v in "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&")
        }
        var r = URLRequest(url: c.url!)
        r.httpMethod = method
        return r
    }

    /// A multipart body with one file, written to a file of its own (videos don't fit in memory). The caller removes it.
    static func multipart(_ source: URL, name: String, boundary: String) throws -> URL {
        let body = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-body-\(UUID().uuidString)")
        _ = FileManager.default.createFile(atPath: body.path, contents: nil)
        let out = try FileHandle(forWritingTo: body)
        defer { try? out.close() }
        let safe = name.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        try out.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(safe)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        let src = try FileHandle(forReadingFrom: source)
        defer { try? src.close() }
        while let chunk = try src.read(upToCount: 4 << 20), !chunk.isEmpty { try out.write(contentsOf: chunk) }
        try out.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    /// "Camera uploads/iPhone/IMG_1.JPG" → ("Camera uploads/iPhone", "IMG_1.JPG")
    static func split(_ path: String) -> (folder: String, name: String) {
        guard let slash = path.lastIndex(of: "/") else { return ("", path) }
        return (String(path[..<slash]), String(path[path.index(after: slash)...]))
    }
    /// The same name, also when a cloud stores accents another way
    static func sameName(_ a: String, _ b: String) -> Bool { a.precomposedStringWithCanonicalMapping == b.precomposedStringWithCanonicalMapping }
}
