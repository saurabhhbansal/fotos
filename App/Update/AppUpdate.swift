#if !APPSTORE
import CryptoKit
import SwiftUI
import UserNotifications

/// Fotos brings itself up to date: it fetches the new version from the project's releases, compares it with GitHub's checksum, signs it with the
/// owner's own certificate (`AppRepack`) and hands it to iOS. iOS asks before it installs; that tap nobody can take away.
///
/// The installed app decides ID, rights and app group (`InstalledApp`), so an update always lands on the app that is there, with everything in it.
/// Where that can't be, nothing is installed. An app from AltStore or SideStore is renewed by them: they get the file's address instead.
@MainActor @Observable
final class AppUpdate {
    static let shared = AppUpdate()

    enum Phase: Equatable { case idle, downloading(Double), preparing(Double), ready, installing(Step) }
    enum Step: Equatable { case asking, sending, closing }
    /// How this app can be updated
    enum Way: Equatable { case certificate, store, none }

    private(set) var phase = Phase.idle
    private(set) var problem: String?
    private(set) var certificate: UpdateCertificate?
    /// What stands in the way of the certificate, if anything does
    private(set) var certificateProblem: AppRepack.Problem?
    private(set) var file: UpdateFile?

    /// The notification was tapped: the page opens (`RootView`)
    var asked = false

    /// "Automatic Updates": fetched and signed by itself, on Wi-Fi
    var auto = UserDefaults.standard.bool(forKey: "update.auto") {
        didSet { UserDefaults.standard.set(auto, forKey: "update.auto"); if auto { prepareQuietly() } }
    }

    @ObservationIgnored let installed = InstalledApp(Bundle.main.bundleURL)
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var server: InstallServer?
    @ObservationIgnored private var time: BackgroundTime?

    nonisolated static let folder: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("app-update", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    nonisolated private static let signed = folder.appendingPathComponent("signed.ipa"), loaded = folder.appendingPathComponent("loaded.ipa")
    private static let fileKey = "update.file", readyKey = "update.ready", tryKey = "update.try"

    private init() {
        #if DEBUG && targetEnvironment(simulator)
        if let s = Self.sample { show(s); return }
        #endif
        file = UserDefaults.standard.data(forKey: Self.fileKey).flatMap { try? JSONDecoder().decode(UpdateFile.self, from: $0) }
        certificate = UpdateCertificate.load()
        examine()
        settle()
    }

    var way: Way {
        #if DEBUG && targetEnvironment(simulator)
        if let s = Self.sample { return s == "store" ? .store : .certificate }
        #endif
        guard let installed else { return .none }
        return installed.fromStore ? .store : .certificate
    }
    var newer: AppVersion? { UpdateCheck.shared.newer }
    /// The file belongs to the version that is offered
    var canFetch: Bool { file != nil && newer != nil && file?.version == newer?.tag }
    var canSign: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if let s = Self.sample { return !["store", "bare"].contains(s) }
        #endif
        return way == .certificate && certificate != nil && certificateProblem == nil
    }
    /// Until when updates can be signed: the certificate and the profile both count
    var lasts: Date? { [certificate?.certificate?.until, profile?.until].compactMap { $0 }.min() }
    var busy: Bool { switch phase { case .idle, .ready: false; default: true } }

    // MARK: What there is

    /// `UpdateCheck` has asked GitHub
    func found(_ f: UpdateFile?) {
        if f != file, !busy {
            file = f
            UserDefaults.standard.set(f.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.fileKey)
            if UserDefaults.standard.string(forKey: Self.readyKey) != f?.sha256 { forgetSigned() }
        }
        if auto { prepareQuietly() }
    }

    /// At the start: after an update nothing of it is needed any more, and one that did not go in is not kept quiet about.
    private func settle() {
        let d = UserDefaults.standard
        if let tried = d.string(forKey: Self.tryKey).flatMap(AppVersion.init), let mine = AppInfo.current {
            d.removeObject(forKey: Self.tryKey)
            if mine < tried {
                problem = "iOS didn’t install the update. Your library is unchanged."
                Log.note("update: \(tried.tag) did not go in")
            } else { Log.note("update: now \(mine.tag)") }
        }
        guard let f = file, let mine = AppInfo.current, let new = AppVersion(f.version), mine < new else {
            forgetSigned()
            try? FileManager.default.removeItem(at: Self.loaded)
            return
        }
        if d.string(forKey: Self.readyKey) == f.sha256, FileManager.default.fileExists(atPath: Self.signed.path) { phase = .ready } else { forgetSigned() }
    }
    private func forgetSigned() {
        try? FileManager.default.removeItem(at: Self.signed)
        UserDefaults.standard.removeObject(forKey: Self.readyKey)
        if phase == .ready { phase = .idle }
    }

    // MARK: The certificate

    private var profile: SigningProfile? { certificate?.profile.flatMap(SigningProfile.init) ?? installed?.profile }
    private func examine() {
        certificateProblem = nil
        guard let certificate, let installed else { return }
        guard let c = certificate.certificate else { certificateProblem = .unknown; return }
        certificateProblem = AppRepack.check(installed, c, profile)
    }

    /// `profile`: the one that came with the certificate. The app has the one it was installed with, so it is only needed once that has run out.
    func add(_ p12: Data, password: String, profile given: Data?) async throws {
        guard let installed else { throw AppRepack.Problem.unknown }
        var new = try await UpdateCertificate.read(p12, password: password, others: installed.certificates)
        guard let c = new.certificate else { throw UpdateCertificate.Problem.unreadable }
        let all = [given, certificate?.profile].compactMap { $0 }.compactMap(SigningProfile.init)
        let best = Self.best(all, installed, c)
        // one of another account can never be used here; for the others a newer profile may help
        if best == nil, let wrong = AppRepack.check(installed, c, all.first ?? installed.profile), [.otherAccount, .certificateEnded, .unknown].contains(wrong) { throw wrong }
        new.profile = best?.data
        keep(new)
    }
    func add(profile d: Data) throws {
        guard var new = certificate, let c = new.certificate, let installed, let p = SigningProfile(d) else { throw AppRepack.Problem.otherCertificate }
        if let wrong = AppRepack.check(installed, c, p) { throw wrong }
        new.profile = d
        keep(new)
    }
    /// Of those that fit, the one that lasts longest. nil: the installed app's own does, or none
    private static func best(_ all: [SigningProfile], _ app: InstalledApp, _ c: Certificate) -> SigningProfile? {
        let own = app.profile.flatMap { AppRepack.check(app, c, $0) == nil ? $0 : nil }
        return all.filter { AppRepack.check(app, c, $0) == nil && $0.until > own?.until ?? .distantPast }.max { $0.until < $1.until }
    }
    private func keep(_ new: UpdateCertificate) {
        new.save()
        certificate = new; problem = nil
        forgetSigned(); examine()
        if auto { prepareQuietly() }
    }
    func removeCertificate() {
        cancel()
        UpdateCertificate.remove()
        certificate = nil; certificateProblem = nil; auto = false
        forgetSigned()
    }

    // MARK: Fetching and signing

    /// By itself: only what costs nothing, on Wi-Fi and with power to spare
    func prepareQuietly() {
        guard auto, phase == .idle, canFetch, canSign, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        prepare(quiet: true)
    }

    /// `install`: and then straight on to iOS' question, if the app is still open
    func prepare(quiet: Bool = false, install: Bool = false) {
        guard phase == .idle, canFetch, canSign, let file, let installed, let certificate, let profile, let url = URL(string: file.address) else { return }
        problem = nil
        phase = .downloading(0)
        Log.note("update: fetching \(file.version)\(quiet ? ", by itself" : "")")
        let loaded = Self.loaded, signed = Self.signed, system = ProcessInfo.processInfo.operatingSystemVersion
        work = Task {
            do {
                try Self.room(for: Int64(file.size) * 2)
                if !(await Self.isRight(loaded, file)) {
                    try await UpdateDownload.shared.get(url, size: Int64(file.size), to: loaded, quiet: quiet) { p in
                        Task { @MainActor in if case .downloading = AppUpdate.shared.phase { AppUpdate.shared.phase = .downloading(p) } }
                    }
                    guard await Self.isRight(loaded, file) else {
                        try? FileManager.default.removeItem(at: loaded)
                        throw AppRepack.Problem.notFotos
                    }
                }
                try Task.checkCancellation()
                phase = .preparing(0)
                // iOS may have started the app only to say that the file is there: signing takes some seconds more
                let time = BackgroundTime.begin("update-sign") { AppUpdate.shared.cancel() }
                defer { time.end() }
                let signer = try certificate.signer(), version = file.version
                let make = Task.detached(priority: quiet ? .utility : .userInitiated) {
                    try AppRepack.make(from: loaded, for: installed, profile: profile, signer: signer, version: version, system: system, to: signed) { p in
                        Task { @MainActor in if case .preparing = AppUpdate.shared.phase { AppUpdate.shared.phase = .preparing(p) } }
                    }
                }
                try await withTaskCancellationHandler { try await make.value } onCancel: { make.cancel() }
                try? FileManager.default.removeItem(at: loaded)
                UserDefaults.standard.set(file.sha256, forKey: Self.readyKey)
                phase = .ready
                Log.note("update: \(file.version) is signed")
                if install, UIApplication.shared.applicationState == .active { self.install() } else { Self.tell(file) }
            } catch {
                phase = .idle
                let gone = error is CancellationError || (error as? URLError)?.code == .cancelled
                Log.note("update: \(gone ? "stopped" : "failed: \(LogText.clean("\(error)"))")")
                if !gone, !quiet || !(error is URLError) { problem = error.localizedDescription }
            }
        }
    }

    func cancel() {
        work?.cancel(); work = nil
        UpdateDownload.shared.cancel()
        endInstall()
        if phase != .ready { phase = FileManager.default.fileExists(atPath: Self.signed.path) && UserDefaults.standard.string(forKey: Self.readyKey) != nil ? .ready : .idle }
    }

    /// The very file GitHub has
    nonisolated private static func isRight(_ u: URL, _ f: UpdateFile) async -> Bool {
        await Task.detached(priority: .utility) {
            guard let n = (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? NSNumber)?.intValue, n == f.size,
                  let h = try? FileHandle(forReadingFrom: u) else { return false }
            defer { try? h.close() }
            var sum = SHA256()
            while let d = try? h.read(upToCount: 4 << 20), !d.isEmpty { sum.update(data: d) }
            return sum.finalize().map { String(format: "%02x", $0) }.joined() == f.sha256
        }.value
    }
    nonisolated private static func room(for bytes: Int64) throws {
        let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? .max
        let needed = bytes + 300 << 20
        if free < needed { throw NoRoom(bytes: needed) }
    }
    private struct NoRoom: LocalizedError {
        let bytes: Int64
        var errorDescription: String? { "\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) of free space is needed for the update." }
    }

    /// Once for each version, and only if the app isn't open
    private static func tell(_ f: UpdateFile) {
        guard UIApplication.shared.applicationState != .active, let v = AppVersion(f.version) else { return }
        let c = UNMutableNotificationContent()
        c.title = "Fotos \(v.name) Is Ready"; c.body = "Tap to install it. Everything in Fotos stays."; c.userInfo = ["update": f.version]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "update", content: c, trigger: nil))
    }

    // MARK: Installing

    /// Work that changes something in Photos or Drime ends first: iOS closes the app in the middle of whatever it does.
    private func rest() async {
        BackupEngine.shared.cancel(); PrivateHide.stop(); AlbumSync.shared.stop(); RestoreOriginals.shared.stop(); OfflineSync.shared.stop(); VisionIndexer.shared.stop()
        for _ in 0..<60 {
            guard let l = WorkStatus.current, l.long || l.kind == .freeing else { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    func install() {
        guard phase == .ready, let file, let installed, let c = certificate?.certificate else { return }
        problem = nil
        // the certificate may have run out since
        if let wrong = AppRepack.check(installed, c, profile) { certificateProblem = wrong; return }
        phase = .installing(.asking)
        Task {
            await rest()
            if let l = WorkStatus.current, l.long || l.kind == .freeing { fail("Fotos is still busy: \(l.title) Try again when it is done."); return }
            guard let s = InstallServer(file: Self.signed, heard: { e in Task { @MainActor in AppUpdate.shared.heard(e) } }) else { forgetSigned(); phase = .idle; return }
            server = s
            do {
                let port = try await s.start()
                guard let list = Self.manifest(id: installed.main?.id ?? "", version: file.version, port: port, path: s.path) else { throw URLError(.badURL) }
                // iOS only says "cannot connect" for anything that is wrong with the list, so it is looked at first
                let (d, r) = try await URLSession.shared.data(for: URLRequest(url: list, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
                guard (r as? HTTPURLResponse)?.statusCode == 200, d.range(of: Data(s.path.utf8)) != nil else { throw URLError(.badServerResponse) }
                var go = URLComponents(); go.scheme = "itms-services"; go.host = ""
                let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
                go.percentEncodedQuery = "action=download-manifest&url=" + (list.absoluteString.addingPercentEncoding(withAllowedCharacters: plain) ?? "")
                guard let u = go.url else { throw URLError(.badURL) }
                // the file has to be handed over also if the app is left meanwhile
                time = BackgroundTime.begin("update") { AppUpdate.shared.outOfTime() }
                Log.note("update: asking iOS to install \(file.version)")
                UserDefaults.standard.set(file.version, forKey: Self.tryKey)
                guard await UIApplication.shared.open(u) else { throw URLError(.unsupportedURL) }
            } catch {
                Log.note("update: not handed over: \(LogText.clean("\(error)"))")
                fail("The update can’t be handed to iOS right now. Check your connection and try again.")
            }
        }
    }

    /// The short list iOS wants to read first, from an address with a certificate: the website makes it out of these four values and keeps nothing.
    private static func manifest(id: String, version: String, port: UInt16, path: String) -> URL? {
        var c = URLComponents(string: AppInfo.installList)
        c?.queryItems = [.init(name: "id", value: id), .init(name: "version", value: version), .init(name: "port", value: "\(port)"),
                         .init(name: "key", value: path.split(separator: "/").first.map(String.init))]
        return c?.url
    }

    private func heard(_ e: InstallServer.Event) {
        guard case .installing(let step) = phase else { return }
        let state = UIApplication.shared.applicationState, place = state == .active ? "in front" : state == .inactive ? "inactive" : "in the background"
        switch e {
        case .asked(let what):
            Log.note("update: iOS fetches the file (\(what)), app \(place)")
            if step == .asking { phase = .installing(.sending) }
        case .broken: Log.note("update: iOS broke off, app \(place)")
        case .sent:
            guard step != .closing else { return }
            Log.note("update: iOS has the file, app \(place)")
            phase = .installing(.closing)
            // Since iOS 26 an app that is open is not replaced: its icon says "Waiting…" until it is closed.
            Task { try? await Task.sleep(for: .seconds(2)); await Self.close() }
        }
    }
    private static func close() async {
        await shared.rest()     // the question brought the app back to the front, where work begins again
        await PerfLog.flush()
        exit(0)
    }

    private func outOfTime() {
        guard case .installing = phase else { return }
        Log.note("update: iOS gave no more time in the background")
        endInstall(); phase = .ready
    }
    private func fail(_ why: String) {
        endInstall(); phase = .ready; problem = why
        UserDefaults.standard.removeObject(forKey: Self.tryKey)
        BackupEngine.shared.runIfDue()
    }
    private func endInstall() {
        server?.stop(); server = nil
        time?.end(); time = nil
    }
    /// "Not Now" in iOS' question, which doesn't tell the app
    func stopAsking() {
        guard case .installing(let s) = phase, s != .closing else { return }
        UserDefaults.standard.removeObject(forKey: Self.tryKey)
        endInstall(); phase = .ready
        BackupEngine.shared.runIfDue(); VisionIndexer.shared.kick(); OfflineSync.shared.kick()
    }

    // MARK: AltStore and SideStore

    /// SideStore and AltStore take the address of a file and do the rest themselves. false: neither is on this iPhone (any more).
    func openStore() async -> Bool {
        guard let file, canFetch else { return false }
        for scheme in ["sidestore", "altstore"] {
            guard let u = URL(string: "\(scheme)://install?url=\(file.address)") else { continue }
            if await UIApplication.shared.open(u) { Log.note("update: handed to \(scheme)"); return true }
        }
        return false
    }

    #if DEBUG && targetEnvironment(simulator)
    /// The pages in the tests: HR_UPDATE=store | bare | loading | ready | installing
    static var sample: String? { ProcessInfo.processInfo.environment["HR_UPDATE"] }
    private func show(_ s: String) {
        file = UpdateFile(version: ProcessInfo.processInfo.environment["HR_NEWER"].flatMap(AppVersion.init)?.tag ?? "9.9", address: "https://example.com/Fotos.ipa", size: 201_000_000, sha256: "")
        if s == "loading" { phase = .downloading(0.42) }
        if s == "ready" { phase = .ready }
        if s == "installing" { phase = .installing(.asking) }
    }
    #endif
}

/// Fetches the file through iOS, which goes on with it when the app is left and says so when it is there.
final class UpdateDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = UpdateDownload()
    static let sessionID = "org.homeroll.drime.update"

    private let lock = NSLock()
    private var waiting: CheckedContinuation<Void, Error>?
    private var current: Int?
    private var progress: (@Sendable (Double) -> Void)?
    private var target: URL?
    private var size: Int64 = 0
    private var events: (() -> Void)?

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        c.sessionSendsLaunchEvents = true
        c.timeoutIntervalForResource = 24 * 3600
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    func get(_ url: URL, size: Int64, to target: URL, quiet: Bool, progress: @escaping @Sendable (Double) -> Void) async throws {
        // one from before, which nobody waits for any more: joined, or ended if the owner waits now and it may be one that waits for Wi-Fi
        let before = await session.allTasks.compactMap { $0 as? URLSessionDownloadTask }
        let same = quiet ? before.first { $0.originalRequest?.url == url && $0.state == .running } : nil
        for t in before where t != same { t.cancel() }
        var r = URLRequest(url: url)
        r.allowsExpensiveNetworkAccess = !quiet; r.allowsConstrainedNetworkAccess = !quiet
        let task = same ?? session.downloadTask(with: r)
        task.countOfBytesClientExpectsToReceive = size
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                let before = lock.withLock { let b = waiting; waiting = c; current = task.taskIdentifier; self.target = target; self.size = size; self.progress = progress; return b }
                before?.resume(throwing: CancellationError())
                task.resume()
            }
        } onCancel: { task.cancel() }
    }
    func cancel() { session.getAllTasks { $0.forEach { $0.cancel() } } }

    func eventsWaiting(_ done: @escaping () -> Void) {
        lock.withLock { events = done }
        _ = session
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        nonisolated(unsafe) let done = lock.withLock { let e = events; events = nil; return e }
        DispatchQueue.main.async { done?() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let (say, all) = lock.withLock { (current == downloadTask.taskIdentifier ? progress : nil, size) }
        if all > 0 { say?(min(1, Double(totalBytesWritten) / Double(all))) }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // (after iOS has started the app anew nobody waits: the file is kept, and the next look finds it and checks it)
        let to = lock.withLock { target } ?? AppUpdate.folder.appendingPathComponent("loaded.ipa")
        guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else { return }
        try? FileManager.default.removeItem(at: to)
        try? FileManager.default.moveItem(at: location, to: to)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // (one that was ended for a new one says so late)
        let (c, mine) = lock.withLock { () -> (CheckedContinuation<Void, Error>?, Bool) in
            guard current == nil || current == task.taskIdentifier else { return (nil, false) }
            let c = waiting; waiting = nil; progress = nil; current = nil
            return (c, true)
        }
        guard mine else { return }
        let status = (task.response as? HTTPURLResponse)?.statusCode
        if let error { c?.resume(throwing: error) } else if status != 200 { c?.resume(throwing: URLError(.badServerResponse)) } else { c?.resume() }
        if c == nil, error == nil { Task { @MainActor in AppUpdate.shared.prepareQuietly() } }
    }
}
#endif
