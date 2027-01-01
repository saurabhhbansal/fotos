import UserNotifications
import Foundation
import UIKit

/// Backup uploads (single-request Drime uploads) through an iOS background session, like iCloud Photos: the transfer
/// continues in the system when the app goes to the background, is locked or suspended.
/// - App open: a normal session (iOS schedules background sessions at its discretion – slower while you watch).
/// - App in the background: the background session; if the app is gone when it finishes, iOS relaunches it in the
///   background and the result goes to `BackupEngine.adopt` (the details travel in `taskDescription`).
/// iOS may send a background upload hours later. With "Sign in with Drime" the bearer token in it would be dead by then
/// (an hour at most, and every renewal ends the one before). So these uploads carry none: they go to Drime's storage with
/// an address made for them (`DrimeAPI.presignedUpload`, good for an hour) and become a file in Drime when the app hears
/// of it (`register`), with the token of that moment. An address that ran out is replaced and the upload sent again; if
/// that does not work either the item is taken back: it stays due, and nothing is noted against it.
final class BackgroundUploader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = BackgroundUploader()
    static let sessionID = "org.homeroll.drime.upload"

    /// Request bodies (multipart form) waiting for the system; removed when the upload finished.
    static let bodies: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("backup-uploads")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    struct Meta: Codable {
        var localID: String
        var assetID: String
        var kind: String            // "main" | "live" | "edited"
        var body: String
        var sha256: String
        var size: Int64
        var folder: String
        var modified: Double
        /// The Drime account it was meant for (`users/me` id)
        var account: Int64? = nil
        /// Set when the file goes straight to Drime's storage
        var storage: DrimeAPI.StorageRef? = nil
        /// How often iOS was given it before
        var tries: Int? = nil
    }

    private let lock = NSLock()
    /// By the body's path: a resent upload is another task
    private var waiting: [String: CheckedContinuation<DrimeEntry, Error>] = [:]
    /// Items whose transfer is over but whose result is still being worked on
    private var settling: [String: Int] = [:]
    private var eventsDelivered = false
    private var received: [Int: Data] = [:]
    private var finishEvents: (() -> Void)?

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        c.isDiscretionary = false
        c.sessionSendsLaunchEvents = true
        c.timeoutIntervalForResource = 3 * 24 * 3600
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    /// For uploads the app waits for itself
    private lazy var direct: URLSession = {
        let settings = URLSessionConfiguration.default
        settings.waitsForConnectivity = true
        settings.timeoutIntervalForRequest = 2 * 60
        settings.timeoutIntervalForResource = 86_400        // a long video on a slow line
        return URLSession(configuration: settings)
    }()

    func reconnect() { _ = session }

    /// Thrown when an upload was handed to iOS without waiting for it (see `handOff`).
    struct HandedOff: Error {}
    /// iOS held the upload until its token or address had run out, or the sign-in ended: the item stays due.
    struct TakenBack: Error {}

    /// `handOff`: in the background, give the transfer to iOS and return at once (throws `HandedOff`); iOS sends it
    /// when it suits the system – also after the app is suspended – and relaunches the app to record it
    /// (`BackupEngine.adopt`). So one short background wake-up queues many photos instead of waiting for one.
    func upload(_ u: DrimeAPI.Upload, meta: Meta, handOff: Bool = false) async throws -> DrimeEntry {
        let api = DrimeAPI.shared
        let body = URL(fileURLWithPath: meta.body)
        let active = await LongWork.inFrontOrGranted
        var meta = meta
        let req: URLRequest
        do {
            if !active, api.signedIn {
                let (r, ref) = try await api.presignedUpload(u)
                try FileManager.default.copyItem(at: u.file, to: body)   // the storage takes the bare file
                req = r; meta.storage = ref
            } else { req = try api.directUploadRequest(u, body: body) }
        } catch { try? FileManager.default.removeItem(at: body); throw error }
        if active { return try await sendNow(req, meta) }
        let task = transfer(req, meta)
        if handOff { task.resume(); throw HandedOff() }
        let key = meta.body
        let cancelFlag = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                let cancelled = lock.withLock {
                    if cancelFlag.cancelled { return true }
                    waiting[key] = c
                    return false
                }
                if cancelled {
                    task.cancel()       // never begun: left as it is, iOS would go on counting it as an upload under way
                    try? FileManager.default.removeItem(at: body)
                    c.resume(throwing: CancellationError())
                } else { task.resume() }
            }
        } onCancel: {
            // stop waiting – the transfer itself continues and is adopted later
            let c = lock.withLock {
                cancelFlag.cancelled = true
                return waiting.removeValue(forKey: key)
            }
            c?.resume(throwing: CancellationError())
        }
    }

    private final class CancelFlag: @unchecked Sendable { var cancelled = false }

    private func transfer(_ req: URLRequest, _ meta: Meta) -> URLSessionUploadTask {
        let t = session.uploadTask(with: req, fromFile: URL(fileURLWithPath: meta.body))
        t.taskDescription = (try? String(data: JSONEncoder().encode(meta), encoding: .utf8)) ?? nil
        // while iOS waits for `finishEvents`, one more upload must not make it wait for that one too
        lock.withLock { if finishEvents == nil { eventsDelivered = false } }
        return t
    }

    /// The app sends it itself and waits. Drime busy or the line lost: three more tries, each after a longer pause.
    private func sendNow(_ first: URLRequest, _ meta: Meta) async throws -> DrimeEntry {
        let body = URL(fileURLWithPath: meta.body), progress = SendProgress(of: meta.localID)
        defer { try? FileManager.default.removeItem(at: body) }
        var request = first, pauses = [2, 4, 8], renewable = true
        while true {
            do {
                request = try await DrimeAPI.shared.authorized(request)
                let (data, answer) = try await direct.upload(for: request, fromFile: body, delegate: progress)
                let status = (answer as? HTTPURLResponse)?.statusCode ?? 0
                if renewable, let signedAgain = try await DrimeAPI.shared.renewed(request, status) {
                    (request, renewable) = (signedAgain, false)
                    continue
                }
                let busy = status == 429 || status >= 500
                if !busy || pauses.isEmpty { return try await Self.result(data, answer, meta) }
            } catch let lost as URLError where !pauses.isEmpty && (lost.code == .timedOut || lost.code == .networkConnectionLost) {}
            try await Task.sleep(for: .seconds(pauses.removeFirst()))
        }
    }

    /// The entry Drime created; if the reply got lost after a successful upload, Drime finds it by its hash.
    private static func result(_ data: Data, _ resp: URLResponse?, _ meta: Meta) async throws -> DrimeEntry {
        do { return try DrimeAPI.uploadResult(data, resp) } catch {
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status), let e = try? await DrimeAPI.shared.existing(sha256: meta.sha256),
               (try? await BackupEngine.shared.liesInTrash(e.id, trustCloud: false)) == false { return e }
            throw error
        }
    }

    func cancelAll() { session.getAllTasks { $0.forEach { $0.cancel() } } }
    /// Nothing is sent any more, and what had just arrived in Drime is noted (at most 5 s)
    func stopAll() async {
        for t in await open() { t.cancel() }
        for _ in 0..<25 {
            try? await Task.sleep(for: .milliseconds(200))
            if lock.withLock({ settling.isEmpty }) { return }
        }
    }

    private static func meta(_ t: URLSessionTask) -> Meta? {
        t.taskDescription.flatMap { try? JSONDecoder().decode(Meta.self, from: Data($0.utf8)) }
    }
    private func open() async -> [URLSessionTask] {
        await session.allTasks.filter { $0.state == .running || $0.state == .suspended }
    }
    private func metas() async -> [Meta] { await open().compactMap(Self.meta) }

    /// With the app open: uploads iOS has not begun yet, and those of items that need none any more (`due`: the ones
    /// that do), are cancelled – the caller sends what is due itself. Returns the items iOS is sending right now.
    func takeBack(due: Set<String>) async -> Set<String> {
        var sending = lock.withLock { Set(settling.keys) }
        for t in await open() {
            guard let m = Self.meta(t) else { continue }
            let awaited = lock.withLock { waiting[m.body] != nil }   // someone in the app waits for it (Hide)
            if awaited || (t.countOfBytesSent > 0 && due.contains(m.localID)) { sending.insert(m.localID) } else { t.cancel() }
        }
        return sending
    }
    /// These no longer belong to the backup: what iOS still holds of them is not sent. (Not what Hide sends.)
    func cancel(_ lids: Set<String>) async {
        guard !lids.isEmpty else { return }
        for t in await open() {
            guard let m = Self.meta(t), m.kind != "part", lids.contains(m.localID), lock.withLock({ waiting[m.body] == nil }) else { continue }
            t.cancel()
        }
    }
    func activeLocalIDs() async -> Set<String> { Set(await metas().map(\.localID)).union(lock.withLock { Set(settling.keys) }) }
    func activeBodies() async -> Set<String> { Set(await metas().map { ($0.body as NSString).lastPathComponent }) }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if let item = Self.meta(task)?.localID { SendProgress.tell(item, totalBytesSent, of: totalBytesExpectedToSend) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock { received[dataTask.taskIdentifier, default: Data()].append(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let meta = Self.meta(task)
        let data = lock.withLock { () -> Data in
            if let id = meta?.localID { settling[id, default: 0] += 1 }
            return received.removeValue(forKey: task.taskIdentifier) ?? Data()
        }
        guard let meta else { return }
        let response = task.response
        Task {
            let awake = await BackgroundTime.begin("upload result")
            await settle(data, response, error, meta)
            lock.withLock {
                let n = (settling[meta.localID] ?? 1) - 1
                settling[meta.localID] = n > 0 ? n : nil
            }
            finishIfDone()
            await awake.end()
        }
    }

    private func settle(_ data: Data, _ response: URLResponse?, _ error: Error?, _ meta: Meta) async {
        let api = DrimeAPI.shared, session = api.accountSession
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let outcome = error != nil ? OAuthRules.Outcome.failed
            : OAuthRules.outcome(status: status, presigned: meta.storage != nil, oauth: api.signedIn || api.needsReconnect, tries: meta.tries ?? 0)
        func sameAccount() -> Bool {
            if let was = meta.account, DrimeAccountStore.account?.id != was { return false }
            return api.accountSession == session
        }
        // disconnected, or another account by now: nothing about it may get into this account's ledger
        if !sameAccount() {
            try? FileManager.default.removeItem(atPath: meta.body)
            lock.withLock { waiting.removeValue(forKey: meta.body) }?.resume(throwing: CancellationError())
            return
        }
        if outcome == .again, await sendAgain(meta, session: session) { return }
        try? FileManager.default.removeItem(atPath: meta.body)
        var result: Result<DrimeEntry, Error>
        var blameless = outcome == .again || outcome == .takeBack
        if let error { result = .failure(error) }
        else if outcome == .done, let ref = meta.storage {
            do { result = .success(try await register(ref, meta)) } catch {
                result = .failure(error)
                // the file waits in Drime's storage without an entry: as if it had never been sent
                blameless = !Self.refused(error)
            }
        } else {
            do { result = .success(try await Self.result(data, response, meta)) } catch { result = .failure(error) }
        }
        if !sameAccount() {
            lock.withLock { waiting.removeValue(forKey: meta.body) }?.resume(throwing: CancellationError())
            return
        }
        if let c = lock.withLock({ waiting.removeValue(forKey: meta.body) }) {
            if blameless, case .failure = result { result = .failure(TakenBack()) }
            c.resume(with: result); return
        }
        switch result {
        case .success(let e): await BackupEngine.shared.adopt(e, meta: meta)
        // taken back or paused: not a failure
        case .failure(let e as URLError) where e.code == .cancelled: break
        case .failure where blameless: await BackupEngine.shared.takenBack()
        case .failure(let e): await BackupEngine.shared.handOffFailed(e, meta: meta)
        }
    }

    /// The upload iOS held for too long, with a new address. false: not possible now.
    private func sendAgain(_ meta: Meta, session: UUID) async -> Bool {
        let body = URL(fileURLWithPath: meta.body)
        guard let old = meta.storage, FileManager.default.fileExists(atPath: body.path) else { return false }
        let u = DrimeAPI.Upload(file: body, name: old.name, size: meta.size, mime: old.mime, parentID: old.parentID,
                                sha256: meta.sha256, lastModified: old.lastModified, workspace: old.workspace ?? 0)
        guard let (req, ref) = try? await DrimeAPI.shared.presignedUpload(u) else { return false }
        if let was = meta.account, DrimeAccountStore.account?.id != was { return false }
        guard DrimeAPI.shared.accountSession == session else { return false }
        var next = meta
        next.storage = ref; next.tries = (meta.tries ?? 0) + 1
        transfer(req, next).resume()
        return true
    }

    /// If the reply got lost after Drime made the entry, Drime finds it by its hash.
    private func register(_ ref: DrimeAPI.StorageRef, _ meta: Meta) async throws -> DrimeEntry {
        do { return try await DrimeAPI.shared.register(ref, size: meta.size, sha256: meta.sha256) } catch {
            if let e = try? await DrimeAPI.shared.existing(sha256: meta.sha256),
               (try? await BackupEngine.shared.liesInTrash(e.id, trustCloud: false)) == false { return e }
            throw error
        }
    }

    /// Drime said no to this file, as opposed to not being reachable or the sign-in having ended.
    private static func refused(_ e: Error) -> Bool {
        switch e as? DrimeError {
        case .http(let c, _): c >= 400 && c < 500 && c != 401 && c != 408 && c != 429
        case .storageFull, .tooLarge: true
        default: false
        }
    }

    private var eventsToken = UUID()

    func eventsWaiting(_ done: @escaping () -> Void) {
        let (token, early) = lock.withLock { () -> (UUID, Bool) in
            finishEvents = done; eventsToken = UUID()
            return (eventsToken, eventsDelivered)
        }
        if early { DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in self?.finishIfDone(anyway: true, token: token) } }
        reconnect()
        finishIfDone()   // the events may have come first: `reconnect` runs at launch too
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let token = lock.withLock {
            eventsDelivered = true
            return eventsToken
        }
        // iOS gives the app about 30 seconds for all of this
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in self?.finishIfDone(anyway: true, token: token) }
        finishIfDone(token: token)
    }

    /// Lets iOS suspend the app again once every result is recorded in Drime and in the ledger.
    private func finishIfDone(anyway: Bool = false, token: UUID? = nil) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (anyway ? 0 : 2)) { [weak self] in
            guard let self else { return }
            let done: (() -> Void)? = self.lock.withLock {
                if let token, self.eventsToken != token { return nil }
                guard let f = self.finishEvents, anyway || (self.eventsDelivered && self.settling.isEmpty) else { return nil }
                self.finishEvents = nil; self.eventsDelivered = false
                return f
            }
            done?()
        }
    }
}

/// Keeps the app running for a moment after it left the screen (`UIApplication.beginBackgroundTask`).
@MainActor
final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid
    private var expired: (() -> Void)?

    static func begin(_ name: String, expired: (() -> Void)? = nil) -> BackgroundTime {
        let t = BackgroundTime()
        t.expired = expired
        t.id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak t] in
            guard let t else { return }
            guard let expired = t.expired else { t.end(); return }
            expired()
            // A moment for what that began (stopping, a word in the Live Activity). Never longer, whatever the work still waits
            // for: iOS ends an app that doesn't give the time back.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { t.end() }
        }
        return t
    }
    /// iOS allows it
    var granted: Bool { id != .invalid }
    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid; expired = nil
    }
}

/// Receives iOS' wake-up for the background session and decides which orientations are allowed.
final class FotosAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = NotificationRouter.shared
        return true
    }
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { Orientation.free(window?.windowScene) ? .all : Orientation.allowed }
    }
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        #if !APPSTORE
        if identifier == UpdateDownload.sessionID { UpdateDownload.shared.eventsWaiting(completionHandler); return }
        #endif
        guard identifier == BackgroundUploader.sessionID else { completionHandler(); return }
        BackgroundUploader.shared.eventsWaiting(completionHandler)
    }
}

/// An iPhone stays upright everywhere, only the single-photo view may rotate (like Photos). An iPad and an iPhone Duo are used
/// in every position: there everything turns.
@MainActor enum Orientation {
    /// The page on screen may be looked at sideways. An iPhone that is on its side when this ends goes back upright.
    static var turns = false {
        didSet { if turns != oldValue { tell() } }
    }
    static var allowed: UIInterfaceOrientationMask { turns ? .allButUpsideDown : .portrait }

    /// Told by the shape of the display, not by the name of the device: a long narrow one is an iPhone's
    static func free(_ scene: UIWindowScene?) -> Bool {
        guard let b = (scene ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)?.screen.bounds.size,
              b.width > 0, b.height > 0 else { return UIDevice.current.userInterfaceIdiom == .pad }
        return Double(min(b.width, b.height) / max(b.width, b.height)) > 0.62
    }

    private static func tell() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes where !free(scene) {
            scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            guard !turns, scene.interfaceOrientation.isLandscape else { continue }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        }
    }
}

/// The app's own window. The screen says nothing about it on an iPad or an iPhone Duo.
@MainActor enum AppWindow {
    static var key: UIWindow? { scene?.keyWindow }
    static var bounds: CGRect { scene?.keyWindow?.bounds ?? scene?.windows.first?.bounds ?? CGRect(x: 0, y: 0, width: 393, height: 852) }
    static var safeBottom: CGFloat { (scene?.keyWindow ?? scene?.windows.first)?.safeAreaInsets.bottom ?? 34 }
    /// The appearance chosen in iOS, whatever the app's pages show themselves in
    static var systemStyle: UIUserInterfaceStyle { scene?.screen.traitCollection.userInterfaceStyle ?? .unspecified }
    private static var scene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
}

/// Tells the backup how much of an item has gone out, for the ring on its tile.
private final class SendProgress: NSObject, URLSessionTaskDelegate, Sendable {
    private let item: String
    init(of item: String) { self.item = item }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        Self.tell(item, totalBytesSent, of: totalBytesExpectedToSend)
    }

    static func tell(_ item: String, _ sent: Int64, of all: Int64) {
        guard all > 0 else { return }
        Task { @MainActor in BackupEngine.shared.sent(Double(sent) / Double(all), of: item) }
    }
}
