import Photos
import SwiftUI

/// The connection to the user's own Worker (its keys are in the Keychain).
struct AgentLink: Codable, Sendable, Equatable {
    var base: URL
    /// The agent folder in Drime
    var folder: Int64
    /// The Cloudflare account, if the app made the server itself. nil: made by hand
    var account: String?
    /// The server has its own sign-in at Drime. nil or false: a token made by hand
    var signIn: Bool?
    var host: String { base.host ?? "" }
}

/// AI Assistants: off until the owner sets one of the two ways up. The iPhone decides everything – agents only ask.
/// Rules live in Foundation-only files (`AgentApply`, `AgentCatalog`, `AgentTools`, `MCPCore`), tested by scripts/check-mcp.swift.
@MainActor @Observable
final class AgentCenter {
    static let shared = AgentCenter()
    private static let d = UserDefaults.standard

    /// Was it ever set up? Until then nothing here is loaded, at the start or later.
    static var inUse: Bool { d.bool(forKey: "agents.used") }

    // MARK: Switches

    /// The owner said that assistants may read the library. Asked before the first way in is opened; who had one before the
    /// question existed opened it by hand. Over as soon as no way in is left: then the next one asks again.
    private(set) var allowed: Bool = UserDefaults.standard.object(forKey: "agents.allowed") as? Bool
        ?? (UserDefaults.standard.bool(forKey: "agents.server") || UserDefaults.standard.data(forKey: "agents.link") != nil)
    func allow() { allowed = true; Self.d.set(true, forKey: "agents.allowed") }
    private func closed() {
        guard !serverWanted, link == nil else { return }
        allowed = false; Self.d.set(false, forKey: "agents.allowed")
    }

    var allowChanges = UserDefaults.standard.bool(forKey: "agents.allowChanges") { didSet { switched("agents.allowChanges", allowChanges, oldValue) } }
    var sharePeople = UserDefaults.standard.bool(forKey: "agents.sharePeople") { didSet { switched("agents.sharePeople", sharePeople, oldValue) } }
    var shareLocations = UserDefaults.standard.bool(forKey: "agents.shareLocations") { didSet { switched("agents.shareLocations", shareLocations, oldValue) } }
    /// How many of the newest items get a small picture in Drime (only for a Worker)
    var pictures = UserDefaults.standard.object(forKey: "agents.pictures") as? Int ?? 0 {
        didSet {
            guard pictures != oldValue else { return }
            Self.d.set(pictures, forKey: "agents.pictures")
            exportSoon(urgent: pictures < oldValue)
        }
    }
    /// Assistants may download the files themselves
    var shareOriginals = UserDefaults.standard.bool(forKey: "agents.shareOriginals") { didSet { switched("agents.shareOriginals", shareOriginals, oldValue) } }
    private func switched(_ key: String, _ on: Bool, _ was: Bool) {
        guard on != was else { return }
        Self.d.set(on, forKey: key)
        if !on { endLinks() }
        exportSoon(urgent: !on)
    }
    private var sharing: AgentSharing { AgentSharing(changes: allowChanges, people: sharePeople, locations: shareLocations, pictures: link == nil ? 0 : pictures, originals: shareOriginals) }

    // MARK: State

    private(set) var state = AgentState()
    @ObservationIgnored private var applier: AgentApplier!
    private let library = AgentLibraryAdapter()
    private let disk = DispatchQueue(label: "fotos.agents.state", qos: .utility)

    nonisolated private static let folder: URL = {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Drime/agent", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    nonisolated private static var stateFile: URL { folder.appendingPathComponent("state.json") }
    nonisolated private static var exportedFile: URL { folder.appendingPathComponent("exported.bin") }

    /// Shows a short message in the app
    @ObservationIgnored private var tell: ((String) -> Void)?

    var requests: [AgentRequest] { state.requests }
    var history: [AgentBatch] { state.batches.reversed() }

    private init() {
        if let data = try? Data(contentsOf: Self.stateFile) {
            if let s = try? JSONDecoder().decode(AgentState.self, from: data) { state = s }
            else { try? FileManager.default.moveItem(at: Self.stateFile, to: Self.folder.appendingPathComponent("state-\(Int(Date().timeIntervalSince1970)).bad")) }
        }
        link = Self.d.data(forKey: "agents.link").flatMap { try? JSONDecoder().decode(AgentLink.self, from: $0) }
        applier = AgentApplier(state: state, library: library) { [weak self] s in self?.keep(s) }
        NotificationCenter.default.addObserver(forName: .albumsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.albumsEpoch += 1 }
        }
    }

    private func keep(_ s: AgentState) {
        state = s
        let file = Self.stateFile
        disk.async { if let d = try? AgentCoding.encode(s) { try? d.write(to: file, options: .atomic) } }
    }

    /// Changes come from two sides (in-app server, Drime): one after the other.
    @ObservationIgnored private var last: Task<Void, Never>?
    private func exclusive<T: Sendable>(_ work: @escaping @MainActor () async -> T) async -> T {
        let before = last
        let mine = Task { @MainActor in await before?.value; return await work() }
        last = Task { _ = await mine.value }
        return await mine.value
    }

    // MARK: Library for agents

    @ObservationIgnored private var albumsEpoch = 0
    @ObservationIgnored private var cached: (value: AgentSnapshot, library: [Int], details: [Int], at: Date)?
    @ObservationIgnored private var reading: Task<Void, Never>?

    private var libraryKey: [Int] {
        [PhotoIndex.shared.version, albumsEpoch, sharePeople ? 1 : 0, shareLocations ? 1 : 0, allowChanges ? 1 : 0, shareOriginals ? 1 : 0, link == nil ? 0 : pictures]
    }
    private var detailsKey: [Int] { [Ledger.shared.revision, VisionStore.shared.revision, FaceStore.shared.revision] }

    /// `exact`: nothing may be missing (export). Else analysis and backup, which go on all the time, may be a minute behind.
    func snapshot(exact: Bool = false) async -> AgentSnapshot? {
        guard PhotoIndex.shared.ready else { return nil }
        await library.settle()
        while let r = reading { await r.value }
        if let c = cached, c.library == libraryKey, c.details == detailsKey || (!exact && Date().timeIntervalSince(c.at) < 60) {
            return withoutHidden(c.value)
        }
        let work = Task { @MainActor in
            let lib = libraryKey, det = detailsKey, share = sharing
            // Taken before reading: whatever is applied from now on gets a higher number, so no index claims to have it.
            let generation = max(Int64(Date().timeIntervalSince1970), state.generation + 1)
            applier.edit { $0.generation = generation }
            var s = await AgentCatalogReader.read(share)
            s.generation = generation
            s.written = AgentTime.iso(Date())
            s.storage = await AgentCatalogReader.storage()
            cached = (s, lib, det, Date())
            reading = nil   // here, not after waiting: others wait for it too
        }
        reading = work
        await work.value
        return cached.map { withoutHidden($0.value) }
    }

    /// Hidden a moment ago, before the index knows.
    private func withoutHidden(_ s: AgentSnapshot) -> AgentSnapshot {
        s.without(Set(Ledger.shared.extras.lazy.filter { $0.value.hidden == true }.map(\.key)))
    }

    func picture(_ item: String, edge: CGFloat, limit: Int) async -> Data? {
        // larger than the preview only for items on this iPhone
        let size: ImmichClient.Size = edge > 1_100 && PhotoIndex.shared.item(item)?.isLocal == true ? .fullsize : .preview
        guard library.exists(item), let img = await MediaSource.shared.image(item, size) else { return nil }
        let d = await Task.detached(priority: .utility) { AgentPicture.jpeg(img, edge: edge, limit: limit) }.value
        return library.exists(item) ? d : nil
    }

    // MARK: Files

    @ObservationIgnored private let originals = AgentOriginals()

    fileprivate func offer(_ item: String, original: Bool) async -> AgentOffer {
        guard shareOriginals, library.exists(item), let it = PhotoIndex.shared.item(item) else { return .missing }
        if !it.isLocal, Connectivity.shared.serverOffline { return .refused("Only Drime has this item, and the iPhone cannot reach Drime right now.") }
        let stored = it.isLocal ? nil : AgentCatalogReader.stored(it, Ledger.shared.record(asset: item), Ledger.shared.cloud, fresh: true)
        let o = await Task.detached(priority: .userInitiated) { AgentOriginals.offer(it, stored, original: original) }.value
        return shareOriginals && library.exists(item) ? o : .missing
    }

    fileprivate func makeLink(_ w: AgentFileWish, name: String) async -> String? {
        guard let core, shareOriginals else { return nil }
        return await core.link(w, name: name)
    }

    /// For a download: checked before and after, because loading can take a while.
    private func file(_ w: AgentFileWish) async -> AgentFile {
        guard shareOriginals, library.exists(w.item) else { return .gone }
        let place = shareLocations
        let f = await originals.file(w, place: place)
        return shareOriginals && place == shareLocations && library.exists(w.item) ? f : .gone
    }

    /// All download links stop, in the app and at the Worker.
    private func endLinks() {
        originals.clear()
        if let core { Task { await core.endLinks() } }
        guard link != nil else { return }
        linksEnd = Date()
        Task { await endWorkerLinks() }
    }

    /// Tried again with every sync until the links would have run out anyway.
    private var linksEnd: Date? {
        get { Self.d.object(forKey: "agents.linksEnd") as? Date }
        set { Self.d.set(newValue, forKey: "agents.linksEnd") }
    }
    private func endWorkerLinks() async {
        guard let since = linksEnd else { return }
        guard let link, let k = keys, Date().timeIntervalSince(since) < AgentLinks.life + 60 else { linksEnd = nil; return }
        if (try? await AgentWorker(base: link.base).endLinks(k)) != nil, linksEnd == since { linksEnd = nil }
    }

    // MARK: Changes

    fileprivate func applyNow(_ ops: [AgentOp], note: String?, client: String?) async -> AgentBatch? {
        guard allowChanges else { return nil }
        let id = "chg_" + AgentKey.random("").prefix(24)
        let c = AgentChange(id: id, created: nil, base: state.generation, client: client.map { AgentText.line($0, 60) },
                            note: note.map { AgentText.line($0, 300) }, ops: ops)
        _ = await exclusive { [self] in await apply([c]) }
        exportSoon(urgent: false, now: true)
        return state.batch(id)
    }

    private func apply(_ l: [AgentChange]) async -> Bool {
        await library.settle()
        let before = state.requests.count
        let ok = await applier.apply(l)
        await library.settle()
        if state.requests.count > before { tell?(String(localized: "An AI assistant is waiting for your answer")) }
        return ok
    }

    func undo(_ b: AgentBatch) async {
        let n = await exclusive { [self] in
            await library.settle()
            let n = await applier.undo(b.id)
            await library.settle()
            return n
        }
        if n > 0 { Haptics.success() } else {
            Haptics.warning()
            // still there: iOS or the owner said no to taking it back
            if state.batch(b.id)?.canUndo != true { tell?(String(localized: "Nothing to undo: it was changed again since.")) }
        }
        exportSoon(urgent: false, now: true)
    }

    // MARK: Proposals

    /// The items of a proposal that are still there.
    func items(of r: AgentRequest) -> [String] { r.items.filter(library.exists) }

    func decline(_ r: AgentRequest) {
        applier.resolve(r, applied: 0, declined: true)
        exportSoon(urgent: false, now: true)
    }

    /// `text`: what to tell the owner. `resolved`: the proposal is dealt with and gone, so there is nothing left to tap.
    struct Answer {
        var text: String?
        var resolved: Bool
        static let done = Answer(text: nil, resolved: true)
        static func open(_ text: String) -> Answer { Answer(text: text, resolved: false) }
    }

    /// Does what was proposed, for the items the owner left selected, on the app's usual ways (iOS asks before it deletes).
    func confirm(_ r: AgentRequest, _ chosen: [String]) async -> Answer {
        await exclusive { [self] in
            guard state.requests.contains(where: { $0.id == r.id }) else { return .done }
            let allowed = Set(r.items)
            let ids = chosen.filter { allowed.contains($0) && library.exists($0) }
            @MainActor func done(_ n: Int) { applier.resolve(r, applied: n, kept: r.items.count - n); exportSoon(urgent: n > 0, now: true) }
            switch r.kind {
            case "delete_items":
                guard !ids.isEmpty else { done(0); return .done }
                do { try await ImmichClient.shared.trash(ids) }
                catch Actions.DeleteFailure.disconnected { return .open(String(localized: "Connect Drime before deleting backed-up items.")) }
                catch Actions.DeleteFailure.unconfirmed(let removedLocal) {
                    guard removedLocal else { return .open(String(localized: "Couldn’t confirm deletion. Check Drime Trash and try again.")) }
                    done(ids.count)
                    return Answer(text: String(localized: "iPhone copies moved to Recently Deleted. Check Drime Trash separately."), resolved: true)
                } catch { return .open(String(localized: "Deletion cancelled or unavailable.")) }
                done(ids.count)
                return .done
            case "free_up":
                guard PhotoAccess.full else { return .open(FreeUp.needsAll) }
                guard !FreeUp.shared.removing, FreeUp.shared.phase != .checking else {
                    return .open(String(localized: "Free Up Space is already running. Try again once it finishes."))
                }
                guard let plan = await freePlan(ids) else { return .open(String(localized: "None of these items can be freed: they have to be backed up and unchanged.")) }
                guard !FreeUp.shared.removing, FreeUp.shared.phase != .checking else {
                    return .open(String(localized: "Free Up Space is already running. Try again once it finishes."))
                }
                await FreeUp.shared.delete(plan)
                guard case .done(let n, _) = FreeUp.shared.phase, n > 0 else { return .open(String(localized: "Nothing was removed from the iPhone.")) }
                done(n)
                return .done
            case "delete_album":
                guard let a = r.album, let currentName = library.albumName(a) else { applier.resolve(r, applied: 0, kept: 1); return .done }
                if let expected = r.albumName, currentName != expected {
                    applier.resolve(r, applied: 0, kept: 1)
                    return Answer(text: String(localized: "The album was renamed since this request was made."), resolved: true)
                }
                do { try await ImmichClient.shared.deleteAlbum(a) } catch { return .open(String(localized: "The album was not deleted.")) }
                AlbumActions.changed()
                applier.resolve(r, applied: 1)
                exportSoon(urgent: false, now: true)
                return .done
            default:
                decline(r); return .done
            }
        }
    }

    /// The same conditions as Free Up Space itself, for chosen items.
    private func freePlan(_ ids: [String]) async -> FreeUp.Plan? {
        var records: [String: Double] = [:]
        for id in ids {
            guard let r = Ledger.shared.record(asset: id), !r.freed, r.alternateOnly != true, !Ledger.shared.isStandIn(r.localID),
                  !Ledger.shared.isHidden(r), !SaveToDevice.isResting(r) else { continue }
            records[r.localID] = r.modified
        }
        guard !records.isEmpty else { return nil }
        let known = records
        let found = await Task.detached(priority: .userInitiated) { () -> [PHAsset] in
            var ok: [PHAsset] = []
            PHAsset.fetchAssets(withLocalIdentifiers: Array(known.keys), options: PhotoIndex.fetchOptions(hidden: false)).enumerateObjects { a, _, _ in
                guard let m = known[a.localIdentifier], (a.modificationDate?.timeIntervalSince1970 ?? 0) <= m + 1,
                      FreeUp.complete(a, PHAssetResource.assetResources(for: a)) else { return }
                ok.append(a)
            }
            return ok
        }.value
        return found.isEmpty ? nil : FreeUp.Plan(assets: found, bytes: await FreeUp.total(of: found))
    }

    // MARK: In-app server

    private(set) var server: AgentServer.Status = .off
    private(set) var serverWanted = UserDefaults.standard.bool(forKey: "agents.server")
    private(set) var serverKey = Keychain.get("agents.server.key") ?? ""
    @ObservationIgnored private var running: AgentServer?
    @ObservationIgnored private var core: MCPCore?

    func setServer(_ on: Bool) {
        guard !on || allowed else { return }
        serverWanted = on
        Self.d.set(on, forKey: "agents.server")
        if on {
            Self.d.set(true, forKey: "agents.used")
            adoptAccount()
            if serverKey.isEmpty { newServerKey() }
        } else { closed() }
        updateServer()
    }

    func newServerKey() {
        serverKey = AgentKey.random("hrl_")
        Keychain.set(serverKey, for: "agents.server.key")
        let key = serverKey
        originals.clear()
        if let core { Task { await core.change(key: key) } }
    }

    private var rights: AgentAllowed { AgentAllowed(changes: allowChanges, originals: shareOriginals) }
    @ObservationIgnored private var cleaned = false

    /// Listens only while wanted and the app is not in the background.
    private func updateServer() {
        let want = serverWanted && UIApplication.shared.applicationState != .background
        guard want else {
            running?.stop(); running = nil; core = nil; server = .off
            originals.clear()   // their links are gone with the server
            return
        }
        guard running == nil else { return }
        guard let url = Bundle.main.url(forResource: "agent-tools", withExtension: "json"), let data = try? Data(contentsOf: url), let set = AgentToolSet(data) else {
            server = .failed(String(localized: "The server could not be started.")); return
        }
        if !cleaned {
            cleaned = true
            AgentOriginals.removeLeftovers()
        }
        let tools = AgentTools(host: AgentAppHost())
        let c = MCPCore(tools: set, version: AppInfo.version, port: Int(AgentConfig.port), key: serverKey,
                        allowed: { await AgentCenter.shared.rights },
                        run: { tool, arguments, caller in await AgentServerScreen.request(); return await tools.run(tool, arguments, caller) },
                        file: { wish in await AgentCenter.shared.file(wish) })
        let made = AgentServer(core: c, port: AgentConfig.port) { status in
            Task { @MainActor in
                let me = AgentCenter.shared
                guard me.running != nil else { return }   // stopped meanwhile
                me.server = status
                if case .failed = status { me.running = nil; me.core = nil }
            }
        }
        core = c; running = made; server = .starting
        made.start()
    }

    // MARK: Worker

    private(set) var link: AgentLink? {
        didSet { Self.d.set(link.flatMap { try? JSONEncoder().encode($0) }, forKey: "agents.link") }
    }
    private(set) var keys: AgentKeys? = AgentKeys.load()

    /// Steps after the owner confirmed the host: keys for the setup secret, then the way into Drime. Neither the
    /// secret nor a token is kept here. Returns what is left to do in Drime, if anything.
    func connect(_ w: AgentWorker, secret: String, drime: AgentDrimeAccess) async throws -> String? {
        guard DrimeAPI.shared.isConnected else { throw AgentWorker.Failure(text: String(localized: "Connect Drime first.")) }
        adoptAccount()
        let k = try await w.setUp(secret)
        let keys = AgentKeys(access: k.access_key, manage: k.manage_key, url: k.mcp_url)
        guard AgentWorker.address(k.mcp_url)?.host == w.base.host else { throw AgentWorker.Failure(text: String(localized: "The server sent an unexpected reply.")) }
        do { try await attach(w, keys: keys, drime: drime, account: nil) } catch {
            _ = try? await w.disconnect(keys)
            throw error
        }
        return k.had_signin == true ? AgentAccess.forgotten : nil
    }

    /// Gives a server that has its keys the folder and a way into Drime. Can be repeated: nothing is stored here before it worked.
    func attach(_ w: AgentWorker, keys: AgentKeys, drime: AgentDrimeAccess, account: String?) async throws {
        guard DrimeAPI.shared.isConnected else { throw AgentWorker.Failure(text: String(localized: "Connect Drime first.")) }
        adoptAccount()
        let folder = try await AgentDrive.ownFolder()
        try await AgentDrive(folder: folder).prepare()
        let done: AgentWorker.Connected, signIn: Bool
        switch drime {
        case .token(let t): done = try await w.connect(token: t, folder: folder.id, keys); signIn = false
        case .allow(let ask):
            let consent = try await ask()
            // what Drime gave works once: iOS should let the app hear the answer
            let time = BackgroundTime.begin("agent-connect")
            defer { time.end() }
            let allowFallback = !(link?.base == w.base && link?.signIn == true && !serverSignedOut)
            done = try await w.connect(consent: consent, folder: folder.id, keys, allowFallback: allowFallback); signIn = true
        }
        guard done.connected else { throw AgentWorker.Failure(text: String(localized: "The server sent an unexpected reply.")) }
        keys.save()
        self.keys = keys
        Self.d.set(true, forKey: "agents.used")
        if link?.base != w.base || link?.folder != folder.id { Self.d.removeObject(forKey: "agents.fingerprint"); Self.d.removeObject(forKey: "agents.lastExport") }
        link = AgentLink(base: w.base, folder: folder.id, account: account, signIn: signIn)
        serverSignedOut = false
        Self.d.set(Date(), forKey: "agents.renewed")
        exportSoon(urgent: false, now: true)
        poll()
    }

    /// The connected server gets a (new) sign-in of its own at Drime. Its keys stay, and so do the assistants.
    func allowServer() async throws {
        guard let link, let k = keys else { return }
        let w = AgentWorker(base: link.base)
        guard try await w.info().drime_sign_in == true else {
            throw AgentWorker.Failure(text: String(localized: "This server is too old for that. Update it first, or connect it with a Drime token."))
        }
        try await attach(w, keys: k, drime: .allow { try await ServerSignIn.run() }, account: link.account)
    }

    /// Drime has ended the server's sign-in: assistants get nothing until the user allows it again.
    private(set) var serverSignedOut = UserDefaults.standard.bool(forKey: "agents.serverSignedOut") {
        didSet { Self.d.set(serverSignedOut, forKey: "agents.serverSignedOut") }
    }

    private func note(_ s: AgentWorker.Status, _ asked: AgentLink) {
        guard link == asked else { return }
        let out = s.signed_out == true
        if serverSignedOut != out { serverSignedOut = out }
        if s.connected, (link?.signIn == true) != (s.sign_in == true) { link?.signIn = s.sign_in == true }
    }

    /// Once a day, when the app is open anyway.
    private func keepSignIn() {
        guard let link, link.signIn == true, !serverSignedOut, let k = keys,
              AgentAccess.due(last: Self.d.object(forKey: "agents.renewed") as? Date, now: Date()) else { return }
        Self.d.set(Date(), forKey: "agents.renewed")
        Task { if let s = try? await AgentWorker(base: link.base).renew(k) { note(s, link) } }
    }

    /// A new key; the old one stops at once.
    func rotate() async throws {
        guard let link, let k = keys else { return }
        let r = try await AgentWorker(base: link.base).rotate(k)
        guard AgentWorker.address(r.mcp_url)?.host == link.host else { throw AgentWorker.Failure(text: String(localized: "The server sent an unexpected reply.")) }
        let new = AgentKeys(access: r.access_key, manage: k.manage, url: r.mcp_url)
        new.save(); keys = new
    }

    /// When an assistant last asked the Worker. nil: never, or not reachable.
    func lastUsed() async -> Date? {
        guard let link, let k = keys, let s = try? await AgentWorker(base: link.base).status(k) else { return nil }
        note(s, link)
        guard let t = s.last_used else { return nil }
        let f = ISO8601DateFormatter()
        if let d = f.date(from: t) { return d }
        f.formatOptions.insert(.withFractionalSeconds)
        return f.date(from: t)
    }

    /// Ends the connection and moves the exported files to Drime's trash. Returns what could not be done, and what is left for
    /// the user to do in Drime. `serverGone`: it was removed from Cloudflare, there is nothing left to tell it; `revoked`: it
    /// had ended its sign-in before.
    func disconnect(serverGone: Bool = false, revoked: Bool? = nil) async -> (problem: String?, rest: String?) {
        guard let link else { return (nil, nil) }
        let signIn = link.signIn == true
        var ended = revoked, told = true
        syncing?.cancel(); await syncing?.value
        var problems: [String] = []
        if !serverGone, let k = keys {
            do { ended = try await AgentWorker(base: link.base).disconnect(k).revoked }
            catch { told = false; problems.append(AgentAccess.unreachable(signIn: signIn)) }
        }
        do {
            let f = try await DrimeAPI.shared.entry(link.folder)
            try await AgentDrive(folder: f).removeAll()
        } catch { problems.append(String(localized: "The list in Drime could not be removed. Delete the folder “AI Assistants” there.")) }
        forget()
        return (problems.isEmpty ? nil : problems.joined(separator: " "), told ? AgentAccess.rest(signIn: signIn, revoked: ended) : nil)
    }

    private func forget() {
        polling?.cancel(); polling = nil
        AgentKeys.remove(); keys = nil; link = nil
        closed()
        for k in ["agents.fingerprint", "agents.lastExport", "agents.due", "agents.urgent", "agents.linksEnd", "agents.renewed"] { Self.d.removeObject(forKey: k) }
        exported = nil; serverSignedOut = false
        try? FileManager.default.removeItem(at: Self.exportedFile)
    }

    // MARK: Account

    /// History and proposals belong to one Drime account.
    private func adoptAccount() {
        let id = DrimeAccountStore.account.map { String($0.id) }
        guard state.account != id else { return }
        if state.account != nil {
            applier.edit { let g = $0.generation; $0 = AgentState(); $0.generation = g }
        }
        applier.edit { $0.account = id }
    }

    /// Drime was disconnected in the app: every way in is closed. The Drime token is gone by then, so files already
    /// exported stay in that account's Drive.
    static func signedOut() {
        AgentCloudflare.shared.signedOut()   // a setup can be half done before anything is in use
        guard inUse else { return }
        let me = shared
        me.setServer(false)
        me.serverKey = ""; Keychain.set(nil, for: "agents.server.key")
        me.syncing?.cancel()
        if let link = me.link, let k = me.keys { Task { _ = try? await AgentWorker(base: link.base).disconnect(k) } }
        me.forget()
        me.allowChanges = false; me.sharePeople = false; me.shareLocations = false; me.shareOriginals = false; me.pictures = 0
        me.applier.edit { let g = $0.generation; $0 = AgentState(); $0.generation = g }
        me.cached = nil
        d.set(false, forKey: "agents.used")
    }

    // MARK: Sync with Drime

    private(set) var syncError: String?
    private(set) var lastExport = UserDefaults.standard.object(forKey: "agents.lastExport") as? Date
    var isSyncing: Bool { syncing != nil }
    private var syncing: Task<Void, Never>?
    @ObservationIgnored private var waiting: Task<Void, Never>?
    @ObservationIgnored private var polling: Task<Void, Never>?
    /// Export although the usual time is not up …
    private var due: Bool { get { Self.d.bool(forKey: "agents.due") } set { Self.d.set(newValue, forKey: "agents.due") } }
    /// … and on any network: something has to leave the catalogue. Counts up, so a new reason during an export is not lost.
    private var urgent: Int { get { Self.d.integer(forKey: "agents.urgent") } set { Self.d.set(newValue, forKey: "agents.urgent") } }

    static let every: TimeInterval = 3 * 3600
    static let everyLeaving: TimeInterval = 30 * 60

    static func peopleErased() {
        AgentLibraryAdapter.forgetPeople()
        if inUse { shared.exportSoon(urgent: true) }
    }

    /// `now`: do not wait for the usual time. `urgent`: nor for Wi-Fi.
    private func exportSoon(urgent u: Bool, now: Bool = false) {
        guard link != nil else { return }
        if u { urgent += 1 }
        if u || now { due = true }
        kick(after: 8)
    }

    private func kick(after seconds: Double) {
        guard link != nil else { return }
        waiting?.cancel()
        waiting = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.sync(interval: Self.every)
        }
    }

    private func sync(interval: TimeInterval) {
        guard link != nil else { return }
        guard syncing == nil else { waiting?.cancel(); kick(after: 30); return }
        syncing = Task { [weak self] in
            await self?.run(interval: interval)
            self?.syncing = nil
        }
    }

    private func run(interval: TimeInterval) async {
        let net = Connectivity.shared
        guard allowed, let link, DrimeAPI.shared.isConnected, PhotoIndex.shared.ready, net.checked, !net.serverOffline else { return }
        keepSignIn()
        do {
            let folder = try await DrimeAPI.shared.entry(link.folder)
            await endWorkerLinks()
            var drive = AgentDrive(folder: folder, anyNetwork: true)
            let finished = try await takeChanges(drive)
            if state.resultsDirty == true {
                applier.edit { $0.resultsDirty = nil }
                do { try await drive.write(results: state.results()) }
                catch { applier.edit { $0.resultsDirty = true }; throw error }
            }
            // the backup's own rule for mobile data and metered networks
            let free = net.onWiFi && !net.expensive && !net.constrained || (!BackupEngine.shared.wifiOnly && !net.constrained)
            let age = lastExport.map { Date().timeIntervalSince($0) } ?? .infinity, hurry = urgent
            // an agent at work makes many small changes: the catalogue follows every few minutes, not after each
            if hurry > 0 || (free && (age >= interval || (due && age >= 120))) {
                due = false
                drive.anyNetwork = hurry > 0
                do { try await export(drive, pictures: free) } catch { due = true; throw error }
                if urgent == hurry { urgent = 0 }
            }
            try await drive.trash(finished)
            syncError = nil
            await checkGone()
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            syncError = (error as? LocalizedError)?.errorDescription ?? String(localized: "Drime could not be reached.")
            Log.note("agents: sync failed (\(type(of: error)))")
        }
    }

    /// Applies what is waiting in Drime. Returns the files that are finished.
    private func takeChanges(_ drive: AgentDrive) async throws -> [Int64] {
        // Photos takes no changes while the iPhone is locked: that would only use up the tries
        guard UIApplication.shared.isProtectedDataAvailable else { return [] }
        let files = try await drive.changes()
        var finished: [Int64] = [], new: [(entry: Int64, change: AgentChange)] = []
        for f in files {
            if let id = AgentChange.id(fromFile: f.name), applier.isDone(id) { finished.append(f.id); continue }
            // a queue nobody cleared: the rest in the next round
            guard new.count < 500 else { break }
            switch try await drive.read(f) {
            case .failure(let r): applier.reject(r); finished.append(f.id)
            case .success(let c):
                if allowChanges { new.append((f.id, c)) }
                else { applier.refuse(c, "Changes are switched off in the app."); finished.append(f.id) }
            }
        }
        guard !new.isEmpty else { return finished }
        let list = new.map(\.change)
        _ = await exclusive { [self] in await apply(list) }
        due = true
        return finished + new.filter { applier.isDone($0.change.id) }.map(\.entry)
    }

    private func export(_ drive: AgentDrive, pictures: Bool) async throws {
        guard let s = await snapshot(exact: true) else { return }
        try Task.checkCancellation()
        let last = Self.d.string(forKey: "agents.fingerprint")
        let ids = s.items.map(\.id)
        let file = Self.exportedFile
        // From here on these may be in Drime; noted first, so an interrupted export is not forgotten.
        let marks = await Task.detached(priority: .utility) { () -> Set<UInt64> in
            let m = Set(ids.map(Self.mark))
            let d = m.withContiguous { Data(buffer: $0) }
            try? d.write(to: file, options: .atomic)
            return m
        }.value
        exported = marks
        let app = AppInfo.version
        let r = try await Task.detached(priority: .utility) { try await drive.export(s, app: app, last: last, newPictures: pictures) }.value
        Self.d.set(r.fingerprint, forKey: "agents.fingerprint")
        lastExport = Date(); Self.d.set(lastExport, forKey: "agents.lastExport")
        Log.note("agents: catalogue \(r.wrote ? "written" : "unchanged"), items=\(s.items.count)")
    }

    // MARK: Hidden or deleted since the export

    @ObservationIgnored private var exported: Set<UInt64>?
    nonisolated private static func mark(_ id: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in id.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return h
    }

    /// An exported item is no longer shown: the catalogue is written anew right away.
    private func checkGone() async {
        let index = PhotoIndex.shared
        guard link != nil, index.ready else { return }
        let items = index.items, extras = Ledger.shared.extras, file = Self.exportedFile
        var known = exported
        if known == nil {
            known = await Task.detached(priority: .utility) {
                (try? Data(contentsOf: file)).map { d in
                    d.withUnsafeBytes { p in Set((0..<p.count / 8).map { p.loadUnaligned(fromByteOffset: $0 * 8, as: UInt64.self) }) }
                }
            }.value
            exported = known
        }
        guard let known, !known.isEmpty else { return }
        let gone = await Task.detached(priority: .utility) { () -> Bool in
            var shown = Set<UInt64>(minimumCapacity: items.count)
            for (id, it) in items where !it.asset.isHidden && extras[id]?.hidden != true { shown.insert(Self.mark(id)) }
            return !known.isSubset(of: shown)
        }.value
        guard gone else { return }
        // counted once until the next export takes the new list
        exported = []
        if shareOriginals { endLinks() }
        exportSoon(urgent: true)
    }

    // MARK: Hooks

    /// The app came to the front (also at the start, a little later).
    static func appeared(_ tell: @escaping (String) -> Void) {
        #if DEBUG && targetEnvironment(simulator)
        if !inUse, ProcessInfo.processInfo.environment["HR_AGENTS_DEMO"] == "1" {
            d.set(true, forKey: "agents.used")
            Task { @MainActor in await PhotoIndex.shared.settled(); shared.demo() }
            return
        }
        #endif
        guard inUse else { return }
        Task { @MainActor in
            shared.tell = tell
            await PhotoIndex.shared.settled()
            try? await Task.sleep(for: .seconds(2))
            guard UIApplication.shared.applicationState != .background else { return }
            shared.adoptAccount()
            shared.updateServer()
            shared.poll()
        }
    }

    /// The library changed.
    static func libraryChanged() {
        guard inUse, shared.link != nil else { return }
        Task { await shared.checkGone() }
    }

    /// Looks for changes every few minutes while the app is open.
    private func poll() {
        guard link != nil, polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                self?.sync(interval: Self.every)
                try? await Task.sleep(for: .seconds(240))
            }
        }
    }

    static func left() {
        guard inUse else { return }
        let me = shared
        me.updateServer()
        me.polling?.cancel(); me.polling = nil
        me.waiting?.cancel()
        guard me.link != nil else { return }
        // a short while to write what is new; whatever is not finished is found again next time
        var id = UIBackgroundTaskIdentifier.invalid
        let end = { if id != .invalid { UIApplication.shared.endBackgroundTask(id); id = .invalid } }
        id = UIApplication.shared.beginBackgroundTask { me.syncing?.cancel(); end() }
        me.sync(interval: everyLeaving)
        Task { @MainActor in await me.syncing?.value; end() }
    }

    /// Background refresh (about 30 seconds): agents' changes are applied before the app is opened.
    static func refresh(seconds: Double) async {
        guard inUse, shared.link != nil else { return }
        await PhotoIndex.shared.settled()
        shared.sync(interval: every)
        let work = shared.syncing
        let limit = Task { try? await Task.sleep(for: .seconds(seconds)); if !Task.isCancelled { work?.cancel() } }
        await work?.value
        limit.cancel()
    }

    #if DEBUG
    /// Something to look at in the simulator (HR_AGENTS_DEMO): a proposal and two entries of the history.
    func demo() {
        let ids = Array(PhotoIndex.shared.items.values.filter { !$0.asset.isHidden }.map(\.asset.id).sorted().prefix(6))
        applier.edit { s in
            s = AgentState()
            var b = AgentBatch(id: "chg_demo000000000000001", received: Date(), client: "Claude", note: "Blurry or taken twice", count: 1)
            b.results = [AgentOpResult(op: "delete_items", status: .waiting)]
            s.batches.append(b)
            var c = AgentBatch(id: "chg_demo000000000000002", received: Date(), client: "Claude", note: "An album for the trip", count: 1)
            c.results = [AgentOpResult(op: "create_album", status: .applied, applied: 1)]
            s.batches.append(c)
            s.requests = [AgentRequest(change: b.id, index: 0, kind: "delete_items", items: ids, client: "Claude", note: b.note, received: Date())]
        }
    }
    #endif
}

private extension Set where Element == UInt64 {
    func withContiguous<R>(_ f: (UnsafeBufferPointer<UInt64>) -> R) -> R { Array(self).withUnsafeBufferPointer(f) }
}

/// The tools' view of the app.
struct AgentAppHost: AgentToolHost {
    func snapshot() async -> AgentSnapshot? { await AgentCenter.shared.snapshot() }
    func state() async -> AgentState { await AgentCenter.shared.state }
    func apply(_ ops: [AgentOp], note: String?, client: String?) async -> AgentBatch? { await AgentCenter.shared.applyNow(ops, note: note, client: client) }
    func picture(_ item: String, edge: Int) async -> Data? { await AgentCenter.shared.picture(item, edge: CGFloat(edge), limit: 650_000) }
    func offer(_ item: String, original: Bool) async -> AgentOffer { await AgentCenter.shared.offer(item, original: original) }
    func link(_ wish: AgentFileWish, name: String) async -> String? { await AgentCenter.shared.makeLink(wish, name: name) }
}
