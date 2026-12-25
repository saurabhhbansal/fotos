import Foundation

/// Setting up the server in the user's own Cloudflare account (docs/mcp-format.md, section 8a). Foundation only: runs in
/// scripts/check-mcp.swift against a fake Cloudflare.

/// Resources/agent-server.js: the server's code and what Cloudflare has to know about it.
struct AgentServerCode: Sendable {
    struct Migration: Codable, Sendable, Equatable { var tag: String; var new_sqlite_classes: [String]? }
    struct About: Decodable, Sendable { let build: String; let compatibility_date: String; let migrations: [Migration]; let sources: String? }
    let file: Data
    let about: About

    init?(_ d: Data) {
        // the note at the top is short; the code below is not searched
        guard let top = String(data: d.prefix(4_000), encoding: .utf8) ?? String(data: d.prefix(3_998), encoding: .utf8),
              let line = top.split(separator: "\n").first(where: { $0.hasPrefix("// about: ") }),
              let a = try? JSONDecoder().decode(About.self, from: Data(line.dropFirst(10).utf8)), !a.migrations.isEmpty else { return nil }
        file = d; about = a
    }
}

struct CloudflareCall: Sendable, Equatable {
    var method: String
    var url: URL
    var headers: [String: String] = [:]
    var body: Data?
}
/// HTTP status and body. Throws only when no answer arrived; must not follow redirects.
typealias CloudflareSend = @Sendable (CloudflareCall) async throws -> (Int, Data)

struct CloudflareFailure: LocalizedError, Equatable {
    enum Kind: Equatable, Sendable { case refused, busy, other }
    var text: String
    var kind = Kind.other
    var errorDescription: String? { text }
}

enum Cloudflare {
    static let api = "https://api.cloudflare.com/client/v4/"
    static let authorizeURL = URL(string: "https://dash.cloudflare.com/oauth2/auth")!
    static let tokenURL = URL(string: "https://dash.cloudflare.com/oauth2/token")!
    static let revokeURL = URL(string: "https://dash.cloudflare.com/oauth2/revoke")!
    /// "Workers: Admin" in the dashboard. "Edit" may not upload or delete a Worker nor make the workers.dev address
    /// (`x-forge-oauth-scopes` in Cloudflare's API description); "write" is not offered to clients.
    static let scope = "workers-scripts.admin"

    /// Registered with the client, each as http://127.0.0.1:<port>/oauth/callback. Whether Cloudflare ignores the port of
    /// 127.0.0.1 is not documented, so the sign-in uses exactly these. Three, in case another app holds one.
    static let ports: [UInt16] = [52_741, 52_742, 52_743]

    /// Verifier and challenge. Cloudflare had trouble with challenges that begin with "-" or "_", so those are drawn again.
    static func pkce(_ make: () -> (verifier: String, challenge: String)) -> (verifier: String, challenge: String) {
        var p = make()
        while !(p.challenge.first.map { $0.isASCII && ($0.isLetter || $0.isNumber) } ?? true) { p = make() }
        return p
    }

    /// The only places an access to Cloudflare is ever sent to.
    static func mayReceive(_ u: URL) -> Bool {
        u.scheme == "https" && ["api.cloudflare.com", "dash.cloudflare.com"].contains(u.host ?? "") && u.user == nil && (u.port ?? 443) == 443
    }

    /// Cloudflare's form for an API token, filled in: the user only confirms and copies.
    static let tokenPage: URL = {
        let q = [("permissionGroupKeys", #"[{"key":"workers_scripts","type":"edit"}]"#), ("accountId", "*"), ("zoneId", "all"), ("name", "Fotos")]
        return URL(string: "https://dash.cloudflare.com/profile/api-tokens?" + form(q))!
    }()

    static func form(_ fields: [(String, String)]) -> String {
        fields.map { AgentFileName.escaped($0.0) + "=" + AgentFileName.escaped($0.1) }.joined(separator: "&")
    }

    static func authorize(client: String, redirect: String, state: String, challenge: String) -> URL {
        URL(string: authorizeURL.absoluteString + "?" + form([
            ("response_type", "code"), ("client_id", client), ("redirect_uri", redirect), ("scope", scope), ("state", state),
            ("code_challenge", challenge), ("code_challenge_method", "S256")]))!
    }
    static func exchange(client: String, code: String, verifier: String, redirect: String) -> CloudflareCall {
        post(tokenURL, [("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirect), ("client_id", client), ("code_verifier", verifier)])
    }
    static func revoke(client: String, token: String) -> CloudflareCall {
        post(revokeURL, [("token", token), ("token_type_hint", "access_token"), ("client_id", client)])
    }
    private static func post(_ u: URL, _ fields: [(String, String)]) -> CloudflareCall {
        CloudflareCall(method: "POST", url: u, headers: ["Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"], body: Data(form(fields).utf8))
    }

    /// The access token of the sign-in. Never says more than that it did not work: the answer can hold secrets.
    static func accessToken(_ status: Int, _ d: Data) throws -> String {
        struct Answer: Decodable { let access_token: String?; let scope: String? }
        guard status == 200, let a = try? JSONDecoder().decode(Answer.self, from: d), let t = a.access_token, let ok = token(t) else {
            throw CloudflareFailure(text: "Cloudflare did not complete the sign-in. Please try again.")
        }
        // named only if it differs from what was asked for
        if let s = a.scope, !s.split(separator: " ").contains(Substring(scope)) {
            throw CloudflareFailure(text: "The permission to edit Workers was not given. The server cannot be made without it.", kind: .refused)
        }
        return ok
    }

    /// What was pasted, if it can be a token at all.
    static func token(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return (20...4_096).contains(t.utf8.count) && t.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F } ? t : nil
    }

    static let name = "fotos-agents"
    /// Name and mark of the servers made up to 2.1.0 beta 8. They keep both, and with them their address.
    static let before = "homeroll-agents"
    /// Mark our servers in the user's account. An older version of the app looks for the second.
    static let tags = [name, before]
    static func isOurs(_ s: CloudflareAPI.Script) -> Bool { s.tags?.contains { tags.contains($0) } == true }
    static func isName(_ s: String) -> Bool {
        (1...63).contains(s.utf8.count) && s.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D } && !s.hasPrefix("-") && !s.hasSuffix("-")
    }
    static func isAccount(_ s: String) -> Bool { s.utf8.count == 32 && s.allSatisfy(\.isHexDigit) }
    static func address(_ script: String, _ subdomain: String) -> URL? {
        guard isName(script), isName(subdomain) else { return nil }
        return URL(string: "https://\(script).\(subdomain).workers.dev")
    }

    static func letters(_ n: Int) -> String {
        var g = SystemRandomNumberGenerator()
        return String((0..<n).map { _ in "abcdefghijkmnpqrstuvwxyz23456789".randomElement(using: &g)! })
    }

    static func multipart(_ parts: [(name: String, file: String?, type: String, data: Data)], boundary: String) -> Data {
        var d = Data()
        for p in parts {
            d += Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(p.name)\"\(p.file.map { "; filename=\"\($0)\"" } ?? "")\r\nContent-Type: \(p.type)\r\n\r\n".utf8)
            d += p.data
            d += Data("\r\n".utf8)
        }
        return d + Data("--\(boundary)--\r\n".utf8)
    }
}

/// Cloudflare's API with one access. Kept in memory only, for as long as the setup runs.
struct CloudflareAPI: Sendable {
    private let token: String
    private let send: CloudflareSend

    init(token: String, send: @escaping CloudflareSend) { self.token = token; self.send = send }

    struct Account: Decodable, Sendable, Equatable, Identifiable { let id: String; let name: String }
    struct Script: Decodable, Sendable, Equatable { let id: String; let tags: [String]?; let migration_tag: String? }
    private struct Subdomain: Decodable { let subdomain: String? }
    private struct Envelope<T: Decodable>: Decodable { let result: T? }
    private struct Said: Decodable { struct One: Decodable { let code: Int?; let message: String? }; let success: Bool?; let errors: [One]? }

    /// Status and body of an answer that is no refusal of the access itself.
    private func ask(_ method: String, _ path: String, json: [String: Any]? = nil, body: (type: String, data: Data)? = nil) async throws -> (Int, Data) {
        guard let u = URL(string: Cloudflare.api + path), Cloudflare.mayReceive(u) else { throw CloudflareFailure(text: "This is not an address of Cloudflare.") }
        var c = CloudflareCall(method: method, url: u, headers: ["Authorization": "Bearer \(token)", "Accept": "application/json"])
        if let json { c.body = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]); c.headers["Content-Type"] = "application/json" }
        if let body { c.body = body.data; c.headers["Content-Type"] = body.type }
        let (status, d) = try await send(c)
        if status == 401 || status == 403 {
            throw CloudflareFailure(text: "Cloudflare did not accept this access. It needs the permission “Workers Scripts: Edit” for your account, and your role there must allow it.", kind: .refused)
        }
        if status == 429 { throw CloudflareFailure(text: "Cloudflare is busy. Try again in a few minutes.", kind: .busy) }
        return (status, d)
    }

    private func good(_ status: Int, _ d: Data, hiding secret: String? = nil) throws {
        let said = try? JSONDecoder().decode(Said.self, from: d)
        if (200..<300).contains(status), said?.success != false { return }
        throw CloudflareFailure(text: words(said, secret) ?? "Cloudflare answered with error \(status).")
    }
    /// Cloudflare's own sentence, without anything secret in it.
    private func words(_ s: Said?, _ secret: String?) -> String? {
        guard let e = s?.errors?.first(where: { $0.message?.isEmpty == false }), let m = e.message else { return nil }
        let bare = [token, secret ?? ""].filter { !$0.isEmpty }.reduce(m) { $0.replacingOccurrences(of: $1, with: "…") }
        let clean = AgentText.line(bare, 240)
        return "Cloudflare says: \(clean)" + (e.code.map { " (\($0))" } ?? "")
    }

    private func value<T: Decodable>(_ method: String, _ path: String, json: [String: Any]? = nil) async throws -> T {
        let (status, d) = try await ask(method, path, json: json)
        try good(status, d)
        guard let v = (try? JSONDecoder().decode(Envelope<T>.self, from: d))?.result else { throw CloudflareFailure(text: "Cloudflare sent an unexpected reply.") }
        return v
    }

    func accounts() async throws -> [Account] {
        let l: [Account] = try await value("GET", "accounts?per_page=50")
        return l.filter { Cloudflare.isAccount($0.id) }
    }
    func scripts(_ account: String) async throws -> [Script] { try await value("GET", "accounts/\(try id(account))/workers/scripts") }

    /// nil: the account has no address below workers.dev yet.
    func subdomain(_ account: String) async throws -> String? {
        let (status, d) = try await ask("GET", "accounts/\(try id(account))/workers/subdomain")
        // how Cloudflare says "none" is not documented: an error, or an empty name
        if status == 404 || (try? JSONDecoder().decode(Said.self, from: d))?.errors?.contains(where: { $0.code == 10_007 }) == true { return nil }
        try good(status, d)
        let s = (try? JSONDecoder().decode(Envelope<Subdomain>.self, from: d))?.result?.subdomain ?? ""
        return Cloudflare.isName(s) ? s : nil
    }
    /// Only for an account without one: it is shared by all of the account's Workers.
    func makeSubdomain(_ account: String) async throws -> String {
        var last: Error?
        for _ in 0..<3 {
            do {
                let s: Subdomain = try await value("PUT", "accounts/\(try id(account))/workers/subdomain", json: ["subdomain": "fotos-" + Cloudflare.letters(10)])
                if let s = s.subdomain, Cloudflare.isName(s) { return s }
                last = CloudflareFailure(text: "Cloudflare sent an unexpected reply.")
            } catch let e as CloudflareFailure where e.kind == .other { last = e }     // the name may be taken
        }
        throw last!
    }

    struct Upload: Sendable {
        var account: String
        var script: String
        /// The migration Cloudflare applied last; nil: a new Worker
        var migrated: String?
        /// nil: the Worker keeps the one it has
        var secret: String?
        var setupID: String
    }

    static func metadata(_ u: Upload, _ code: AgentServerCode) throws -> [String: Any] {
        var bindings: [[String: Any]] = [
            ["type": "durable_object_namespace", "name": "CONNECTION", "class_name": "Connection"],
            ["type": "plain_text", "name": "SETUP_ID", "text": u.setupID],
            ["type": "plain_text", "name": "BUILD", "text": code.about.build],
        ]
        bindings.append(u.secret.map { ["type": "secret_text", "name": "SETUP_SECRET", "text": $0] } ?? ["type": "inherit", "name": "SETUP_SECRET"])
        var m: [String: Any] = ["main_module": "index.js", "compatibility_date": code.about.compatibility_date, "bindings": bindings,
                                "tags": Cloudflare.tags, "observability": ["enabled": false]]
        if let x = try migration(from: u.migrated, code.about.migrations) { m["migrations"] = x }
        return m
    }

    /// What the server's storage still has to go through. nil: nothing. A migration is never sent twice.
    static func migration(from old: String?, _ all: [AgentServerCode.Migration]) throws -> [String: Any]? {
        var rest = all[...]
        if let old {
            guard let i = all.firstIndex(where: { $0.tag == old }) else { throw newer }
            rest = all[(i + 1)...]
        }
        guard let last = rest.last else { return nil }
        let steps: [[String: Any]] = rest.map { $0.new_sqlite_classes.map { ["new_sqlite_classes": $0] } ?? [:] }
        var m: [String: Any] = steps.count == 1 ? steps[0] : ["steps": steps]
        m["new_tag"] = last.tag
        if let old { m["old_tag"] = old }
        return m
    }
    static let newer = CloudflareFailure(text: "The server in your Cloudflare account is newer than this app. Update the app first.")

    func upload(_ u: Upload, _ code: AgentServerCode) async throws {
        guard Cloudflare.isName(u.script) else { throw CloudflareFailure(text: "This is not a name for a Worker.") }
        let meta = try JSONSerialization.data(withJSONObject: Self.metadata(u, code), options: [.sortedKeys])
        let boundary = "fotos-" + Cloudflare.letters(24)
        let body = Cloudflare.multipart([("metadata", nil, "application/json", meta), ("index.js", "index.js", "application/javascript+module", code.file)], boundary: boundary)
        // strict: without the secret it kept, the upload fails instead of leaving a server nobody can set up
        let (status, d) = try await ask("PUT", "accounts/\(try id(u.account))/workers/scripts/\(u.script)\(u.secret == nil ? "?bindings_inherit=strict" : "")",
                                        body: ("multipart/form-data; boundary=\(boundary)", body))
        try good(status, d, hiding: u.secret)
    }

    func open(_ account: String, _ script: String) async throws {
        let (status, d) = try await ask("POST", "accounts/\(try id(account))/workers/scripts/\(script)/subdomain", json: ["enabled": true, "previews_enabled": false])
        try good(status, d)
    }

    /// Not with `force`: if other Workers use it, Cloudflare refuses, and says so.
    func delete(_ account: String, _ script: String) async throws {
        guard Cloudflare.isName(script) else { throw CloudflareFailure(text: "This is not a name for a Worker.") }
        let (status, d) = try await ask("DELETE", "accounts/\(try id(account))/workers/scripts/\(script)")
        if status != 404 { try good(status, d) }
    }

    private func id(_ account: String) throws -> String {
        guard Cloudflare.isAccount(account) else { throw CloudflareFailure(text: "This is not a Cloudflare account.") }
        return account
    }
}

// MARK: - Making, updating and removing the server

/// A setup that is under way. Kept until it is finished, so it goes on after the app was closed. Holds nothing secret.
/// New fields must be Optional.
struct AgentSetup: Codable, Sendable, Equatable {
    /// cloudflare: being uploaded; address: uploaded, waits for its address to answer; drime: has its keys, needs a Drime token
    enum Step: String, Codable, Sendable { case cloudflare, address, drime }
    var account: String
    var script: String
    var base: URL
    var setupID: String
    var step: Step
    /// Made with a pasted Cloudflare token, which the user may delete now
    var pasted: Bool?
}

struct CloudflareInstaller: Sendable {
    let api: CloudflareAPI
    let code: AgentServerCode
    /// Is a server of this app at this address (`/api/info`)?
    let probe: @Sendable (URL) async -> Bool

    struct Place: Sendable, Equatable {
        enum Kind: Sendable, Equatable {
            /// Nothing there yet
            case new
            /// One of ours, with the last migration Cloudflare applied
            case ours(String?)
        }
        var account: String
        var script: String
        var kind: Kind
    }

    /// Where the server goes. A Worker that is not ours is never touched: the server gets another name.
    func look(_ account: String, unfinished: AgentSetup? = nil) async throws -> Place {
        let all = try await api.scripts(account)
        let ours = all.filter(Cloudflare.isOurs)
        if let s = ours.first(where: { $0.id == unfinished?.script }) ?? ours.first(where: { $0.id == Cloudflare.name })
            ?? ours.first(where: { $0.id == Cloudflare.before }) ?? ours.min(by: { $0.id < $1.id }) {
            return Place(account: account, script: s.id, kind: .ours(s.migration_tag))
        }
        // without our mark: made by hand from the same code, or something else of that name
        for same in all where [Cloudflare.name, Cloudflare.before].contains(same.id) {
            if let sub = try await api.subdomain(account), let u = Cloudflare.address(same.id, sub), await probe(u) {
                return Place(account: account, script: same.id, kind: .ours(same.migration_tag))
            }
        }
        guard all.contains(where: { $0.id == Cloudflare.name }) else { return Place(account: account, script: Cloudflare.name, kind: .new) }
        var name: String
        repeat { name = Cloudflare.name + "-" + Cloudflare.letters(6) } while all.contains { $0.id == name }
        return Place(account: account, script: name, kind: .new)
    }

    /// `note` is called with what to remember before anything is uploaded.
    func install(_ p: Place, secret: String, note: (AgentSetup) async -> Void) async throws -> AgentSetup {
        var sub = try await api.subdomain(p.account)
        if sub == nil { sub = try await api.makeSubdomain(p.account) }
        guard let sub, let base = Cloudflare.address(p.script, sub) else { throw CloudflareFailure(text: "Cloudflare sent an unexpected reply.") }
        var s = AgentSetup(account: p.account, script: p.script, base: base, setupID: Cloudflare.letters(16), step: .cloudflare)
        await note(s)
        try await upload(p, secret: secret, setupID: s.setupID)
        s.step = .address
        await note(s)
        return s
    }

    /// Newer code for a server that keeps its connection. Returns the ID to wait for.
    func update(_ p: Place) async throws -> String {
        guard case .ours = p.kind else { throw CloudflareFailure(text: "The server is no longer in this Cloudflare account.") }
        let id = Cloudflare.letters(16)
        try await upload(p, secret: nil, setupID: id)
        return id
    }

    private func upload(_ p: Place, secret: String?, setupID: String) async throws {
        var migrated: String?
        if case .ours(let t) = p.kind { migrated = t }
        try await api.upload(.init(account: p.account, script: p.script, migrated: migrated, secret: secret, setupID: setupID), code)
        try await api.open(p.account, p.script)
    }

    enum Found: Sendable, Equatable {
        case here(Place)
        /// The account is right, the server is not there any more
        case gone
        /// This access does not reach the server's account
        case otherAccount
        /// There is a Worker at this address, but the app did not make it
        case foreign
    }

    /// The server at this address, made by the app in `account`.
    func find(_ base: URL, account: String) async throws -> Found {
        let parts = (base.host ?? "").split(separator: ".").map(String.init)
        guard parts.count == 4, parts.suffix(2) == ["workers", "dev"] else { return .foreign }
        guard try await api.accounts().contains(where: { $0.id == account }) else { return .otherAccount }
        guard let s = try await api.scripts(account).first(where: { $0.id == parts[0] }) else { return .gone }
        guard Cloudflare.isOurs(s), try await api.subdomain(account) == parts[1] else { return .foreign }
        return .here(Place(account: account, script: s.id, kind: .ours(s.migration_tag)))
    }
}

/// From the uploaded server to its keys. Works without any access to Cloudflare, so it can go on later.
struct AgentServerWait: Sendable {
    /// What `/api/info` says: nil while nothing (or something else) answers
    let info: @Sendable (URL) async -> (setupID: String?, build: String?)?
    let pause: @Sendable (Double) async throws -> Void

    /// Seconds between the questions; together about ten minutes
    static let pauses: [Double] = [3, 3, 4, 5, 5] + Array(repeating: 8, count: 10) + Array(repeating: 12, count: 11) + Array(repeating: 20, count: 18)
    /// A new address reaches Cloudflare's places one after the other: the next question can land where nobody knows it yet
    static let lagging: [Double] = [3, 4, 5, 8, 8, 12, 12, 15, 15, 20, 20]
    static let notYet = CloudflareFailure(text: "The server is uploaded, but its address does not answer yet. A new address can take a while, sometimes longer than ten minutes. Come back later and tap Continue; nothing is lost.", kind: .busy)

    /// Until this very upload answers, not the version before it.
    func ready(_ base: URL, _ setupID: String) async throws {
        // first the pause: an address asked for too early may be remembered as missing
        for p in Self.pauses {
            try await pause(p)
            if let i = await info(base), i.setupID == setupID { return }
        }
        throw Self.notYet
    }

    /// `setUp` sends the setup secret. The part that checks it can be a moment behind the address, and says "wrong" then
    /// (`refused`). The server allows five tries in ten minutes, so there are three. `unheard`: the question did not get to
    /// the server at all; that costs nothing and gets better with time.
    func keys<K>(_ setUp: () async throws -> K, refused: (Error) -> Bool, unheard: (Error) -> Bool = { _ in false }) async throws -> K {
        var after = [6.0, 15], late = Self.lagging
        while true {
            do { return try await setUp() } catch {
                if unheard(error) {
                    guard !late.isEmpty else { throw Self.notYet }
                    try await pause(late.removeFirst())
                } else {
                    guard refused(error), !after.isEmpty else { throw error }
                    try await pause(after.removeFirst())
                }
            }
        }
    }
}
