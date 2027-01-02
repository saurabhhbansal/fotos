import Photos
import SwiftUI

/// Once from one Fotos app to another: the one with the old app ID writes everything it keeps into a file (`MoveBox`), and the one with the
/// new ID takes it over before it is used. Nothing is uploaded, loaded or analyzed again; only Drime is signed in to once more.
///
/// The settings and databases are read by the whole app at its start, so an import waits in `Application Support/move-in` for the next one.
@MainActor
enum MoveArchive {
    enum Problem: LocalizedError {
        case otherPhone, photos, used, otherAccount
        case space(Int64)
        var errorDescription: String? {
            switch self {
            case .otherPhone: "This export was made on another device, or for another photo library."
            case .photos: "Allow Fotos to see all photos in Settings first. Else it can’t tell which photo is which."
            case .used: "Fotos is in use here already. An import would replace what it has."
            case .otherAccount: "The export belongs to another Drime account than the one connected here."
            case .space(let n): "\(ByteCountFormatter.string(fromByteCount: n, countStyle: .file)) of free space is needed for this."
            }
        }
    }

    static let oldID = "org.homeroll.drime", newID = "dev.saurabhbansal.fotos"
    /// The ID this app was built with. A signer app may have changed the bundle's own.
    static var isOld: Bool { AppGroup.appID == oldID }
    /// The other app is on this iPhone. Each has its ID as a URL scheme.
    static var otherInstalled: Bool { URL(string: "\(isOld ? newID : oldID)://").map(UIApplication.shared.canOpenURL) ?? false }

    private static let awayKey = "move.away", arrivedKey = "move.arrived", fileKey = "move.file"
    nonisolated private static var support: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0] }
    nonisolated private static var staged: URL { support.appendingPathComponent(MoveBox.folder, isDirectory: true) }
    nonisolated private static var build: Int { Int(AppInfo.build.split(separator: ".").first ?? "") ?? 0 }

    // MARK: Out

    /// Everything was handed over: this app does nothing any more, or both would send, hide and delete for the same device.
    static var away: Bool { UserDefaults.standard.object(forKey: awayKey) != nil }

    struct Sizes: Sendable { var previews: Int64 = 0; var rest: Int64 = 0 }
    nonisolated private static let largePreviews = "offline/preview"
    nonisolated private static func files(previews: Bool, inbox: URL?) -> [MoveBox.File] {
        MoveBox.files(in: support, as: MoveBox.support, only: MoveBox.goes, skip: previews ? [] : [largePreviews])
            + (inbox.map { MoveBox.files(in: $0, as: MoveBox.shared + "/share-inbox") } ?? [])
    }
    static func sizes() async -> Sizes {
        let inbox = AppGroup.shareInbox
        return await Task.detached(priority: .userInitiated) {
            var s = Sizes()
            for f in files(previews: true, inbox: inbox) {
                if f.name.hasPrefix(MoveBox.support + "/" + largePreviews + "/") { s.previews += f.size } else { s.rest += f.size }
            }
            return s
        }.value
    }

    /// Work rests while the file is written: what changes in between would be missing in it.
    static func rest(_ on: Bool) {
        DrimeAPI.resting = on
        guard on else {
            BackupEngine.shared.runIfDue(); VisionIndexer.shared.kick(); OfflineSync.shared.kick(); RestoreOriginals.shared.kick()
            return
        }
        BackupEngine.shared.cancel(); AlbumSync.shared.stop(); VisionIndexer.shared.stop(); OfflineSync.shared.stop()
        RestoreOriginals.shared.stop(); PrivateHide.stop()
    }

    /// The finished file, still in this app's temporary folder
    static func export(previews: Bool, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let d = UserDefaults.standard, inbox = AppGroup.shareInbox
        _ = Devices.shared.id        // in the settings from now on, if it wasn't yet
        await BackgroundUploader.shared.stopAll()
        let own = Bundle.main.bundleIdentifier.flatMap { d.persistentDomain(forName: $0) } ?? [:]
        let settings = try PropertyListSerialization.data(fromPropertyList: own.filter { MoveBox.settingGoes($0.key) }, format: .binary, options: 0)
        let info = MoveBox.Info(build: build, app: Bundle.main.bundleIdentifier ?? "", saved: Date().timeIntervalSince1970, photos: somePhotos())
        let work = Task.detached(priority: .userInitiated) { () throws -> URL in
            let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent("move-out", isDirectory: true)
            try? fm.removeItem(at: dir)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let list = files(previews: previews, inbox: inbox), total = list.reduce(0) { $0 + $1.size }
            let extraDB = list.filter { $0.name.hasSuffix(".sqlite") }.map { f -> Int64 in
                let wal = (try? URL(fileURLWithPath: f.url.path + "-wal").resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return f.size + Int64(wal)
            }.max() ?? 0
            try room(for: total + extraDB)
            let to = dir.appendingPathComponent("Fotos Export.fotosmove")
            do { try MoveBox.pack(info, settings: settings, files: list, to: to, temporary: dir) { progress(Double($0) / Double(max(total, 1))) } } catch {
                try? fm.removeItem(at: dir)
                throw error
            }
            return to
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }
    nonisolated static func discard() {
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("move-out"))
    }
    nonisolated private static func room(for bytes: Int64) throws {
        let free = (try? support.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? .max
        let needed = bytes + 300 << 20
        guard free > needed else { throw Problem.space(needed) }
    }
    /// Spread over the whole library
    private static func somePhotos() -> [String] {
        let all = PHAsset.fetchAssets(with: nil), n = all.count
        return stride(from: 0, to: n, by: max(1, n / 200)).map { all.object(at: $0).localIdentifier }
    }

    /// The file is where the owner put it. From now on the other app is the one that works.
    static func handOver() {
        UserDefaults.standard.set(Date(), forKey: awayKey)
        rest(true)
        BackgroundUploader.shared.cancelAll()
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
        BackupEngine.shared.schedule(); VisionIndexer.shared.schedule()
        DrimeConnection.shared.refresh()    // the share menu gets no more access
        Log.note("move: handed over")
    }
    static func stay() {
        UserDefaults.standard.removeObject(forKey: awayKey)
        GalleryDeletions.shared.startAfresh()       // what the other app removed meanwhile is no deletion of the owner's
        rest(false)
        DrimeConnection.shared.refresh()
        BackupEngine.shared.schedule(); VisionIndexer.shared.schedule()
        Log.note("move: goes on here after all")
    }

    // MARK: In

    /// "Open in Fotos" in the other app's share sheet: iOS lays a copy into this app's `Documents/Inbox` and opens it.
    static func isExport(_ u: URL) -> Bool { u.isFileURL && u.pathExtension.lowercased() == "fotosmove" }
    /// "Not Now", also in the middle of reading it: then it must not count with the next start either
    static func discardIncoming(_ u: URL) {
        taking?.cancel()
        if isOwn(u) { try? FileManager.default.removeItem(at: u) }
    }
    private static var taking: Task<Data?, Error>?
    private static func isOwn(_ u: URL) -> Bool {
        u.resolvingSymlinksInPath().path.hasPrefix(URL.documentsDirectory.resolvingSymlinksInPath().path + "/Inbox/")
    }
    /// Said by the person in this app. (Captions read from Photos on iOS 27 and sizes of pictures are noted by themselves: they don't count.)
    nonisolated private static func own(_ e: ItemExtra) -> Bool {
        e.hidden != nil || e.favorite != nil || !e.metadata.isEmpty || e.caption != nil && e.caption != e.captionInPhotos
    }
    /// Nothing is known here yet that an import would replace.
    static var mayImport: Bool {
        let fm = FileManager.default
        let drime = support.appendingPathComponent("Drime", isDirectory: true)
        let hasFiles = { (u: URL) in !((try? fm.contentsOfDirectory(atPath: u.path)) ?? []).isEmpty }
        return !ready
            && Ledger.shared.records.isEmpty
            && Ledger.shared.cloud.isEmpty
            && !Ledger.shared.extras.values.contains { own($0) }
            && !FaceStore.shared.allPeople().contains { !$0.name.isEmpty }
            && !fm.fileExists(atPath: drime.appendingPathComponent("shared-hidden.json").path)
            && !fm.fileExists(atPath: drime.appendingPathComponent("album-sync.json").path)
            && !hasFiles(drime.appendingPathComponent("ai-edits", isDirectory: true))
            && (AppGroup.shareInbox.map { !hasFiles($0) } ?? true)
    }
    /// Read, but the app has to start once more
    static var ready: Bool { MoveBox.isReady(staged) }

    static func take(_ file: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard mayImport else { throw Problem.used }
        var access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if access == .notDetermined { access = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
        let account = DrimeAPI.shared.isConnected ? DrimeAccountStore.account?.id : nil, here = build
        let limited = access == .limited, may = limited || access == .authorized
        let work = Task.detached(priority: .userInitiated) { () throws -> Data? in
            let opened = file.startAccessingSecurityScopedResource()
            defer { if opened { file.stopAccessingSecurityScopedResource() } }
            guard let fileSize = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { throw MoveBox.Problem.damaged }
            try room(for: Int64(fileSize))
            try MoveBox.unpack(file, into: staged, build: here, check: { info, settings in
                if !info.photos.isEmpty {
                    guard may else { throw Problem.photos }
                    // some may have been deleted since
                    guard PHAsset.fetchAssets(withLocalIdentifiers: info.photos, options: nil).count * 2 >= info.photos.count else {
                        throw limited ? Problem.photos : Problem.otherPhone
                    }
                }
                let theirs = (try? PropertyListSerialization.propertyList(from: settings, format: nil)) as? [String: Any]
                let owner = (theirs?["drime.account"] as? Data).flatMap { try? JSONDecoder().decode(DrimeAccount.self, from: $0) }
                if let account, let owner, owner.id != account { throw Problem.otherAccount }
            }, progress: { progress(Double($0) / Double(max($1, 1))) })
            var d = staged, v = URLResourceValues()
            v.isExcludedFromBackup = true
            try? d.setResourceValues(v)
            return try? file.bookmarkData()
        }
        taking = work
        defer { taking = nil }
        let place = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        // sent straight from the other app, it is a copy of this app's own; one chosen in Files stays until the owner deletes it
        if isOwn(file) { try? FileManager.default.removeItem(at: file) } else { UserDefaults.standard.set(place, forKey: fileKey) }
        Log.note("move: everything is read, it counts from the next start on")
    }

    /// At the start, before anything else reads a setting or opens a database
    static func settle() {
        DrimeAPI.resting = away
        if away { discard() }       // sent long ago
        MoveBox.sweep(beside: staged)
        guard ready else { return }
        do {
            // Not readable now (iOS can start the app before the iPhone was unlocked): tried again with the next start, never thrown away
            let d = try Data(contentsOf: staged.appendingPathComponent(MoveBox.settings))
            guard let settings = (try? PropertyListSerialization.propertyList(from: d, format: nil)) as? [String: Any] else {
                Log.note("move: the import's settings are damaged, it is dropped")
                MoveBox.clear(staged)
                return
            }
            // `container` is nil where the app has no group (an unsigned test build)
            try MoveBox.place(staged, support: support, shared: AppGroup.container)
            for (k, v) in settings where MoveBox.settingGoes(k) { UserDefaults.standard.set(v, forKey: k) }
            // the same device goes on, with its folder in Drime
            if let id = settings["devices.id"] as? String { Devices.adopt(id) }
            UserDefaults.standard.set(true, forKey: arrivedKey)
            MoveBox.clear(staged)
            Log.note("move: taken over")
        } catch { Log.note("move: could not be put in place, tried again with the next start: \(error.localizedDescription)") }
    }
    /// Taken over with this start or an earlier one, and the owner hasn't closed the page about it
    static var arrived: Bool {
        get { UserDefaults.standard.bool(forKey: arrivedKey) }
        set { if !newValue { for k in [arrivedKey, fileKey] { UserDefaults.standard.removeObject(forKey: k) } } }
    }
    /// The export the owner chose, if it is still there
    static var file: URL? {
        guard let b = UserDefaults.standard.data(forKey: fileKey) else { return nil }
        var old = false
        return try? URL(resolvingBookmarkData: b, bookmarkDataIsStale: &old)
    }
    static func deleteFile() throws {
        guard let f = file else { return }
        let opened = f.startAccessingSecurityScopedResource()
        defer { if opened { f.stopAccessingSecurityScopedResource() } }
        try FileManager.default.removeItem(at: f)
        UserDefaults.standard.removeObject(forKey: fileKey)
    }

    #if DEBUG && targetEnvironment(simulator)
    /// scripts/check-move-apps.sh: two real apps with different IDs. HR_MOVE=fill (something to move) | out (that, and the export) | in | look,
    /// HR_MOVE_FILE: the file, `<file>.done` says how it went.
    static func test() {
        let env = ProcessInfo.processInfo.environment
        guard let what = env["HR_MOVE"], let path = env["HR_MOVE_FILE"] else { return }
        let file = URL(fileURLWithPath: path)
        Task {
            var said = "ok"
            do {
                if what == "out" || what == "fill" {
                    let e = Ledger.shared
                    e.updateExtra("move-test") { $0.caption = "At the lake" }
                    e.addCloud(CloudItem(entryID: 7, hash: "h", name: "a.jpg", size: 1, fileHash: nil, parentID: nil, folder: "", mime: "image/jpeg", captured: nil, modified: Date(), thumbnail: nil, workspace: nil))
                    _ = FaceStore.shared.createPerson("Ada")
                    UserDefaults.standard.set(17, forKey: "freeup.days")
                }
                if what == "fill" {
                    said = Devices.shared.id ?? "?"
                } else if what == "out" {
                    rest(true)
                    let made = try await export(previews: true) { _ in }
                    try? FileManager.default.removeItem(at: file)
                    try FileManager.default.moveItem(at: made, to: file)
                    handOver()
                    said = "\(Devices.shared.id ?? "?") resting \(DrimeAPI.resting)"
                } else if what == "in" {
                    try await take(file) { _ in }
                } else {
                    let ada = FaceStore.shared.allPeople().contains { $0.name == "Ada" }
                    said = "\(Devices.shared.id ?? "?") arrived \(arrived) caption \(Ledger.shared.extra("move-test").caption ?? "-") cloud \(Ledger.shared.cloud.count) ada \(ada) days \(UserDefaults.standard.integer(forKey: "freeup.days"))"
                }
            } catch { said = "failed: \(error.localizedDescription)" }
            try? Data(said.utf8).write(to: URL(fileURLWithPath: path + ".done"), options: .atomic)
        }
    }
    #endif
}
