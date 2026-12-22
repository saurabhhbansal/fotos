import AuthenticationServices
import CryptoKit
import Foundation
import UIKit

/// The way to a Worker, the user's own or the hosted one (docs/mcp-format.md, section 7).
struct AgentWorker: Sendable {
    let base: URL

    struct Failure: LocalizedError { let text: String; var errorDescription: String? { text } }

    struct Info: Decodable, Sendable {
        struct OAuth: Decodable, Sendable { let client_id: String; let redirect_uri: String; let scope: String? }
        let service: String
        let api: Int
        let mode: String
        let credentials: [String]
        let oauth: OAuth?
    }
    struct Keys: Decodable, Sendable { let access_key: String; let manage_key: String; let mcp_url: String }
    struct Rotated: Decodable, Sendable { let access_key: String; let mcp_url: String }
    struct Connected: Decodable, Sendable { let connected: Bool; let folder_id: Int64? }
    struct Status: Decodable, Sendable { let connected: Bool; let last_used: String?; let notice: String? }
    struct Deleted: Decodable, Sendable { let deleted: Bool; let revoked: Bool? }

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

    private func call<T: Decodable>(_ path: String, _ method: String = "GET", body: [String: Any]? = nil, access: String? = nil, manage: String? = nil) async throws -> T {
        guard base.scheme == "https" else { throw Failure(text: String(localized: "Only HTTPS addresses are allowed.")) }
        var r = URLRequest(url: base.appendingPathComponent(path))
        r.httpMethod = method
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
            struct E: Decodable { struct X: Decodable { let message: String? }; let error: X? }
            let said = (try? JSONDecoder().decode(E.self, from: d))?.error?.message.map { AgentText.line($0, 200) }
            throw Failure(text: said ?? String(localized: "The server answered with error \(status)."))
        }
        guard let v = try? JSONDecoder().decode(T.self, from: d) else { throw Failure(text: String(localized: "The server sent an unexpected reply.")) }
        return v
    }

    func info() async throws -> Info {
        let i: Info = try await call("api/info")
        guard i.service == "homeroll-agents" else { throw Failure(text: String(localized: "There is no HomeRoll server at this address.")) }
        guard i.api == 1 else { throw Failure(text: String(localized: "This server needs another version of the app.")) }
        return i
    }
    func redeem(_ code: String) async throws -> Keys { try await call("api/redeem", "POST", body: ["code": code]) }
    func connect(_ credential: [String: Any], folder: Int64?, _ k: AgentKeys) async throws -> Connected {
        var b: [String: Any] = ["credential": credential]
        if let folder { b["folder_id"] = folder }
        return try await call("api/connect", "POST", body: b, access: k.access, manage: k.manage)
    }
    func status(_ k: AgentKeys) async throws -> Status { try await call("api/status", access: k.access) }
    func rotate(_ k: AgentKeys) async throws -> Rotated { try await call("api/rotate", "POST", body: [:], access: k.access, manage: k.manage) }
    func disconnect(_ k: AgentKeys) async throws -> Deleted { try await call("api/connection", "DELETE", access: k.access, manage: k.manage) }
}

/// Keys of the connection to a Worker, in the Keychain.
struct AgentKeys: Sendable {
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

    /// For apps that only take an address (claude.ai, Claude for iPhone).
    var addressWithKey: String { url + "/" + access }
}

/// "Sign in with Drime" for the Worker's folder: Drime's own page in the system's sign-in sheet. The verifier stays here,
/// so the code alone is worthless to anyone who sees it on the way.
@MainActor
final class AgentSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    private static func secret() -> String { AgentKey.random("") }

    /// The credential for `AgentWorker.connect`. nil: the user closed the sheet.
    func credential(_ o: AgentWorker.Info.OAuth, worker: URL) async throws -> [String: Any]? {
        // the code must come back through the server it is meant for
        guard let back = URL(string: o.redirect_uri), back.scheme == "https", back.host == worker.host else {
            throw AgentWorker.Failure(text: String(localized: "The server sent an unexpected reply."))
        }
        let verifier = Self.secret(), state = Self.secret()
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        var c = URLComponents(string: "https://app.drime.cloud/oauth/authorize")!
        c.queryItems = [URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "client_id", value: o.client_id),
                        URLQueryItem(name: "redirect_uri", value: o.redirect_uri), URLQueryItem(name: "scope", value: o.scope ?? "files.read files.write"),
                        URLQueryItem(name: "state", value: state), URLQueryItem(name: "code_challenge", value: challenge),
                        URLQueryItem(name: "code_challenge_method", value: "S256")]
        guard let page = c.url else { throw AgentWorker.Failure(text: String(localized: "The server sent an unexpected reply.")) }
        let answer: URL? = try await withCheckedThrowingContinuation { done in
            var open = true     // answered once, whatever the system reports
            func finish(_ r: Result<URL?, Error>) { if open { open = false; done.resume(with: r) } }
            let failed = AgentWorker.Failure(text: String(localized: "Drime's page could not be opened."))
            let s = ASWebAuthenticationSession(url: page, callbackURLScheme: "homeroll") { url, error in
                if let url { finish(.success(url)) }
                else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { finish(.success(nil)) }
                else { finish(.failure(failed)) }
            }
            s.presentationContextProvider = self
            session = s
            if !s.start() { finish(.failure(failed)) }
        }
        session = nil
        guard let answer else { return nil }
        let q = URLComponents(url: answer, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard answer.host == "agent-connect", q.first(where: { $0.name == "state" })?.value == state,
              let code = q.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            throw AgentWorker.Failure(text: String(localized: "Drime did not allow the connection."))
        }
        return ["kind": "oauth", "code": code, "code_verifier": verifier, "redirect_uri": o.redirect_uri]
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first ?? ASPresentationAnchor()
    }
}
