import SwiftUI

/// The server in the user's own Cloudflare account, made, updated and removed by the app. Goes on when the page is
/// closed, and after the app was ended (`setup`). The rules are in Cloudflare.swift.
@MainActor @Observable
final class AgentCloudflare {
    static let shared = AgentCloudflare()

    enum Purpose: Sendable { case setUp, update, remove }
    /// Something the user has to decide before it goes on
    enum Ask: Equatable {
        case account([CloudflareAPI.Account])
        /// A server of ours is there already
        case existing(CloudflareInstaller.Place)
        case remove(CloudflareInstaller.Place)
    }

    /// A setup that is not finished. Holds nothing secret; those parts are in the Keychain.
    private(set) var setup: AgentSetup? {
        didSet { UserDefaults.standard.set(setup.flatMap { try? JSONEncoder().encode($0) }, forKey: "agents.setup") }
    }
    /// What it is doing right now, for the page. nil: nothing
    private(set) var doing: String?
    private(set) var ask: Ask?
    /// The result, or what went wrong
    var said: String?
    /// Counts what was finished, so that a page can close itself
    private(set) var finished = 0

    /// The server's code, brought along by the app.
    static let code = Bundle.main.url(forResource: "agent-server", withExtension: "js").flatMap { try? Data(contentsOf: $0) }.flatMap(AgentServerCode.init)

    private static let secretKey = "agents.setup.secret", keysKey = "agents.setup.keys"

    /// The access to Cloudflare, in memory only, until the job is done.
    private struct Access { let token: String; let pasted: Bool; let purpose: Purpose }
    @ObservationIgnored private var access: Access?
    @ObservationIgnored private var limit: Task<Void, Never>?
    @ObservationIgnored private var job: Task<Void, Never>?

    private init() {
        setup = UserDefaults.standard.data(forKey: "agents.setup").flatMap { try? JSONDecoder().decode(AgentSetup.self, from: $0) }
    }

    // MARK: From the page

    func signIn(_ p: Purpose) {
        work(String(localized: "Waiting for Cloudflare…")) {
            let t = try await CloudflareSignIn.run()
            try await self.begin(Access(token: t, pasted: false, purpose: p))
        }
    }

    func paste(_ s: String, _ p: Purpose) {
        guard let t = Cloudflare.token(s) else { said = String(localized: "This is not a Cloudflare token. Copy it in Cloudflare again."); return }
        work(String(localized: "Asking Cloudflare…")) { try await self.begin(Access(token: t, pasted: true, purpose: p)) }
    }

    func choose(_ a: CloudflareAPI.Account) {
        ask = nil
        work(String(localized: "Asking Cloudflare…")) { try await self.look(a.id) }
    }

    /// Yes to `existing` or `remove`.
    func confirm() {
        guard let q = ask else { return }
        ask = nil
        switch q {
        case .account: break
        case .existing(let p): work(String(localized: "Making the server…")) { try await self.install(p) }
        case .remove(let p): work(String(localized: "Removing the server…")) { try await self.remove(p) }
        }
    }

    func cancel() {
        ask = nil
        Task { await release() }
    }

    /// Goes on where a setup stopped, as far as that needs no access to Cloudflare.
    func resume() {
        guard setup?.step == .address else { return }
        work(String(localized: "Waiting for the server…")) { try await self.reach() }
    }

    /// Can the server that waits for its last step take Drime's "Allow"? Only one with older code cannot.
    private(set) var canAllow = false
    func look() async {
        guard let s = setup, s.step == .drime else { return }
        canAllow = (try? await AgentWorker(base: s.base).info())?.drime_sign_in == true
    }

    /// The last step, one way: Drime asks the user, and the server redeems the answer.
    func allow() { finish(.allow { try await ServerSignIn.run() }) }

    /// The other way: a Drime token made for this server. It is sent there and not kept.
    func finish(_ drimeToken: String) {
        let t = drimeToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { finish(.token(t)) }
    }

    private func finish(_ drime: AgentDrimeAccess) {
        guard let s = setup, s.step == .drime else { return }
        guard let k = Keychain.get(Self.keysKey).flatMap({ try? JSONDecoder().decode(AgentKeys.self, from: Data($0.utf8)) }) else {
            setup?.step = .cloudflare
            said = String(localized: "The server’s keys are not on this iPhone. Make it again; nothing is lost.")
            return
        }
        work(String(localized: "Connecting…")) {
            try await AgentCenter.shared.attach(AgentWorker(base: s.base), keys: k, drime: drime, account: s.account)
            self.clear()
            Haptics.success()
        }
    }

    /// Forgets an unfinished setup. A server that was uploaded stays in Cloudflare, is of no use to anyone without its
    /// keys, and is found again by the next setup.
    func clear() {
        setup = nil; said = nil
        Keychain.set(nil, for: Self.secretKey); Keychain.set(nil, for: Self.keysKey)
    }

    /// Drime was disconnected: an unfinished setup ends, with its keys and the access to Cloudflare.
    func signedOut() {
        job?.cancel()
        cancel(); clear()
    }

    /// `update`: the server's code is older or newer than the app's (only for one the app made). `allow`: it can have its own
    /// sign-in at Drime.
    func about(_ link: AgentLink) async -> (update: Bool, allow: Bool) {
        guard let i = try? await AgentWorker(base: link.base).info() else { return (false, false) }
        let differs = link.account != nil && i.build != nil && Self.code != nil && i.build != Self.code?.about.build
        return (differs, i.drime_sign_in == true)
    }

    // MARK: Steps

    private func work(_ what: String, _ job: @escaping @MainActor () async throws -> Void) {
        guard doing == nil else { return }
        doing = what; said = nil
        let time = BackgroundTime.begin("agent-server")
        self.job = Task {
            do { try await job() } catch OAuthSheet.Failure.cancelled {} catch is CancellationError {} catch {
                if !Task.isCancelled {
                    said = error.localizedDescription
                    Haptics.error()
                }
            }
            if ask == nil { await release() }
            doing = nil
            time.end()
        }
    }

    /// Ends the access. A pasted token can only be deleted by the user.
    private func release() async {
        limit?.cancel(); limit = nil
        guard let a = access else { return }
        access = nil
        if !a.pasted { await CloudflareSignIn.giveBack(a.token) }
    }

    private func installer() throws -> CloudflareInstaller {
        guard let a = access else { throw CloudflareFailure(text: String(localized: "The access to Cloudflare has ended. Please try again.")) }
        guard let code = Self.code else { throw CloudflareFailure(text: String(localized: "The server’s code is missing in this version of the app.")) }
        return CloudflareInstaller(api: CloudflareAPI(token: a.token, send: CloudflareWeb.send), code: code,
                                   probe: { u in (try? await AgentWorker(base: u).info()) != nil })
    }

    private func wait() -> AgentServerWait {
        AgentServerWait(info: { u in (try? await AgentWorker(base: u).info()).map { ($0.setup_id, $0.build) } },
                        pause: { try await Task.sleep(for: .seconds($0)) })
    }

    private func put(_ q: Ask) {
        ask = q
        // an unanswered question must not keep the access
        limit?.cancel()
        limit = Task { [weak self] in
            try? await Task.sleep(for: .seconds(600))
            guard !Task.isCancelled, let self, self.ask != nil else { return }
            self.cancel()
        }
    }

    private func begin(_ a: Access) async throws {
        access = a
        doing = String(localized: "Asking Cloudflare…")
        if a.purpose != .setUp { return try await existing(a.purpose) }
        let all = try await installer().api.accounts()
        if let s = setup, all.contains(where: { $0.id == s.account }) { return try await look(s.account) }
        guard let first = all.first else {
            throw CloudflareFailure(text: String(localized: "This access shows no Cloudflare account. Make the token again and choose your account under Account Resources."))
        }
        if all.count == 1 { try await look(first.id) } else { put(.account(all)) }
    }

    private func look(_ account: String) async throws {
        let mine = setup?.account == account ? setup : nil
        let p = try await installer().look(account, unfinished: mine)
        if case .ours = p.kind, p.script != mine?.script { put(.existing(p)) } else { try await install(p) }
    }

    private func install(_ p: CloudflareInstaller.Place) async throws {
        doing = String(localized: "Making the server…")
        let i = try installer(), pasted = access?.pasted
        // 32 random bytes; the server gives its keys only for this
        let secret = DrimeOAuth.random(32)
        Keychain.set(nil, for: Self.keysKey)
        Keychain.set(secret, for: Self.secretKey)
        _ = try await i.install(p, secret: secret) { @MainActor s in
            var s = s
            s.pasted = pasted
            self.setup = s
        }
        await release()
        try await reach()
    }

    /// Waits for the address, then swaps the setup secret for the server's keys.
    private func reach() async throws {
        guard let s = setup, s.step == .address else { return }
        guard let secret = Keychain.get(Self.secretKey) else {
            setup?.step = .cloudflare
            throw CloudflareFailure(text: String(localized: "The setup has to start again; nothing is lost."))
        }
        doing = String(localized: "Waiting for the server… A new address can take a few minutes. You can keep using the app.")
        let w = wait(), server = AgentWorker(base: s.base)
        try await w.ready(s.base, s.setupID)
        let k = try await w.keys({ try await server.setUp(secret) }, refused: { ["wrong_secret", "no_setup_secret"].contains(($0 as? AgentWorker.Failure)?.code ?? "") },
                                 unheard: AgentWorker.unheard)
        try Task.checkCancellation()   // disconnected meanwhile: no keys are kept
        guard AgentWorker.address(k.mcp_url)?.host == s.base.host else { throw CloudflareFailure(text: String(localized: "The server sent an unexpected reply.")) }
        let keys = AgentKeys(access: k.access_key, manage: k.manage_key, url: k.mcp_url)
        Keychain.set(String(data: try JSONEncoder().encode(keys), encoding: .utf8), for: Self.keysKey)
        canAllow = (try? await server.info())?.drime_sign_in == true
        if k.had_signin == true { say(AgentAccess.forgotten) }
        setup?.step = .drime
        Keychain.set(nil, for: Self.secretKey)
        Haptics.success()
    }

    /// Update or remove the connected server.
    private func existing(_ purpose: Purpose) async throws {
        guard let link = AgentCenter.shared.link, let account = link.account else { return }
        guard await AgentCenter.shared.stillConnected() else {
            throw CloudflareFailure(text: String(localized: "This iPhone is no longer connected to this server, and another phone may use it. Join again with that phone’s code, or remove the server from this iPhone."))
        }
        let i = try installer()
        switch try await i.find(link.base, account: account) {
        case .otherAccount: throw CloudflareFailure(text: String(localized: "The server is in another Cloudflare account. Sign in to that one."))
        case .foreign: throw CloudflareFailure(text: String(localized: "The Worker at this address is not the one the app made. The app does not touch it."))
        case .gone:
            guard purpose == .remove else { throw CloudflareFailure(text: String(localized: "The server is no longer in your Cloudflare account. Remove it here, then set it up again.")) }
            await removed()
        case .here(let p):
            if purpose == .remove { put(.remove(p)) } else { try await update(p, i, link) }
        }
    }

    private func update(_ p: CloudflareInstaller.Place, _ i: CloudflareInstaller, _ link: AgentLink) async throws {
        doing = String(localized: "Updating the server…")
        let id = try await i.update(p), hint = tokenHint
        await release()
        do {
            try await wait().ready(link.base, id)
            say(String(localized: "The server is up to date. Your assistants stay connected."), hint)
        } catch let e as CloudflareFailure where e.kind == .busy {
            say(String(localized: "The new version is uploaded. It can take a few minutes until the server uses it."), hint)
        }
        finished += 1
        Haptics.success()
    }

    private func remove(_ p: CloudflareInstaller.Place) async throws {
        let i = try installer(), center = AgentCenter.shared
        // while it is still there, it ends its own sign-in at Drime; if that fails, the user is told where to do it
        var revoked: Bool?
        if let link = center.link, link.signIn == true, let k = center.keys { revoked = (try? await AgentWorker(base: link.base).disconnect(k))?.revoked }
        try await i.api.delete(p.account, p.script)
        await removed(revoked)
    }

    /// Its keys, its access to Drime and all links went with the server.
    private func removed(_ revoked: Bool? = nil) async {
        let hint = tokenHint
        let r = await AgentCenter.shared.disconnect(serverGone: true, revoked: revoked)
        say(String(localized: "The server is removed."), r.problem, r.rest, hint)
        finished += 1
        Haptics.success()
    }

    private var tokenHint: String? {
        access?.pasted == true ? String(localized: "You can delete the Cloudflare token too, under My Profile, API Tokens.") : nil
    }
    private func say(_ parts: String?...) { said = parts.compactMap { $0 }.joined(separator: " ") }
}
