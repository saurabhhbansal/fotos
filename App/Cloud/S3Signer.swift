import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The signature every request to S3-compatible storage carries (AWS Signature Version 4).
/// Foundation only – tested by scripts/check-cloud-stores.swift against AWS's own examples.
struct S3Signer: Sendable {
    typealias Hash = @Sendable (Data) -> Data

    let keyID: String, secret: String, region: String
    var sha256: Hash

    #if canImport(CryptoKit)
    init(keyID: String, secret: String, region: String, sha256: @escaping Hash = { Data(SHA256.hash(data: $0)) }) {
        (self.keyID, self.secret, self.region, self.sha256) = (keyID, secret, region, sha256)
    }
    #else
    init(keyID: String, secret: String, region: String, sha256: @escaping Hash) {
        (self.keyID, self.secret, self.region, self.sha256) = (keyID, secret, region, sha256)
    }
    #endif

    /// Everything but these goes as %XX, in a path as in a query
    static func encoded(_ s: String, keepingSlashes: Bool = false) -> String {
        var allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        if keepingSlashes { allowed.insert("/") }
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    /// Adds `Authorization` over the address and every header set so far. Path and query must be encoded as `encoded` does.
    func sign(_ request: inout URLRequest, payload: String, at date: Date) {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let stamp = format.string(from: date), day = String(stamp.prefix(8))
        request.setValue(stamp, forHTTPHeaderField: "x-amz-date")
        request.setValue(payload, forHTTPHeaderField: "x-amz-content-sha256")

        let url = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        var headers = ["host": url.port.map { "\(url.host!):\($0)" } ?? url.host!]
        for (name, value) in request.allHTTPHeaderFields ?? [:] { headers[name.lowercased()] = value.trimmingCharacters(in: .whitespaces) }
        let names = headers.keys.sorted()
        let query = (url.percentEncodedQuery ?? "").split(separator: "&").map { $0.contains("=") ? String($0) : "\($0)=" }.sorted()
        let canonical = [request.httpMethod ?? "GET", url.percentEncodedPath.isEmpty ? "/" : url.percentEncodedPath, query.joined(separator: "&"),
                         names.map { "\($0):\(headers[$0]!)\n" }.joined(), names.joined(separator: ";"), payload].joined(separator: "\n")

        let scope = "\(day)/\(region)/s3/aws4_request"
        let text = "AWS4-HMAC-SHA256\n\(stamp)\n\(scope)\n\(hex(sha256(Data(canonical.utf8))))"
        var key = Data("AWS4\(secret)".utf8)
        for part in [day, region, "s3", "aws4_request"] { key = hmac(key, Data(part.utf8)) }
        request.setValue("AWS4-HMAC-SHA256 Credential=\(keyID)/\(scope),SignedHeaders=\(names.joined(separator: ";")),Signature=\(hex(hmac(key, Data(text.utf8))))",
                         forHTTPHeaderField: "Authorization")
    }

    func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    private func hmac(_ key: Data, _ message: Data) -> Data {
        var k = [UInt8](key.count > 64 ? sha256(key) : key)
        k += [UInt8](repeating: 0, count: 64 - k.count)
        return sha256(Data(k.map { $0 ^ 0x5c }) + sha256(Data(k.map { $0 ^ 0x36 }) + message))
    }
}
