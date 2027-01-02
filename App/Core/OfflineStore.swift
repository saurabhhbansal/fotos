import Foundation
import Network
import Photos
import UIKit

/// Vorschaubilder dauerhaft auf dem iPhone – damit die Mediathek auch ohne Verbindung zum Server
/// durchblätterbar ist (wie „Speicher optimieren“ bei Apple: Vorschau da, Original nur mit Netz).
/// Liegt in Application Support (iOS räumt es nicht weg) und ist vom iPhone-Backup ausgenommen.
/// Datei je Objekt: `<id>_<thumbhash-Anfang>` – ändert der Server die Vorschau (Bearbeitung), passt der Name nicht mehr.
final class OfflineStore: @unchecked Sendable {
    static let shared = OfflineStore()
    enum Kind: String, CaseIterable { case thumbnail, preview }

    private let root: URL
    private let lock = NSLock()
    private var keys: [Kind: [String: String]] = [:]     // id → Dateiname
    private var sizes: [Kind: Int] = [:]
    private var scanned = false
    var ready: Bool { lock.withLock { scanned } }

    init() {
        root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("offline")
        for k in Kind.allCases { try? FileManager.default.createDirectory(at: root.appendingPathComponent(k.rawValue), withIntermediateDirectories: true) }
        var r = root; var v = URLResourceValues(); v.isExcludedFromBackup = true; try? r.setResourceValues(v)
        Task.detached(priority: .utility) { self.scan() }
    }

    /// Bestand einlesen (81 000 Dateien ≈ 0,3 s, im Hintergrund).
    private func scan() {
        writeLock.lock(); defer { writeLock.unlock() }
        var k: [Kind: [String: String]] = [:], s: [Kind: Int] = [:]
        for kind in Kind.allCases {
            var map: [String: String] = [:], total = 0
            let dir = root.appendingPathComponent(kind.rawValue)
            if let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
                for case let u as URL in e where !u.hasDirectoryPath {
                    let name = u.lastPathComponent
                    guard let us = name.firstIndex(of: "_") else { continue }
                    map[String(name[..<us])] = name
                    total += (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                }
            }
            k[kind] = map; s[kind] = total
        }
        lock.lock(); keys = k; sizes = s; scanned = true; lock.unlock()
        Task { @MainActor in OfflineSync.shared.kick() }
    }

    private func name(_ id: String) -> String? {
        // from the catalog: `ImageCache` knows only what the library has shown since the start – never a hidden photo
        guard let h = MediaSource.shared.item(id)?.token ?? ImageCache.shared.hash(id) else { return nil }
        let safe = String(h.prefix(12)).replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
        return "\(id)_\(safe)"
    }
    private func url(_ kind: Kind, _ name: String) -> URL {
        root.appendingPathComponent(kind.rawValue).appendingPathComponent(String(name.prefix(2))).appendingPathComponent(name)
    }

    /// Aktuelle Vorschau liegt auf dem iPhone?
    func has(_ kind: Kind, _ id: String) -> Bool {
        guard let n = name(id) else { return false }
        lock.lock(); defer { lock.unlock() }
        return keys[kind]?[id] == n
    }

    func data(_ kind: Kind, _ id: String) -> Data? {
        guard has(kind, id), let n = name(id) else { return nil }
        let u = url(kind, n)
        if kind == .preview { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: u.path) }   // für „älteste zuerst löschen“
        return try? Data(contentsOf: u)
    }

    private let writeLock = NSLock()
    /// Bytes of large previews outside the cache (the only offline picture of their item), as of the last clean-up
    private var protectedBytes = 0

    /// `optionalCopy`: a large preview of a photo that is only in Drime – part of the cache, within the owner's limit
    /// (the longest unseen makes room). Everything else is the item's only offline picture and always stored.
    func store(_ kind: Kind, _ id: String, _ d: Data, optionalCopy: Bool = false) {
        let cached = optionalCopy && kind == .preview
        if cached, !LargePreviews.stored { return }
        write(kind, id, d)
        if cached, let limit = LargePreviews.limitBytes, bytes(.preview) - lock.withLock({ protectedBytes }) > limit {
            Task { @MainActor in OfflineSync.shared.tidy(now: true) }
        }
    }

    private func write(_ kind: Kind, _ id: String, _ d: Data) {
        guard !d.isEmpty, let n = name(id) else { return }
        writeLock.lock(); defer { writeLock.unlock() }
        let u = url(kind, n)
        let before = lock.withLock { keys[kind]?[id] }.map { url(kind, $0) }
        let freed = before.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? 0
        try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? d.write(to: u, options: .atomic)) != nil else { return }
        lock.withLock {
            keys[kind, default: [:]][id] = n
            sizes[kind, default: 0] += d.count - freed
        }
        // it had another name: an older version of the picture
        if let before, before != u { try? FileManager.default.removeItem(at: before) }
    }

    /// Drops both previews of an item (its compressed copy in Photos took their place).
    func remove(_ id: String) { for kind in Kind.allCases { remove(kind, id) } }

    func remove(_ kind: Kind, _ id: String) {
        writeLock.lock(); defer { writeLock.unlock() }
        lock.lock(); let n = keys[kind]?.removeValue(forKey: id); lock.unlock()
        guard let n else { return }
        let u = url(kind, n)
        let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        try? FileManager.default.removeItem(at: u)
        lock.lock(); sizes[kind, default: 0] -= size; lock.unlock()
    }

    /// Counts as just used.
    func touch(_ kind: Kind, _ id: String) {
        guard has(kind, id), let n = name(id) else { return }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url(kind, n).path)
    }

    /// Bytes of one stored preview (info panel)
    func size(_ kind: Kind, _ id: String) -> Int? {
        guard has(kind, id), let n = name(id) else { return nil }
        return (try? url(kind, n).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
    }

    func count(_ kind: Kind) -> Int { lock.lock(); defer { lock.unlock() }; return keys[kind]?.count ?? 0 }
    /// How many of these items have one. Previews of what has left the library are not counted.
    func count(_ kind: Kind, among ids: Set<String>) -> Int {
        lock.withLock { keys[kind, default: [:]].keys.count(where: ids.contains) }
    }
    func bytes(_ kind: Kind) -> Int { lock.lock(); defer { lock.unlock() }; return sizes[kind] ?? 0 }

    // MARK: Large previews that are no longer needed (rules: PreviewPolicy)

    /// Where the item's picture comes from.
    private static func place(_ id: String) -> PreviewPolicy.Place {
        guard let it = MediaSource.shared.item(id) else { return .unknown }
        switch it.source {
        case .local(let lid): return .onIPhone(lid)
        case .freed: return it.standIn.map { .copyInPhotos($0) } ?? .onlyHere
        case .cloud: return .inDrime
        }
    }

    private func largeEntries() -> [PreviewPolicy.Entry] { largeSnapshots().entries }

    private func largeSnapshots() -> (entries: [PreviewPolicy.Entry], files: [String: (name: String, used: Date?)]) {
        var out: [PreviewPolicy.Entry] = []
        var files: [String: (name: String, used: Date?)] = [:]
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let e = FileManager.default.enumerator(at: root.appendingPathComponent(Kind.preview.rawValue),
                                                     includingPropertiesForKeys: Array(keys)) else { return (out, files) }
        for case let u as URL in e where !u.hasDirectoryPath {
            let fileName = u.lastPathComponent
            guard let us = fileName.firstIndex(of: "_") else { continue }
            let id = String(fileName[..<us]), v = try? u.resourceValues(forKeys: keys)
            let mtime = v?.contentModificationDate
            out.append(PreviewPolicy.Entry(id: id, place: Self.place(id), used: mtime ?? Date(), size: v?.fileSize ?? 0))
            files[id] = (fileName, mtime)
        }
        return (out, files)
    }

    private func removeIfUnchanged(_ kind: Kind, _ id: String, expected: (name: String, used: Date?)) -> Bool {
        writeLock.lock(); defer { writeLock.unlock() }
        lock.lock(); let current = keys[kind]?[id]; lock.unlock()
        guard let current, current == expected.name else { return false }
        let u = url(kind, current)
        let mtime = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard mtime == expected.used else { return false }
        let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        try? FileManager.default.removeItem(at: u)
        lock.lock()
        _ = keys[kind]?.removeValue(forKey: id)
        sizes[kind, default: 0] -= size
        lock.unlock()
        return true
    }

    /// Bytes of the cache: large previews of photos that are only in Drime
    func cacheBytes() -> Int { largeEntries().reduce(0) { $1.place.isCache ? $0 + $1.size : $0 } }

    /// Removes large previews whose item is on the iPhone again or has its compressed copy in Photos – after Photos
    /// has just confirmed that file – and what is beyond the limit of the cache. Small previews are never touched.
    /// Off the main thread, with the library loaded.
    func tidy() {
        guard ready else { return }
        let (entries, files) = largeSnapshots()
        let present = Self.inPhotos(entries.compactMap(\.place.photosID))
        let gone = Set(PreviewPolicy.removable(entries, present: present, limit: LargePreviews.limitBytes,
                                               keepAll: LargePreviews.keep, now: Date()))
        var removed = Set<String>()
        for id in gone {
            if let expected = files[id], removeIfUnchanged(.preview, id, expected: expected) { removed.insert(id) }
        }
        let kept = entries.reduce(0) { $1.place.isCache || removed.contains($1.id) ? $0 : $0 + $1.size }
        lock.withLock { protectedBytes = kept }
        if !removed.isEmpty { Log.note("large previews tidied: \(removed.count) removed") }
        tidyVideoCopies()
    }

    /// Small videos kept by an earlier version: leftovers once the video or its copy is in Photos.
    private func tidyVideoCopies() {
        let files = (try? FileManager.default.contentsOfDirectory(at: VideoCopies.dir, includingPropertiesForKeys: nil)) ?? []
        guard !files.isEmpty else { return }
        let owned = files.map { (file: $0, lid: Self.place($0.deletingPathExtension().lastPathComponent).photosID) }
        let present = Self.inPhotos(owned.compactMap(\.lid))
        for o in owned { if let l = o.lid, present.contains(l) { try? FileManager.default.removeItem(at: o.file) } }
    }

    /// Which of these are in the Photos library right now (without access: none, so nothing is removed)
    private static func inPhotos(_ lids: [String]) -> Set<String> {
        guard !lids.isEmpty else { return [] }
        var out = Set<String>()
        PHAsset.fetchAssets(withLocalIdentifiers: lids, options: PhotoIndex.fetchOptions(hidden: true))
            .enumerateObjects { a, _, _ in out.insert(a.localIdentifier) }
        return out
    }

    func clear() {
        writeLock.lock(); defer { writeLock.unlock() }
        for k in Kind.allCases {
            let d = root.appendingPathComponent(k.rawValue)
            try? FileManager.default.removeItem(at: d)
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        lock.lock(); keys = [:]; sizes = [:]; protectedBytes = 0; lock.unlock()
    }
}

/// The owner's choice for large previews (full screen) of photos that are only in Drime. Readable from any thread.
enum LargePreviews {
    static let limitKey = "offline.previewGB", keepKey = "offline.keepLarge"
    /// "Keep Large Previews Offline": never removed for space
    static var keep: Bool { UserDefaults.standard.bool(forKey: keepKey) }
    /// GB; 0 = no limit, below = none stored, nil = never chosen (`OfflineSync.tidy` then picks one that keeps all there is)
    static var limitGB: Int? { UserDefaults.standard.object(forKey: limitKey) as? Int }
    static var stored: Bool { keep || (limitGB ?? PreviewPolicy.defaultGB) >= 0 }
    static var limitBytes: Int? {
        guard !keep, let gb = limitGB, gb != 0 else { return nil }
        return gb < 0 ? 0 : gb << 30
    }
}

/// Ist der eigene Server gerade erreichbar? (aus den echten Anfragen, nicht geraten) + WLAN ja/nein.
@MainActor @Observable
final class Connectivity {
    static let shared = Connectivity()
    private(set) var serverOffline = false
    private(set) var onWiFi = false
    private(set) var expensive = false
    private(set) var constrained = false
    private(set) var checked = false
    var previewNetworkOK: Bool { onWiFi && !expensive && !constrained && !serverOffline }
    var networkWait: String? {
        if !checked { return "Checking connection…" }
        if serverOffline { return "No network connection" }
        if !onWiFi { return "Waiting for Wi-Fi" }
        if constrained { return "Low Data Mode is on for this network" }
        if expensive { return "Waiting for unmetered Wi-Fi" }
        return nil
    }
    private let monitor = NWPathMonitor()

    /// Returns once the app is in front and Drime can be reached (or the task was cancelled). Told by iOS; it looks itself only now and
    /// then, because "offline" also ends with a request that works.
    func untilBack() async {
        while !Task.isCancelled, UIApplication.shared.applicationState != .active || serverOffline {
            await withTaskGroup(of: Void.self) { g in
                for n in [UIApplication.didBecomeActiveNotification, Notification.Name("DrimeNetworkRestored")] {
                    g.addTask { for await _ in NotificationCenter.default.notifications(named: n).map({ _ in () }) { return } }
                }
                // (a request that failed says "offline" and no other one may follow that would say "back": try after a while)
                g.addTask { try? await Task.sleep(for: .seconds(20)) }
                await g.next()
                g.cancelAll()
            }
            if UIApplication.shared.applicationState == .active, serverOffline { return }     // the next try finds out
        }
    }

    init() {
        monitor.pathUpdateHandler = { p in
            let online = p.status == .satisfied
            let wifi = online && (p.usesInterfaceType(.wifi) || p.usesInterfaceType(.wiredEthernet))
            Task { @MainActor in
                let c = Connectivity.shared
                let wasEligible = c.previewNetworkOK
                let restored = online && (c.serverOffline || !c.checked || (!c.onWiFi && wifi))
                c.checked = true
                c.serverOffline = !online
                c.onWiFi = wifi
                c.expensive = p.isExpensive
                c.constrained = p.isConstrained
                if restored {
                    NotificationCenter.default.post(name: Notification.Name("DrimeNetworkRestored"), object: nil)
                }
                if online { RestoreOriginals.shared.kick() }
                if c.previewNetworkOK {
                    OfflineSync.shared.kick()
                    ClipCheck.shared.kick()
                    FileMarks.shared.kick()
                }
                else { OfflineSync.shared.stop() }
                // Connected again, or by a better network: what waited goes on. Each knows itself whether it may use mobile data.
                if restored || (!wasEligible && c.previewNetworkOK), UIApplication.shared.applicationState == .active {
                    BackupEngine.shared.runIfDue(); AlbumSync.shared.kick()
                    Task { await ShareInboxSender.shared.send() }
                }
            }
        }
        monitor.start(queue: .global(qos: .utility))
    }

    nonisolated static func report(_ error: Error?) {
        let offline: Bool
        if let e = error as? URLError {
            switch e.code {
            case .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .timedOut, .networkConnectionLost, .dnsLookupFailed,
                 .secureConnectionFailed, .internationalRoamingOff, .dataNotAllowed: offline = true
            default: return
            }
        } else if error == nil { offline = false } else { return }
        Task { @MainActor in
            let c = Connectivity.shared
            let wasOffline = c.serverOffline
            c.serverOffline = offline
            if wasOffline && !offline {
                OfflineSync.shared.kick()
                NotificationCenter.default.post(name: Notification.Name("DrimeNetworkRestored"), object: nil)
            }
        }
    }
}

/// Füllt den Offline-Speicher im Hintergrund mit den kleinen Vorschauen (~1 GB). Large ones are saved when a photo is
/// opened; all of them only on request (`downloadLarge`).
/// Nur im WLAN, nur solange die App offen ist oder der nächtliche Hintergrund-Auftrag läuft.
@MainActor @Observable
final class OfflineSync {
    static let shared = OfflineSync()
    var enabled = UserDefaults.standard.object(forKey: "offline.enabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: "offline.enabled"); enabled ? kick() : stop() }
    }
    /// Für Nicht-MainActor-Code (Bild-Cache): Offline-Speicher eingeschaltet?
    nonisolated static var enabledFlag: Bool { UserDefaults.standard.object(forKey: "offline.enabled") as? Bool ?? true }
    /// Limit of the cache of large previews in GB, 0 = none, -1 = store none
    var previewLimitGB = LargePreviews.limitGB ?? PreviewPolicy.defaultGB {
        didSet { UserDefaults.standard.set(previewLimitGB, forKey: LargePreviews.limitKey); tidy(now: true) }
    }
    /// Large previews of photos only in Drime stay on the iPhone whatever their size (chosen in an earlier version).
    var keepLarge = LargePreviews.keep {
        didSet { UserDefaults.standard.set(keepLarge, forKey: LargePreviews.keepKey); tidy(now: true) }
    }

    @ObservationIgnored private var lastTidy = Date.distantPast
    /// One clean-up at a time: while many previews arrive over the limit, each of them asks for one.
    @ObservationIgnored private var tidying = false
    @ObservationIgnored private var tidyAgain = false
    /// Clears out large previews that are done with (`OfflineStore.tidy`): a few times a day and after a change of
    /// the setting. Never while items are leaving Photos.
    func tidy(now: Bool = false) {
        guard now || Date().timeIntervalSince(lastTidy) > 6 * 3600,
              PhotoIndex.shared.ready, OfflineStore.shared.ready, !FreeUp.shared.removing else { return }
        guard !tidying else { tidyAgain = true; return }
        tidying = true
        lastTidy = Date()
        let undecided = LargePreviews.limitGB == nil
        Task {
            defer {
                tidying = false
                if tidyAgain { tidyAgain = false; tidy(now: true) }
            }
            if undecided {
                // First time with a limit: one that keeps every preview there is of photos only in Drime.
                let bytes = await Task.detached(priority: .utility) { OfflineStore.shared.cacheBytes() }.value
                if LargePreviews.limitGB == nil { previewLimitGB = PreviewPolicy.startLimit(cached: bytes); return }   // tidies
            }
            await Task.detached(priority: .utility) { OfflineStore.shared.tidy() }.value
            refreshStats()
        }
    }
    private(set) var running = false
    private(set) var failedCount = 0
    private(set) var failedVideos = 0
    @ObservationIgnored private var runID = UUID()
    private(set) var note = ""
    /// Held back while the person scrolls, zooms or watches (the grid gets the connection and the CPU then)
    private(set) var yielding = false
    /// Stopped because the iPhone has less than `minFree` left
    private(set) var lowSpace = false
    /// Loading the whole timeline and working out what is missing, before the first download
    private(set) var preparing = false
    /// Beim Scrollen/Zoomen keine Hintergrund-Downloads (Verbindungen und Rechenzeit gehören dann den Kacheln)
    @ObservationIgnored private var busyUntil = Date.distantPast
    func userBusy(_ on: Bool) { busyUntil = Date().addingTimeInterval(on ? 8 : 1) }
    /// Statistik für die Einstellungen (wird beim Laufen nachgeführt)
    private(set) var thumbs = 0
    private(set) var previews = 0
    private(set) var thumbBytes = 0
    private(set) var previewBytes = 0
    private(set) var total = 0
    @ObservationIgnored weak var timeline: TimelineStore?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// iPhone muss mindestens so viel frei behalten
    static let minFree: Int64 = 10 << 30

    /// Counted among the items that need a preview: originals and compressed copies in Photos are drawn from there and
    /// need nothing stored. The same rule as in `run` – what one counts and the other skips could never be finished.
    func refreshStats() {
        let s = OfflineStore.shared
        let all = timeline?.allLoaded ?? []
        if timeline?.version != seen || PhotoIndex.shared.version != seenIndex {
            seen = timeline?.version ?? -1
            seenIndex = PhotoIndex.shared.version
            idSet = Set(all.lazy.filter { MediaSource.shared.item($0.id)?.needsPreview == true }.map(\.id))
        }
        thumbs = s.count(.thumbnail, among: idSet); previews = s.count(.preview, among: idSet)
        thumbBytes = s.bytes(.thumbnail); previewBytes = s.bytes(.preview)
        total = idSet.count
    }
    @ObservationIgnored private var seen = -1
    @ObservationIgnored private var seenIndex = -1
    @ObservationIgnored private var idSet: Set<String> = []

    /// Nothing waits for these downloads: not in Low Power Mode or when the iPhone is hot. The app coming to the front starts them again.
    private var conditionsOK: Bool { powerWait == nil }
    var powerWait: String? {
        let p = ProcessInfo.processInfo
        if p.isLowPowerModeEnabled { return String(localized: "Paused in Low Power Mode") }
        return p.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue ? nil : String(localized: "Paused while the iPhone is hot")
    }
    /// Goes on as soon as Low Power Mode or the heat is over
    @ObservationIgnored private lazy var powerWatch = [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification].map {
        NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { if UIApplication.shared.applicationState == .active { OfflineSync.shared.kick() } }
        }
    }

    /// Bei Bedarf starten (WLAN da, eingeschaltet, Zeitleiste geladen); stoppt selbst ohne WLAN.
    func kick() {
        tidy()
        _ = powerWatch
        guard enabled, conditionsOK, !RestoreOriginals.shared.running, Connectivity.shared.previewNetworkOK, task == nil,
              let t = timeline, !t.allLoaded.isEmpty, !t.restoring, OfflineStore.shared.ready else { return }
        let id = UUID()
        runID = id
        task = Task {
            guard runID == id, !Task.isCancelled else { return }
            await run(t, id: id)
            guard runID == id else { return }
            task = nil; running = false; preparing = false; yielding = false
        }
    }
    func stop() {
        runID = UUID()
        task?.cancel(); task = nil
        running = false; yielding = false; preparing = false; note = ""
    }

    private func freeSpace() -> Int64 {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return (try? u.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? 0
    }

    /// Nachts im Hintergrund-Auftrag (nach dem Backup): laufen lassen, bis fertig oder iOS abbricht.
    func runAndWait() async {
        kick()
        while let t = task { await t.value }
    }

    private func run(_ t: TimelineStore, id: UUID) async {
        running = true; lowSpace = false; preparing = true; failedCount = 0; failedVideos = 0
        await t.loadAll()
        guard id == runID, !Task.isCancelled else { return }
        // items freed by an earlier version: their previews move into Photos as compressed copies
        while !Task.isCancelled, id == runID, enabled, conditionsOK, Connectivity.shared.onWiFi,
              Ledger.shared.records.values.contains(where: { $0.freed && $0.standIn == nil }) {
            guard await StandIn.migrate(limit: 100, videos: true) else { break }   // nothing left to try this session
        }
        let all = t.allLoaded
        let todo = await Task.detached(priority: .utility) {
            all.reversed().compactMap { item -> String? in
                // freed items with a compressed copy in Photos need nothing stored
                guard MediaSource.shared.item(item.id)?.needsPreview == true,
                      !OfflineStore.shared.has(.thumbnail, item.id) else { return nil }
                return item.id
            }
        }.value
        guard id == runID, !Task.isCancelled else { return }
        preparing = false
        refreshStats()
        var next = 0
        // Refill each free slot immediately. A slow video no longer blocks the whole batch.
        await withTaskGroup(of: String?.self) { group in
            var active = 0, finished = 0
            while next < todo.count || active > 0 {
                guard id == runID, !Task.isCancelled, enabled, conditionsOK, Connectivity.shared.previewNetworkOK else {
                    group.cancelAll(); return
                }
                if finished % 32 == 0, freeSpace() < Self.minFree {
                    lowSpace = true; group.cancelAll(); return
                }
                yielding = Date() < busyUntil
                let limit = 5
                while !yielding, next < todo.count, active < limit {
                    let asset = todo[next]; next += 1; active += 1
                    group.addTask(priority: .utility) {
                        await ImageCache.shared.fetchToStore(asset, .thumbnail)
                        return OfflineStore.shared.has(.thumbnail, asset) ? nil : asset
                    }
                }
                if active > 0, let failure = await group.next() {
                    guard id == runID else { return }
                    active -= 1; finished += 1
                    if let failure {
                        failedCount += 1
                        if MediaSource.shared.item(failure)?.asset.isVideo == true { failedVideos += 1 }
                    }
                    if finished % 32 == 0 { refreshStats() }
                } else if yielding {
                    // until the scrolling has been over for a moment, not four times a second
                    try? await Task.sleep(for: .seconds(max(0.25, busyUntil.timeIntervalSinceNow)))
                }
            }
        }
        guard id == runID else { return }
        refreshStats()
        note = ""
    }
}
