import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The sign-in of OneDrive, Dropbox and Google Drive: a short-lived token, renewed with the one that lasts.
// Foundation only – tested by scripts/check-cloud-stores.swift.

/// The access token of a signed-in account
protocol CloudTokens: Sendable {
    /// `renew`: the last one was refused
    func token(renew: Bool) async throws -> String
}

extension CloudTokens {
    /// Sends a request with the token, once more with a new one where it is refused.
    func signed<T: Sendable>(_ request: URLRequest, status: (T) -> Int, _ send: (URLRequest) async throws -> T) async throws -> T {
        var r = request
        r.setValue("Bearer \(try await token(renew: false))", forHTTPHeaderField: "Authorization")
        let first = try await send(r)
        guard status(first) == 401 else { return first }
        r.setValue("Bearer \(try await token(renew: true))", forHTTPHeaderField: "Authorization")
        return try await send(r)
    }
}

/// OAuth's refresh, as a public app does it (PKCE): no client secret.
actor RefreshedTokens: CloudTokens {
    private let url: URL, clientID: String, http: any CloudHTTP
    private var refresh: String
    private var access: (token: String, until: Date)?
    /// A new lasting token replaced the old one (Microsoft does that): keep it
    private let replaced: @Sendable (String) -> Void

    init(url: URL, clientID: String, refresh: String, http: any CloudHTTP, replaced: @escaping @Sendable (String) -> Void = { _ in }) {
        self.url = url
        self.clientID = clientID
        self.refresh = refresh
        self.http = http
        self.replaced = replaced
    }

    static let dropbox = URL(string: "https://api.dropboxapi.com/oauth2/token")!
    static let microsoft = URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!
    static let google = URL(string: "https://oauth2.googleapis.com/token")!

    func token(renew: Bool) async throws -> String {
        if !renew, let access, access.until > Date() { return access.token }
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~")
        r.httpBody = Data([("grant_type", "refresh_token"), ("refresh_token", refresh), ("client_id", clientID)]
            .map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&").utf8)
        let (d, status) = try await http.data(r)
        // 400 "invalid_grant": the account took the access back
        guard status == 200 else { throw status == 400 || status == 401 ? CloudError.signedOut : CloudError.offline }
        struct Answer: Decodable { let access_token: String; let expires_in: Double?; let refresh_token: String? }
        let a = try JSONDecoder().decode(Answer.self, from: d)
        access = (a.access_token, Date().addingTimeInterval((a.expires_in ?? 3600) - 60))
        if let new = a.refresh_token, new != refresh { refresh = new; replaced(new) }
        return a.access_token
    }
}
