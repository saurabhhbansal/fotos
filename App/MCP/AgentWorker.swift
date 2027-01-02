import Foundation

/// The way to the Worker in the user's own Cloudflare account (docs/mcp-format.md, section 8).
struct AgentWorker: Sendable {
    let base: URL

    struct Failure: LocalizedError {
        let text: String
        var code: String? = nil
        var status: Int? = nil
        var errorDescription: String? { text }
    }
    /// The answer (or none) came from Cloudflare or the network, not from the server: its own refusals carry a code.
    static func unheard(_ e: Error) -> Bool {
        if let f = e as? Failure { return f.code == nil && (f.status == 404 || (f.status ?? 0) >= 500) }
        if let u = e as? URLError { return ![.cancelled, .userAuthenticationRequired].contains(u.code) }
        return false
    }


    struct Info: Decodable, Sendable {
        let service: String
        let api: Int
        /// Only from a server the app uploaded: which upload, and which version of the code
        let setup_id: String?
        let build: String?
        /// Can it redeem Drime's "Allow" itself?
        let drime_sign_in: Bool?
    }
    struct Keys: Decodable, Sendable {
        let access_key: String; let manage_key: String; let mcp_url: String
        /// Set up anew, it forgot a sign-in at Drime it had, without ending it
        let had_signin: Bool?
    }
    struct Rotated: Decodable, Sendable { let access_key: String; let mcp_url: String }
    struct Connected: Decodable, Sendable { let connected: Bool }
    struct Status: Decodable, Sendable {
        let connected: Bool
        let last_used: String?
        /// It has a sign-in of its own (else a pasted token)
        let sign_in: Bool?
        /// Drime has ended that sign-in
        let signed_out: Bool?
    }
    struct Ended: Decodable, Sendable { let ended: Int }
    struct Deleted: Decodable, Sendable {
        let deleted: Bool
        /// Did Drime confirm the end of the server's sign-in? nil: it had none
        let revoked: Bool?
    }

    /// An HTTPS address without anything that does not belong there.
    static func address(_ s: String) -> URL? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.contains("://") { t = "https://" + t }
        guard var c = URLComponents(string: t), c.scheme?.lowercased() == "https", let h = c.host, h.contains("."), c.user == nil, c.password == nil else { return nil }
        c.query = nil; c.fragment = nil
        while c.path.hasSuffix("/") { c.path.removeLast() }
        return c.url
    }

    /// Follows no redirect to another host: the keys travel in the headers.
    private final class SameHost: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            let same = request.url?.scheme == "https" && request.url?.host == task.originalRequest?.url?.host
            completionHandler(same ? request : nil)
        }
    }
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.urlCache = nil; c.httpCookieStorage = nil
        return URLSession(configuration: c, delegate: SameHost(), delegateQueue: nil)
    }()

    private struct Refusal: Decodable { struct Reason: Decodable { let message: String?; let code: String? }; let error: Reason? }
    private func call<T: Decodable>(_ path: String, _ method: String = "GET", body: [String: Any]? = nil, access: String? = nil, manage: String? = nil, seconds: Double = 30) async throws -> T {
        guard base.scheme == "https" else { throw Failure(text: String(localized: "Only HTTPS addresses are allowed.")) }
        var r = URLRequest(url: base.appendingPathComponent(path))
        r.httpMethod = method
        r.timeoutInterval = seconds
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if let access { r.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization") }
        if let manage { r.setValue(manage, forHTTPHeaderField: "Homeroll-Manage-Key") }
        if let body {
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (d, resp) = try await Self.session.data(for: r)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard d.count < 1_000_000 else { throw Failure(text: String(localized: "The server sent an unexpected reply.")) }
        guard (200..<300).contains(status) else {
            let e = (try? JSONDecoder().decode(Refusal.self, from: d))?.error
            throw Failure(text: e?.message.map { AgentText.line($0, 200) } ?? String(localized: "The server answered with error \(status)."), code: e?.code, status: status)
        }
        guard let v = try? JSONDecoder().decode(T.self, from: d) else { throw Failure(text: String(localized: "The server sent an unexpected reply.")) }
        return v
    }

    func info() async throws -> Info {
        let i: Info = try await call("api/info")
        guard i.service == "homeroll-agents" else { throw Failure(text: String(localized: "There is no Fotos server at this address.")) }
        guard i.api == 1 else { throw Failure(text: String(localized: "This server needs another version of the app.")) }
        return i
    }
    /// `secret`: chosen when the Worker was deployed. An earlier connection ends.
    func setUp(_ secret: String) async throws -> Keys { try await call("api/setup", "POST", body: ["secret": secret]) }
    func connect(token: String, folder: Int64, _ k: AgentKeys) async throws -> Connected {
        try await reached()
        return try await call("api/connect", "POST", body: ["token": token, "folder_id": folder], access: k.access, manage: k.manage, seconds: 60)
    }
    /// A server that is only minutes old may be missing for a moment where this question lands. What follows works once, so
    /// it is asked first.
    private func reached() async throws {
        for p in [2.0, 3, 5, 8, 12] {
            do { _ = try await info(); return } catch where Self.unheard(error) { try await Task.sleep(for: .seconds(p)) }
        }
        _ = try await info()
    }
    func connect(consent: AgentConsent, folder: Int64, _ k: AgentKeys, allowFallback: Bool = true) async throws -> Connected {
        try await reached()
        do { return try await call("api/connect", "POST", body: ["consent": consent.body, "folder_id": folder], access: k.access, manage: k.manage, seconds: 60) } catch let e as URLError {
            guard allowFallback else { throw e }
            // only the answer was lost? The permission works once, so asking the server saves the user another round
            guard let s = try? await status(k), s.connected, s.sign_in == true else { throw e }
            return Connected(connected: true)
        }
    }
    func status(_ k: AgentKeys) async throws -> Status { try await call("api/status", access: k.access) }
    /// Lets the server renew its sign-in if it has been idle for long. Older servers do not know this.
    func renew(_ k: AgentKeys) async throws -> Status { try await call("api/renew", "POST", body: [:], access: k.access, seconds: 60) }
    func rotate(_ k: AgentKeys) async throws -> Rotated { try await call("api/rotate", "POST", body: [:], access: k.access, manage: k.manage) }
    func endLinks(_ k: AgentKeys) async throws -> Ended { try await call("api/links", "DELETE", access: k.access, manage: k.manage) }
    func disconnect(_ k: AgentKeys) async throws -> Deleted { try await call("api/connection", "DELETE", access: k.access, manage: k.manage, seconds: 60) }
}

/// Keys of the connection to a Worker, in the Keychain.
struct AgentKeys: Codable, Sendable {
    var access: String
    var manage: String
    var url: String

    static func load() -> AgentKeys? {
        guard let a = Keychain.get("agents.worker.access"), let m = Keychain.get("agents.worker.manage"), let u = Keychain.get("agents.worker.url") else { return nil }
        return AgentKeys(access: a, manage: m, url: u)
    }
    func save() {
        Keychain.set(access, for: "agents.worker.access"); Keychain.set(manage, for: "agents.worker.manage"); Keychain.set(url, for: "agents.worker.url")
    }
    static func remove() { for k in ["access", "manage", "url"] { Keychain.set(nil, for: "agents.worker.\(k)") } }

    /// For apps that only take an address, without a key of its own.
    var addressWithKey: String { url + "/" + access }
}
