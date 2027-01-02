import Foundation
import UIKit
import Photos
import ImageIO
import CryptoKit
import BackgroundTasks
import UniformTypeIdentifiers

/// Backs up the iPhone's photos and videos to Drime like iCloud Photos: originals, same folder layout as Drime's
/// own app ("Camera uploads/<iPhone>/2026/09/IMG_1234.HEIC"), Live Photos linked, edits as IMG_E1234.
/// - Nothing is uploaded twice: files Drime's app (or any client sending a SHA-256) already uploaded are matched by
///   name and size in "Camera uploads" first (no file reads), then by content hash before any upload.
/// - Battery: two items at a time while the app is open, one in the background; small files go through an iOS
///   background session (the system sends them when it suits it, also after the app is suspended); the big night
///   run waits for power if "Only While Charging" is on and is skipped in Low Power Mode.
@MainActor @Observable
final class BackupEngine {
    static let shared = BackupEngine()
    nonisolated static let taskID = "org.homeroll.drime.backup"
    nonisolated static let refreshID = "org.homeroll.drime.refresh"
    /// Top folder Drime's mobile app uses for camera backups (same English name in every language).
    nonisolated static let cameraUploads = LocationRules.standard

    enum Phase: Equatable { case idle, scanning, uploading, done, failed(String) }

    var enabled = UserDefaults.standard.object(forKey: "backup.enabled") as? Bool ?? true { didSet { save() } }
    var wifiOnly = UserDefaults.standard.object(forKey: "backup.wifiOnly") as? Bool ?? true {
        didSet { save(); DrimeAPI.shared.allowsCellular = !wifiOnly }
    }
    var fullLibrary = UserDefaults.standard.bool(forKey: "backup.full") { didSet { save() } }
    var chargingOnly = UserDefaults.standard.bool(forKey: "backup.chargingOnly") { didSet { save(); schedule() } }
    /// Folder for this iPhone below "Camera uploads" (Drime's app names it after the phone), unless `BackupPlace` has another.
    var deviceFolder = UserDefaults.standard.string(forKey: "backup.deviceFolder") ?? "" { didSet { save() } }
    var importCutoff = UserDefaults.standard.object(forKey: "backup.importCutoff") as? Date { didSet { save() } }
    var lastRun = UserDefaults.standard.object(forKey: "backup.lastRun") as? Date
    /// Which albums are backed up
    private(set) var scope = BackupScope.load()
    /// Not in Drime because the owner left them out (`scope`), as of the last plan
    private(set) var leftOut: Set<String> = []
    /// Nothing is uploaded: an album to leave out can't be looked into without access to all photos
    private(set) var scopeUnsure = false
    /// Being sent right now, by the identifier in Photos: how much of it has gone out (0 … 1)
    private(set) var uploading: [String: Double] = [:]
    /// nil: it is no longer being sent
    private func sending(_ local: String, _ share: Double?) {
        uploading[local] = share
        BackupBadges.shared.moved(local)
    }
    /// From the upload itself. A late word about an item that is already through changes nothing.
    func sent(_ share: Double, of local: String) {
        if uploading.keys.contains(local) { sending(local, share) }
    }
    /// So many uploads run side by side while the app has the time for it
    nonisolated static let sideBySide = 2
    /// Something changed during the run: once it is through, it goes again
    @ObservationIgnored private var rerun = false

    private(set) var consented = UserDefaults.standard.bool(forKey: "backup.consented")
    /// First launch: ask once (connect Drime, back up or not) instead of uploading unasked.
    var needsConsent: Bool { !consented }
    var connected: Bool { DrimeAPI.shared.isConnected }
    func consent(_ yes: Bool) {
        consented = true
        UserDefaults.standard.set(true, forKey: "backup.consented")
        enabled = yes && connected
        if enabled { start() } else { browse() }
        schedule()
        Task { await ShareInboxSender.shared.send() }   // waited for the answer
    }

    /// Disconnected, or the settings came to another device: nothing is uploaded or shown before the question was answered again.
    func startOver() {
        consented = false
        UserDefaults.standard.set(false, forKey: "backup.consented")
        enabled = false; deviceFolder = ""
        browsing = .none
        BackupPlace.shared.startOver(folder: true)
    }
    /// Signed in with nothing known about this Drime: which library, and back up or not, is asked first.
    func askAgain() {
        consented = false
        UserDefaults.standard.set(false, forKey: "backup.consented")
    }

    private(set) var pausedUntil = UserDefaults.standard.object(forKey: "backup.pausedUntil") as? Date
    var paused: Bool { pausedUntil.map { $0 > Date() } ?? false }
    /// Items whose current version is not in Drime: exactly what `BackupPlan` lists, less what is done since
    /// (from the last run until this launch has looked itself).
    private(set) var pending = UserDefaults.standard.object(forKey: "backup.pending") as? Int
    /// The same items, newest first (for the list "Not Backed Up")
    private(set) var pendingItems: [String] = []
    @ObservationIgnored private var remaining: Set<String> = []
    @ObservationIgnored private(set) var planned = false
    /// Those that would be sent now: failed ones wait for their next try. nil: never counted
    var waiting: Int? {
        guard planned else { return pending }
        let issues = BackupIssues.shared.all, now = Date()
        return remaining.count { issues[$0]?.due(now) ?? true }
    }
    /// All of Drime is being listed (`reconcileIfDue`)
    @ObservationIgnored private(set) var listing = false
    @ObservationIgnored private var plain: Set<String> = []

    var phase: Phase = .idle { didSet { keepAwake() } }
    /// This run's work: without items iOS is sending in the background or failed ones waiting for their next try
    var total = 0
    var finished = 0
    var uploaded = 0
    var duplicates = 0
    /// What "uploaded" was made of in the last run: originals Drime did not have vs. only a Live Photo's motion
    /// or an edited version of a photo whose original was already there.
    var uploadedOriginals = 0
    var uploadedCompanions = 0
    var failed = 0
    var current = ""
    var running: Bool { phase == .scanning || phase == .uploading }
    var background = 0
    /// Handed to iOS in this run (background): uploads on its own, recorded by `adopt`
    @ObservationIgnored var handedOff = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The next run was asked for by hand: it also tries items that failed lately
    @ObservationIgnored private var tryAll = false
    /// Someone waits for the result: a haptic tells it
    @ObservationIgnored private var asked = false
    @ObservationIgnored private var failuresInARow = 0
    /// Nothing more can be uploaded now (token rejected, Drime or iPhone full, no connection): why
    @ObservationIgnored private var stopReason: String?

    /// While backing up with the app open on the charger, the screen stays on (iOS stops uploads at auto-lock).
    /// (a memory that plays needs it too)
    var memoryPlaying = false { didSet { if memoryPlaying != oldValue { keepAwake() } } }
    func keepAwake() {
        let front = UIApplication.shared.applicationState == .active
        // hiding, freeing up, restoring: iOS lets that go on only while the app is in front, also on battery
        ScreenAwake.set(.work, front && (running && ScreenAwake.plugged || PrivateHide.Progress.shared.running || FreeUp.shared.removing || RestoreOriginals.shared.running))
        ScreenAwake.set(.memory, front && memoryPlaying)
    }

    private func save() {
        let d = UserDefaults.standard
        d.set(enabled, forKey: "backup.enabled"); d.set(wifiOnly, forKey: "backup.wifiOnly"); d.set(fullLibrary, forKey: "backup.full")
        d.set(importCutoff, forKey: "backup.importCutoff"); d.set(chargingOnly, forKey: "backup.chargingOnly")
        d.set(deviceFolder, forKey: "backup.deviceFolder")
    }

    // MARK: Background

    nonisolated static func registerBackgroundTask() {
        whenWoken(for: taskID) { $0.longRun($1) }
        whenWoken(for: refreshID) { $0.shortRun($1) }
    }
    private nonisolated static func whenWoken(for id: String, _ work: @escaping @MainActor (BackupEngine, BGTask) -> Void) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) {
            nonisolated(unsafe) let given = $0      // iOS hands it over on the main queue, as asked
            MainActor.assumeIsolated { work(shared, given) }
        }
    }

    /// Short wake-up (~30 s): hand new small photos to the background session; they finish without the app.
    private func shortRun(_ t: BGTask) {
        schedule()   // first: the next wake-up must not hang on this one ending well
        let end = TaskEnd(t)
        if connected, !paused { Task { await ShareInboxSender.shared.send() } }
        t.expirationHandler = {
            end.soon()
            Task { @MainActor in
                if !LongWork.inFrontOrGranted { BackupEngine.shared.cancel(); AlbumSync.shared.stop() }
                end.now(false)
            }
        }
        let began = Date(), before = awayTotal
        Task {
            let low = ProcessInfo.processInfo.isLowPowerModeEnabled
            let agents = Task { if !low { await AgentCenter.refresh(seconds: 22) } }   // changes AI assistants left in Drime
            let albums = Task { if !low { await AlbumSync.shared.wake(seconds: 22) } }   // new photos in synced shared albums
            if enabled, !paused, !running, !ProcessInfo.processInfo.isLowPowerModeEnabled {
                hurried = true
                defer { hurried = false }
                start()
                // `task`, not `running`: the run begins a moment after `start` (this cancelled it before it did anything)
                for _ in 0..<44 where task != nil || ShareInboxSender.shared.sending { try? await Task.sleep(for: .seconds(0.5)) }
                if !LongWork.inFrontOrGranted { cancel() }
            }
            await agents.value
            await albums.value
            BackgroundHistory.shared.add(.refresh, saved: awayTotal - before + handedOff, seconds: Int(Date().timeIntervalSince(began)))
            WorkStatus.publish()
            end.now(true)
        }
    }

    /// Tells iOS once that a background task is over.
    private final class TaskEnd: @unchecked Sendable {
        private let lock = NSLock()
        private var task: BGTask?
        init(_ t: BGTask) { task = t }
        func now(_ ok: Bool) {
            let t = lock.withLock { () -> BGTask? in defer { task = nil }; return task }
            t?.setTaskCompleted(success: ok)
        }
        /// The time is up: the work is stopped on the main thread first, but iOS ends an app that has not answered after a few
        /// seconds. If the main thread is busy for that long, it gets its answer without it.
        func soon() { DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2) { self.now(false) } }
    }
    /// A wake-up of half a minute: long videos would only be started over and over
    @ObservationIgnored private var hurried = false

    /// Long run (minutes) when iOS decides: usually at night, on Wi-Fi, on the charger.
    private func longRun(_ t: BGTask) {
        schedule()   // first: the next night must not hang on this one ending well
        let end = TaskEnd(t)
        LongWork.night = true
        let began = Date(), before = awayTotal
        let work = Task {
            if !ProcessInfo.processInfo.isLowPowerModeEnabled { await RestoreOriginals.shared.wake() }   // before anything else, if one is on its way
            // (with the backup off it only runs for the synced shared albums)
            if enabled, !paused, !ProcessInfo.processInfo.isLowPowerModeEnabled {
                // through `start`, so that `cancel` reaches it when iOS ends the time
                start()
                await task?.value
                await OptimizeStorage.shared.prepare(limit: 3000)
                if !Task.isCancelled { await PrivateHide.resume() }   // proven at night, removed when the app is opened
            }
            if !Task.isCancelled, !ProcessInfo.processInfo.isLowPowerModeEnabled { await AlbumSync.shared.wake(seconds: 20 * 60) }
            if enabled, !Task.isCancelled { await OfflineSync.shared.runAndWait() }
            BackgroundHistory.shared.add(.night, saved: awayTotal - before + handedOff, seconds: Int(Date().timeIntervalSince(began)))
            WorkStatus.publish()
            LongWork.night = false
            end.now(phase == .done || !enabled)
        }
        t.expirationHandler = {
            end.soon()
            Task { @MainActor in
                LongWork.night = false
                if !LongWork.inFrontOrGranted {
                    BackupEngine.shared.cancel(); OfflineSync.shared.stop(); PrivateHide.stop(); AlbumSync.shared.stop(); RestoreOriginals.shared.stop(); work.cancel()
                }
                end.now(false)
            }
        }
    }

    func schedule() {
        guard enabled || AlbumSync.shared.active || RestoreOriginals.shared.active, connected else {
            for id in [Self.taskID, Self.refreshID] { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id) }
            return
        }
        let long = BGProcessingTaskRequest(identifier: Self.taskID)
        long.requiresNetworkConnectivity = true
        long.requiresExternalPower = chargingOnly
        let short = BGAppRefreshTaskRequest(identifier: Self.refreshID)
        for (request, minutes) in [(long, 15.0), (short, 30.0)] as [(BGTaskRequest, Double)] {
            request.earliestBeginDate = .now + minutes * 60
            try? BGTaskScheduler.shared.submit(request)
        }
    }

    var waitingForPower: Bool {
        guard chargingOnly else { return false }
        let phone = UIDevice.current
        phone.isBatteryMonitoringEnabled = true
        return ![.charging, .full].contains(phone.batteryState)
    }

    var blocked: Bool {
        let network = Connectivity.shared
        return waitingForPower || (network.checked && (network.serverOffline || (wifiOnly && !network.previewNetworkOK)))
    }

    /// The last look at Drime with the backup off, for the Backup page
    enum Browsing: Equatable { case none, looking, found(Int, Date), failed(String, Date) }
    private(set) var browsing = Browsing.none
    @ObservationIgnored private var browseBegan = Date.distantPast

    /// Why `browse` does nothing now. nil: it can
    private func browseWaits() -> String? {
        let net = Connectivity.shared
        if enabled { return "the backup is on" }
        if !connected { return "not connected" }
        if needsConsent { return "not asked yet" }
        if RestoreOriginals.shared.running { return "originals are being restored" }
        if net.checked, net.serverOffline { return "Drime can't be reached" }
        if net.checked, wifiOnly, !net.previewNetworkOK { return "waiting for Wi-Fi" }
        return nil
    }

    /// Backup off, as on an iPad that only shows what the iPhone backed up: Drime is still listed, nothing is uploaded.
    /// Every quarter of an hour at most, so new photos of the other device turn up (`now`: at once).
    func browse(now: Bool = false) {
        guard Self.browses else { return }
        if let why = browseWaits() {
            if now { Log.note("browse: not now – \(why)") }
            return
        }
        if let old = task {
            // one that hangs must not keep every later one from running
            guard now || Date().timeIntervalSince(browseBegan) > 10 * 60 else { return }
            Log.note("browse: the one under way since \(Int(Date().timeIntervalSince(browseBegan))) s is given up, once more")
            browseBegan = Date()
            old.cancel()
            Task { await old.value; if task == nil { browse(now: true) } }
            return
        }
        guard !running, now || relist || HiddenSync.due || Date().timeIntervalSince(lastListing ?? .distantPast) > 15 * 60 else { return }
        task = Task {
            phase = .scanning; browsing = .looking
            let began = Date()
            browseBegan = began
            Log.note("browse: looking at Drime")
            do {
                try await DrimeLayout.shared.prepare()
                try await reconcileIfDue(force: true)
                try Task.checkCancellation()
                browsing = .found(Ledger.shared.cloud.count, Date())
                Log.note("browse: done after \(Int(Date().timeIntervalSince(began))) s, \(Ledger.shared.cloud.count) files")
            } catch {
                let ended = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
                browsing = ended ? .none : .failed(error.localizedDescription, Date())
                Log.note("browse: \(ended ? "ended" : "Drime not listed") after \(Int(Date().timeIntervalSince(began))) s – \((error as NSError).code)")
            }
            current = ""
            phase = .idle
            task = nil
            if enabled { start() }   // switched on meanwhile
        }
    }
    /// Another folder was chosen: from now on uploads go there. The old one stays part of the library.
    func locationChanged() async {
        invalidateListing(); relist = true
        try? await DrimeLayout.shared.prepare()
        WidgetFeeder.syncAccess()
        guard !needsConsent else { return }   // chosen before the first backup: nothing starts by itself
        if enabled {
            if running || task != nil { rerun = true } else { start() }
        } else { browse(now: true) }
    }
    /// Other albums were chosen: a run under way begins again with them, and what iOS has not sent of the others is not sent.
    func choose(_ s: BackupScope) {
        guard s != scope else { return }
        scope = s; s.save()
        BackupBadges.shared.recount()
        guard enabled, connected, !needsConsent else { return }
        if running || task != nil { rerun = true; cancel(); return }
        start()
        if task == nil {   // paused, or waiting for Wi-Fi or power
            Task {
                await refreshPending()
                await BackgroundUploader.shared.cancel(leftOut)
                background = await BackgroundUploader.shared.activeLocalIDs().count
            }
        }
    }
    /// Before the first run since the app was opened the folders in Drime are not known yet: hiding failed then.
    func openLayout() async {
        if DrimeLayout.shared.root == nil, connected, !needsConsent { try? await DrimeLayout.shared.prepare() }
    }
    /// The self-test lists Drime itself
    static var browses = true

    func runIfDue() {
        if !enabled { browse(); return }
        guard enabled, connected, !paused, !running, !needsConsent,
              Date().timeIntervalSince(lastRun ?? .distantPast) > 30 else { return }
        start()
    }

    /// Photos has something new, or has something no longer
    func photosChanged() {
        let mayRun = enabled && connected && !paused && !needsConsent
        if mayRun, running { rerun = true } else if mayRun { start() }
    }

    func start() {
        guard !running, !paused, connected, !needsConsent, task == nil, !blocked, !RestoreOriginals.shared.running else { return }
        task = Task {
            defer {
                task = nil
                // Resume or Back Up Now was tapped while a stopped run was still ending
                if rerun, UIApplication.shared.applicationState == .active { rerun = false; start() }
            }
            guard !Task.isCancelled else { return }
            // Keep going for a while when the app goes to the background; what is not finished comes next time.
            let awake = BackgroundTime.begin("backup") {
                guard !LongWork.shared.granted, !LongWork.night else { return }   // iOS gave it more than these seconds
                LongWork.shared.outOfTime()
                BackupEngine.shared.cancel()
            }
            // still at it after a moment (a short check needs no more than those seconds)
            let longer = Task { try await Task.sleep(for: .seconds(3)); LongWork.shared.carryOn() }
            defer { longer.cancel() }
            repeat { rerun = false; await run() } while rerun && !Task.isCancelled
            if asked, !Task.isCancelled, UIApplication.shared.applicationState == .active {
                if case .failed = phase { Haptics.warning() }
                else if phase == .done { if failed > 0 { Haptics.warning() } else { Haptics.success() } }
            }
            if !rerun { asked = false }
            awake.end()
        }
    }

    /// "Back Up Now": everything not in Drime, also items that failed a moment ago.
    func startNow() {
        tryAll = true; asked = true
        if running || task != nil { rerun = true; return }
        guard enabled, connected, !paused, !blocked else { tryAll = false; asked = false; Haptics.warning(); return }
        start()
    }

    /// One failed item again (with whatever else is due).
    func retry(_ lid: String) {
        BackupIssues.shared.retrySoon(lid)
        asked = true
        if running || task != nil { rerun = true; return }
        guard enabled, connected, !paused, !blocked else { asked = false; Haptics.warning(); return }
        start()
    }

    func pause(for seconds: TimeInterval = 24 * 3600) {
        pausedUntil = Date(timeIntervalSinceNow: seconds)
        UserDefaults.standard.set(pausedUntil, forKey: "backup.pausedUntil")
        cancel()
        BackgroundUploader.shared.cancelAll()
        background = 0
    }

    #if DEBUG
    func demo(_ s: String) {
        total = 988; finished = 312; lastRun = Date(timeIntervalSinceNow: -300)
        switch s {
        case "uploading": phase = .uploading; LongWork.shared.begin(total)
        case "paused": pausedUntil = Date(timeIntervalSinceNow: 3600)
        case "failed": phase = .failed("Drime")
        default: total = 0; finished = 0; phase = .done
        }
    }
    #endif

    func resume() {
        pausedUntil = nil
        UserDefaults.standard.removeObject(forKey: "backup.pausedUntil")
        if case .failed = phase { phase = .idle }
        startNow()
    }

    func cancel() { task?.cancel() }

    // MARK: Run

    func run() async {
        guard !running, !paused, enabled, connected, !blocked else { return }
        let everything = tryAll
        tryAll = false
        total = 0; finished = 0; uploaded = 0; duplicates = 0; failed = 0; current = ""; handedOff = 0
        uploadedOriginals = 0; uploadedCompanions = 0; failuresInARow = 0; stopReason = nil
        phase = .scanning
        DrimeAPI.shared.allowsCellular = !wifiOnly
        let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard auth == .authorized || auth == .limited else {
            phase = .failed(String(localized: "Kein Zugriff auf Fotos – in den Einstellungen erlauben.")); return
        }
        do {
            try await DrimeLayout.shared.prepare()
            // Listing all of Drime can take longer than iOS leaves an app that is not in front: first count what waits, which decides
            // whether to ask for more time (`LongWork.carryOn`)
            if listingDue, pending != nil { await apply(await makePlan()) }
            try await reconcileIfDue()
            if DrimeLayout.shared.missing { throw BackupError.folderGone }
        } catch is CancellationError {
            phase = .idle; return
        } catch let e as URLError where e.code == .cancelled {
            phase = .idle; return
        } catch {
            phase = .failed(error.localizedDescription); return
        }
        await Self.sweepLeftovers()

        let plan = await makePlan()
        guard !Task.isCancelled else { phase = .idle; return }
        await apply(plan)
        // App open: what iOS has not begun to send in the background is sent now instead (iOS may hold it for hours,
        // and those items stood there as "pending" however often a backup was started).
        let inFlight = LongWork.inFrontOrGranted
            ? await BackgroundUploader.shared.takeBack(due: remaining)
            : await BackgroundUploader.shared.activeLocalIDs()
        background = inFlight.count
        let issues = BackupIssues.shared.all, now = Date()
        let due = plan.items.filter { !inFlight.contains($0.lid) && (everything || issues[$0.lid]?.due(now) ?? true) }
        // In the background the time may end at any moment: photos first and short videos before long ones. One long video
        // at the front was started anew on every wake-up, and nothing behind it was ever sent.
        let list = LongWork.inFront ? due : BackupRules.forShortTime(due, hurried: hurried, seconds: \.seconds)
        total = list.count
        if total > 0 { phase = .uploading; LongWork.shared.begin(total) }
        var outbox = Outbox(list, isVideo: \.video)
        await withTaskGroup(of: (lid: String, last: Bool).self) { group in
            var going: [String: Bool] = [:]     // being sent; true: a video
            var over = false
            while true {
                while !over, !Task.isCancelled, !blocked, going.count < (LongWork.inFrontOrGranted ? Self.sideBySide : 1),
                      let item = outbox.next(videoToo: !going.values.contains(true)) {
                    going[item.lid] = item.video
                    group.addTask { (item.lid, await BackupEngine.shared.backupOne(item)) }
                }
                guard let done = await group.next() else { break }
                going[done.lid] = nil
                over = over || done.last
            }
        }
        await dropReplacedEdits()
        current = ""
        // "5 of 5" stands for a moment: the state changed with the last item, so the line always seemed to end at "4 of 5"
        if total > 0, finished >= total, stopReason == nil, LongWork.inFront { try? await Task.sleep(for: .seconds(1.2)) }
        if !Task.isCancelled, !blocked {
            lastRun = Date(); UserDefaults.standard.set(lastRun, forKey: "backup.lastRun")
        }
        publishPending()
        if let stopReason { phase = .failed(stopReason) }
        else if Task.isCancelled || (blocked && finished < total) { phase = .idle }
        else { phase = .done }   // items that failed keep their reason (BackupIssues)
        BackupBadges.shared.recount()
        PhotoIndex.shared.ledgerChanged()
        WorkStatus.publish()
        toldIfDone()
        // a few more items ready for Free Up Space (the night run does the bulk)
        if UIApplication.shared.applicationState == .active, !Task.isCancelled { Task { await OptimizeStorage.shared.prepare(limit: 100) } }
    }

    // MARK: What is left

    private func makePlan() async -> BackupPlan {
        // Counted as backed up by an earlier version although only the picture of the Live Photo is in Drime
        let cloud = Ledger.shared.cloud
        var halves = Set<String>()
        for r in Ledger.shared.records.values where r.alternateOnly == true && !r.freed && r.liveEntryID == nil {
            if let v = r.alternates?.compactMap({ cloud[$0] }).first(where: \.isVideo) {
                guard cloud[r.entryID]?.isVideo == false else { continue }
                var x = r
                x.liveEntryID = v.entryID; x.liveEntryHash = v.hash; x.alternates = r.alternates?.filter { $0 != v.entryID }
                Ledger.shared.save(x)
            } else { halves.insert(r.localID) }
        }
        return await BackupPlan.make(records: Ledger.shared.records, standIns: Ledger.shared.markedCopies.union(Ledger.shared.standIns.keys),
                              halves: halves, cutoff: fullLibrary ? nil : importCutoff, plain: plain, scope: scope)
    }

    private func apply(_ plan: BackupPlan) async {
        plain = plan.plain
        remaining = Set(plan.items.map(\.lid))
        pendingItems = plan.items.map(\.lid)
        planned = true
        scopeUnsure = plan.unsure
        if leftOut != plan.leftOut { leftOut = plan.leftOut; BackupBadges.shared.recount() }
        BackupIssues.shared.keep(only: remaining)
        publishPending()
        if plan.copies > 0 { Log.note("backup: \(plan.copies) compressed copies without a record left out") }
        // favorites, albums, reverted edits: nothing to upload, only to note
        for (i, n) in plan.noted.enumerated() {
            if var r = Ledger.shared.record(local: n.lid), !r.freed, r.modified < n.modified {
                r.setEdit(nil, modified: n.modified, several: othersMayShow(r.editedEntryID))
                Ledger.shared.save(r)
            }
            if i % 50 == 49 { await Task.yield() }
        }
    }

    /// Counts again without uploading (Backup opened): deleted or changed items since the last run.
    func refreshPending() async {
        let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard !running, connected, auth == .authorized || auth == .limited else { return }
        let plan = await makePlan()
        guard !running else { return }
        await apply(plan)
    }

    /// Disconnected: what waited, and when Drime was listed, was about this account.
    func forgetCount() {
        planned = false; pending = nil; pendingItems = []; remaining = []
        UserDefaults.standard.removeObject(forKey: "backup.pending")
        invalidateListing()
        GoneFromDrime.shared.recount()
    }

    private func publishPending() {
        guard planned else { return }
        if pending != remaining.count { pending = remaining.count }
        UserDefaults.standard.set(remaining.count, forKey: "backup.pending")
        if pendingItems.count != remaining.count { pendingItems = pendingItems.filter { remaining.contains($0) } }
    }

    /// In Drime now (or gone from the library, or never meant to go there)
    private func settled(_ lid: String) {
        BackupIssues.shared.clear(lid)
        if remaining.remove(lid) != nil { pending = remaining.count }
    }

    /// Only one at a time sends an item: waits for whoever is at it, then marks it as being sent here (the caller takes the mark
    /// away again). false: cancelled, or the other one still isn't done after ten minutes.
    private func claim(_ lid: String) async -> Bool {
        var waited = 0
        while uploading[lid] != nil, waited < 1200, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(500)); waited += 1 }
        guard uploading[lid] == nil, !Task.isCancelled else { return false }
        uploading[lid] = 0
        return true
    }

    /// Backs these items up now, in the foreground (Hide needs them in Drime before they leave Photos).
    /// Waits for an upload of the same item that is already under way. Returns the ones whose current version is
    /// in Drime afterwards.
    func backUpNow(_ lids: [String]) async -> Set<String> {
        await openLayout()
        func fetch(_ lid: String) -> PHAsset? {
            PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject
        }
        /// Those whose current version is in Drime
        func done() async -> Set<String> {
            Set(await PhotoIndex.assets(lids).filter { currentVersionBackedUp($0) && !lost($0.localIdentifier) }.map(\.localIdentifier))
        }
        func lost(_ lid: String) -> Bool { Ledger.shared.record(local: lid)?.lost != nil }
        let before = await done()
        if before.count == Set(lids).count { return before }
        if connected, !needsConsent {
            for lid in lids where !before.contains(lid) {
                guard !Task.isCancelled, let a = fetch(lid), !currentVersionBackedUp(a) || lost(lid) else { continue }
                guard await claim(lid) else { continue }
                defer { uploading[lid] = nil }
                if currentVersionBackedUp(a), !lost(lid) { continue }
                let res = PHAssetResource.assetResources(for: a)
                do {
                    if lost(lid) { _ = try await again(a, res) }
                    else if Ledger.shared.record(local: lid) != nil { _ = try await backupEdit(a, res) }
                    else { _ = try await backup(a, res, handOffAllowed: false) }
                    settled(lid); publishPending()
                } catch {
                    HideWatch.shared.failed(lid, error)
                    Log.note("backup now: not backed up – \(error.localizedDescription)")
                }
            }
        }
        return await done()
    }

    /// The record says "backed up", but Drime could not prove its file: sent again unless Drime still has these bytes.
    /// A damaged file is no backup, although Drime still finds it by the photo's hash.
    func backUpAgain(_ a: PHAsset) async -> Bool {
        await openLayout()
        guard await claim(a.localIdentifier) else { return false }
        defer { uploading[a.localIdentifier] = nil }
        do {
            // (replaced once: if Drime can't confirm the new file either, it is not sent over and over)
            let damaged = resent.contains(a.localIdentifier) ? [] : FreeUp.damaged
            let replaces = Ledger.shared.record(local: a.localIdentifier)?.entries.contains(where: damaged.contains) == true
            _ = try await again(a, PHAssetResource.assetResources(for: a), not: damaged)
            if replaces { resent.insert(a.localIdentifier) }
            return true
        } catch {
            HideWatch.shared.failed(a.localIdentifier, error)
            Log.note("backup again: not backed up – \(error.localizedDescription)")
            return false
        }
    }

    /// Photos of which a damaged file in Drime was replaced since the app was started
    @ObservationIgnored private var resent = Set<String>()

    private func again(_ a: PHAsset, _ res: [PHAssetResource], not excluded: Set<Int64> = []) async throws -> Bool {
        let old = Ledger.shared.record(local: a.localIdentifier)
        let isNew = try await backup(a, res, handOffAllowed: false, not: excluded)
        if let old, var r = Ledger.shared.record(local: a.localIdentifier) {
            // the photo's other forms in Drime stay part of it (they would show as items of their own)
            r.files = old.files; r.frames = old.frames
            let others = Set(old.entries).subtracting(r.entries)
            if !others.isEmpty { r.alternates = others.sorted() }
            Ledger.shared.save(r)
        }
        return isNew
    }

    /// Hide: uploads the files of a photo that the backup leaves out, and all files of the other frames of its burst.
    /// What Drime has already is not sent again (but for `damaged` ones). The record knows each file before it
    /// is sent, so none ever shows as a photo of its own.
    func backUpParts(_ a: PHAsset, others: [PHAsset], not damaged: Set<Int64>) async throws {
        let lid = a.localIdentifier
        guard let first = Ledger.shared.record(local: lid) else { throw BackupError.noOriginal }
        let old = first.files ?? []
        var files: [PhotoFile] = []
        func save(_ list: [PhotoFile], _ frames: [PhotoFrame]?) throws {
            guard var r = Ledger.shared.record(local: lid) else { throw BackupError.noOriginal }
            r.files = list.isEmpty ? nil : list; r.frames = frames
            if r != Ledger.shared.record(local: lid) { Ledger.shared.save(r) }
        }
        var folder: DrimeLayout.Folder?
        for (n, asset) in ([a] + others).enumerated() {
            let res = PHAssetResource.assetResources(for: asset)
            // iOS is still making the final picture (right after it was taken)
            guard !res.isEmpty, !res.contains(where: { $0.type.rawValue == PhotoFile.Kind.proxy }) else { throw BackupError.noOriginal }
            let name = res.first { $0.type == .photo || $0.type == .video }?.originalFilename ?? first.name
            for x in res where n > 0 || !PhotoParts.inBackup(x.type.rawValue, first, video: a.mediaType == .video) {
                if folder == nil { folder = try await DrimeLayout.shared.folder(for: a) }
                guard let folder else { throw BackupError.noOriginal }
                let sent = try await send(x, of: asset, folder: folder, network: true, kind: "part", assetID: first.assetID, name: name, not: damaged) { sha in
                    try save(files + [PhotoFile(frame: n, type: x.type.rawValue, sha: sha, name: x.originalFilename)] + old, first.frames)
                }
                files.append(PhotoFile(frame: n, type: x.type.rawValue, entry: sent.entry.id, hash: sent.entry.hash, sha: sent.sha256, name: x.originalFilename,
                                       mine: sent.isNew || PhotoFile.isPart(sent.entry.name, sha: sent.sha256)))
                try save(files + old, first.frames)
            }
        }
        try save(files, others.isEmpty ? nil : others.map(PhotoParts.frame))
        // left by an earlier try, before the photo was edited: nobody needs them
        let now = Set(files.map(\.entry))
        await PhotoParts.trash(first.hideEntries.subtracting(now))
    }

    /// Not about this item: every other one would fail too
    nonisolated static func stops(_ e: Error) -> Bool {
        guard let d = e as? DrimeError else { return false }
        if case .http(401, _) = d { return true }
        return d == .storageFull || d == .notConnected
    }

    nonisolated static func reason(_ e: Error) -> (kind: BackupIssue.Kind, text: String) {
        if let b = e as? BackupError {
            switch b {
            case .noOriginal: return (.file, "Photos has no original file for this item")
            case .onlyInICloud, .stalled: return (.icloud, "The original is in iCloud and couldn’t be downloaded")
            case .folderGone: return (.server, b.localizedDescription)
            }
        }
        if let d = e as? DrimeError {
            switch d {
            case .http(let c, _) where c == 429 || c >= 500: return (.server, d.localizedDescription)
            case .http, .tooLarge, .integrity: return (.file, d.localizedDescription)
            case .notConnected, .storageFull, .invalidResponse: return (.server, d.localizedDescription)
            }
        }
        let ns = e as NSError
        return BackupRules.reason(domain: ns.domain, code: ns.code, text: ns.localizedDescription)
    }

    private func note(_ e: Error, _ lid: String, name: String) {
        let why = Self.reason(e)
        BackupIssues.shared.add(lid, name: name, kind: why.kind, reason: why.text)
        Log.note("backup: item failed – \(why.kind.rawValue)")
    }

    /// The item as Photos has it now. nil: there is nothing to send any more.
    private func stillDue(_ item: BackupPlan.Item) -> (photo: PHAsset, files: [PHAssetResource])? {
        let photo = PHAsset.fetchAssets(withLocalIdentifiers: [item.lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject
        // deleted since the plan was made, or recorded meanwhile (a background upload arrived)
        guard let photo, item.half || !currentVersionBackedUp(photo) else { settled(item.lid); return nil }
        let files = PHAssetResource.assetResources(for: photo)
        // a freed item's compressed copy (Photos may report it before the ledger knows it, or after a reinstall)
        if files.contains(where: { StandIn.isMarked($0.originalFilename) }) { settled(item.lid); return nil }
        // Hide or Share is sending it right now
        return uploading[item.lid] == nil ? (photo, files) : nil
    }

    /// One item. true: the run ends with it (paused, cancelled, token rejected, Drime full, no connection).
    private func backupOne(_ item: BackupPlan.Item) async -> Bool {
        guard let (photo, files) = stillDue(item) else { finished += 1; return false }
        let name = files.first?.originalFilename ?? ""
        current = name
        sending(item.lid, 0)
        defer { sending(item.lid, nil) }
        var wrong: Error?
        do {
            let new = if item.half { try await again(photo, files) }
                else if item.edited { try await backupEdit(photo, files) }
                else { try await backup(photo, files) }
            if new { uploaded += 1; countAway() } else { duplicates += 1 }
            failuresInARow = 0
            settled(item.lid)
        } catch is BackgroundUploader.HandedOff {
            handedOff += 1; background += 1   // iOS sends it; `adopt` records it when done
        } catch is BackgroundUploader.TakenBack {
            // nothing wrong with the item: the next run sends it
        } catch {
            if Task.isCancelled { return true }   // paused or out of time: the item simply stays due
            wrong = error
        }
        finished += 1
        return wrong.map { failedToSend(item.lid, name, $0) } ?? false
    }

    /// Notes why. true: the others would fare no better.
    private func failedToSend(_ lid: String, _ name: String, _ e: Error) -> Bool {
        if Self.stops(e) {
            stopReason = e.localizedDescription
            if e as? DrimeError == .storageFull { Notices.stopped(e.localizedDescription) }
            return true
        }
        failed += 1
        failuresInARow += 1
        note(e, lid, name: name)
        let why = Self.reason(e)
        guard BackupRules.endsRun(why.kind, inARow: failuresInARow) else { return false }
        stopReason = why.text
        return true
    }

    /// iOS could not send an upload handed to it: the item stays due, with the reason.
    func handOffFailed(_ e: Error, meta: BackgroundUploader.Meta) {
        background = max(0, background - 1)
        guard Ledger.shared.record(local: meta.localID) == nil else { return }
        note(e, meta.localID, name: "")
    }

    /// An upload iOS held until its token or address had run out: no failure of the item, which stays due. The next run
    /// sends it (at once if the app is open).
    func takenBack() {
        background = max(0, background - 1)
        Log.note("backup: an upload iOS held for too long is due again")
        if UIApplication.shared.applicationState == .active { photosChanged() }
    }

    /// New item: original (+ Live Photo motion, + rendition if edited). true = something was uploaded.
    private func backup(_ a: PHAsset, _ res: [PHAssetResource], handOffAllowed: Bool = true, not excluded: Set<Int64> = []) async throws -> Bool {
        let mainType: PHAssetResourceType = a.mediaType == .video ? .video : .photo
        guard let main = res.first(where: { $0.type == mainType }) ?? res.first(where: { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo })
                ?? res.first(where: { r in UTType(r.uniformTypeIdentifier).map { $0.conforms(to: .image) || $0.conforms(to: .movie) } ?? false })
        else { throw BackupError.noOriginal }
        let lid = a.localIdentifier, account = DrimeAccountStore.account?.id
        let before = PhotoParts.predecessor(of: a)
        let assetID = Ledger.shared.record(local: lid)?.assetID ?? before?.assetID ?? PhotoIndex.assetID(forLocal: lid)
        let taken = a.creationDate ?? a.modificationDate ?? Date()
        let folder = try await DrimeLayout.shared.folder(for: a)

        // a plain photo or video (no motion, no edit) can go to iOS in the background without waiting for it
        let plain = handOffAllowed && !a.mediaSubtypes.contains(.photoLive) && !res.contains { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }
        // (what comes here is meant to go to Drime: `importCutoff` was decided by the plan, and Hide asks for older photos as well)
        let photo = try await send(main, of: a, folder: folder, network: true, kind: "main", assetID: assetID, handOff: plain, not: excluded)
        var live: Sent?
        if a.mediaSubtypes.contains(.photoLive), let pv = res.first(where: { $0.type == .pairedVideo }) {
            live = try await send(pv, of: a, folder: folder, network: true, kind: "live", assetID: assetID, not: excluded)
            if let cid = photo.contentID ?? live?.contentID {
                try? await DrimeAPI.shared.setMetadata(photo.entry.id, lastModified: nil, exif: ["ContentIdentifier": cid], livePhotoCID: cid)
                if let l = live { try? await DrimeAPI.shared.setMetadata(l.entry.id, lastModified: nil, exif: ["ContentIdentifier": cid], livePhotoCID: cid) }
            }
        }
        var edited: Sent?, here: Bool?
        if let full = res.first(where: { $0.type == (a.mediaType == .video ? .fullSizeVideo : .fullSizePhoto) }) {
            let ours = await PhotoEdits.isOurs(a)
            let sent = try await send(full, of: a, folder: folder, network: true, kind: "edited", assetID: assetID,
                                      name: Self.editedName(main.originalFilename, full.originalFilename), not: excluded)
            here = await madeHere(sent, lid, ours)
            edited = sent
        }
        // disconnected meanwhile, or another account: nothing about it may get into that one's ledger
        guard DrimeAccountStore.account?.id == account else { throw BackgroundUploader.TakenBack() }
        var r = BackupRecord(localID: lid, assetID: assetID, modified: (a.modificationDate ?? taken).timeIntervalSince1970,
                             entryID: photo.entry.id, entryHash: photo.entry.hash, sha256: photo.sha256, size: photo.size,
                             name: photo.entry.name)
        r.liveEntryID = live?.entry.id; r.liveEntryHash = live?.entry.hash
        r.editedEntryID = edited?.entry.id; r.editedEntryHash = edited?.entry.hash
        r.editedModified = edited != nil ? r.modified : nil
        r.editedHere = here
        r.verified = photo.verified
        r.sent = [photo, live, edited].compactMap { $0 }.map { FileProof(entry: $0.entry.id, sha: $0.sha256) }
        r.kept = (Ledger.shared.record(local: lid) ?? before)?.kept
        PhotoParts.take(over: before, &r)
        Ledger.shared.save(r)
        if photo.isNew { uploadedOriginals += 1 } else if live?.isNew == true || edited?.isNew == true { uploadedCompanions += 1 }
        if photo.isNew || live?.isNew == true || edited?.isNew == true {
            Log.note("backup: sent \(photo.isNew ? "original" : "") \(live?.isNew == true ? "live-motion" : "") \(edited?.isNew == true ? "edit" : "")")
        }
        return photo.isNew || live?.isNew == true || edited?.isNew == true
    }

    /// Edited in Photos after the backup: upload the new rendition (the original is already safe).
    private func backupEdit(_ a: PHAsset, _ res: [PHAssetResource]) async throws -> Bool {
        guard var r = Ledger.shared.record(local: a.localIdentifier) else { return false }
        let mod = (a.modificationDate ?? Date()).timeIntervalSince1970
        guard let full = res.first(where: { $0.type == (a.mediaType == .video ? .fullSizeVideo : .fullSizePhoto) }) else {
            // An empty/incomplete resource list from Photos must not be mistaken for a reverted edit.
            guard res.contains(where: { $0.type == (a.mediaType == .video ? .video : .photo) }) else { throw BackupError.noOriginal }
            // favorite, album, reverted edit … nothing new to upload
            r.setEdit(nil, modified: mod, several: othersMayShow(r.editedEntryID))
            Ledger.shared.save(r)
            await dropReplacedEdits(only: r.localID)
            return false
        }
        let account = DrimeAccountStore.account?.id
        // Next to the original, wherever that is (it may have been found in an older layout), but not among another device's files.
        let foreign = Ledger.shared.cloud[r.entryID].flatMap { Devices.shared.folders.foreign($0.folder) } != nil
        var folder = foreign ? nil : try await DrimeLayout.shared.folder(beside: r.entryID)
        if folder == nil { folder = try await DrimeLayout.shared.folder(for: a) }
        guard let folder else { return false }
        let main = res.first { $0.type == (a.mediaType == .video ? .video : .photo) }
        let ours = await PhotoEdits.isOurs(a)
        let sent = try await send(full, of: a, folder: folder, network: true, kind: "edited", assetID: r.assetID,
                                  name: Self.editedName(main?.originalFilename ?? r.name, full.originalFilename))
        let here = await madeHere(sent, r.localID, ours)
        // The upload takes a while: only the edit is noted, on the record as it is now
        // disconnected meanwhile, or another account: nothing about it may get into that one's ledger, or into its trash
        guard DrimeAccountStore.account?.id == account, var now = Ledger.shared.record(local: r.localID) else { throw BackgroundUploader.TakenBack() }
        // The edit before may be the one another device made or shows: with several devices it stays, as another form of this photo
        now.setEdit((sent.entry.id, sent.entry.hash, here), modified: mod, several: othersMayShow(now.editedEntryID))
        now.sent = (now.sent ?? []).filter { $0.entry == now.entryID || $0.entry == now.liveEntryID } + [FileProof(entry: sent.entry.id, sha: sent.sha256)]
        Ledger.shared.save(now)
        await dropReplacedEdits(only: now.localID)
        if sent.isNew { uploadedCompanions += 1 }
        return sent.isNew
    }

    /// The edited version is one this app made and sent. Bytes that were in Drime before may be a file the owner put there.
    /// `before`: what Photos said of the edit before it was sent. It is asked again: the photo may have been edited elsewhere meanwhile.
    private func madeHere(_ sent: Sent, _ lid: String, _ before: Bool) async -> Bool {
        guard sent.isNew, before, let now = PhotoParts.photo(lid) else { return false }
        return await PhotoEdits.isOurs(now)
    }

    private func othersMayShow(_ edit: Int64?) -> Bool {
        !Devices.shared.others.isEmpty || edit.flatMap { Ledger.shared.cloud[$0] }.flatMap { Devices.shared.folders.foreign($0.folder) } != nil
    }

    /// Edited versions that a newer one or the original has replaced go to Drime's trash. What Drime does not take now stays
    /// noted (so it is no photo of its own) and goes with the next run. `only`: of this item (nil: of all).
    private func dropReplacedEdits(only: String? = nil) async {
        let account = DrimeAccountStore.account?.id
        for lid in only.map({ [$0] }) ?? Ledger.shared.records.values.filter({ $0.replacedEdits != nil }).map(\.localID) {
            guard !Task.isCancelled, connected, DrimeAccountStore.account?.id == account,
                  let r = Ledger.shared.record(local: lid), let old = r.replacedEdits else { continue }
            // reverted: asked once more. If Photos has an edit after all, that one is backed up first
            if r.editedEntryID == nil, !r.freed, let a = PhotoParts.photo(lid),
               await PhotoEdits.resources(a).contains(where: { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }) {
                if var now = Ledger.shared.record(local: lid) { now.modified = 0; Ledger.shared.save(now) }
                continue
            }
            var rest = r; rest.replacedEdits = nil
            // (a duplicate made in Photos can share the file: then it stays)
            guard await PhotoParts.trash(Set(old).subtracting(rest.entries), of: lid) else { continue }
            guard DrimeAccountStore.account?.id == account, var now = Ledger.shared.record(local: lid) else { continue }
            now.replacedEdits = now.replacedEdits?.filter { !old.contains($0) }
            if now.replacedEdits?.isEmpty == true { now.replacedEdits = nil }
            Ledger.shared.save(now)
        }
    }

    /// Apple's own naming for an edited rendition: IMG_1234.HEIC → IMG_E1234.JPG.
    nonisolated static func editedName(_ original: String, _ rendered: String) -> String {
        let stem = (original as NSString).deletingPathExtension
        var ext = (rendered as NSString).pathExtension
        if ext.isEmpty { ext = "JPG" }
        if stem.hasPrefix("IMG_") { return "IMG_E" + stem.dropFirst(4) + "." + ext }
        return stem + "_edited." + ext
    }

    struct Sent { let entry: DrimeEntry; let sha256: String; let size: Int64; let isNew: Bool; let verified: Bool; let contentID: String? }

    /// Copy out of Photos, hash, ask Drime whether it has these bytes, upload if not. `not`: files that don't count.
    private func send(_ res: PHAssetResource, of a: PHAsset, folder: DrimeLayout.Folder, network: Bool, kind: String,
                      assetID: String, name: String? = nil, handOff: Bool = false, not excluded: Set<Int64> = [],
                      sending: ((String) throws -> Void)? = nil) async throws -> Sent {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("backup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let id = a.localIdentifier
        do { try await Self.export(res, to: file, network: network) { HideWatch.shared.moved(id) } }
        catch {
            if Task.isCancelled { throw CancellationError() }
            // some items' file can't be read as a resource, but Photos hands out the original's data
            guard kind == "main", a.mediaType == .image, !(error is BackupError),
                  await Self.exportData(a, to: file, network: network) else { throw network ? error : BackupError.onlyInICloud }
        }
        let (sha, size, cid) = try await Task.detached(priority: .utility) { () -> (String, Int64, String?) in
            let (h, s) = try BackupEngine.sha256(of: file)
            return (h, s, BackupEngine.contentIdentifier(file))
        }.value
        let api = DrimeAPI.shared, session = api.accountSession
        if let e = try await api.existing(sha256: sha), !excluded.contains(e.id), try await inDrime(e) {
            return Sent(entry: e, sha256: sha, size: size, isNew: false, verified: e.fileHash == sha, contentID: cid)
        }
        let type = UTType(res.uniformTypeIdentifier)
        let wanted = BackupRules.uploadName(name ?? res.originalFilename, ext: type?.preferredFilenameExtension,
                                            fallback: "IMG_\(assetID.prefix(8))")
        try sending?(sha)
        let part = kind == "part"
        // (one that iOS goes on sending keeps its name until it has arrived: `adopt`)
        let owner = UploadNames.owner(a.localIdentifier, kind)
        var underWay = false
        defer { if !part, !underWay { DrimeLayout.shared.release(owner) } }
        let filename = part ? PhotoFile.nameInDrime(name ?? "", res.originalFilename, sha: sha)
            : try await DrimeLayout.shared.reserve(wanted, in: folder, for: owner)
        let mime = type?.preferredMIMEType ?? "application/octet-stream"
        let taken = a.creationDate ?? Date()
        let up = DrimeAPI.Upload(file: file, name: filename, size: size, mime: mime, parentID: folder.entry.id, sha256: sha,
                                 lastModified: Int64(taken.timeIntervalSince1970 * 1000), workspace: folder.entry.workspaceId ?? 0)
        let lid = a.localIdentifier
        let entry: DrimeEntry
        if size >= DrimeAPI.multipartCutoff {
            entry = try await api.multipartUpload(up) { p in Task { @MainActor in BackupEngine.shared.sent(p, of: lid) } }
        } else {
            let body = BackgroundUploader.bodies.appendingPathComponent(UUID().uuidString)
            let meta = BackgroundUploader.Meta(localID: lid, assetID: assetID, kind: kind, body: body.path, sha256: sha, size: size,
                                               folder: folder.path, modified: (a.modificationDate ?? taken).timeIntervalSince1970,
                                               account: DrimeAccountStore.account?.id, name: filename, folderID: folder.entry.id)
            do { entry = try await BackgroundUploader.shared.upload(up, meta: meta, handOff: handOff) }
            catch {
                // Still with iOS: handed over, or called off while only the waiting ended. Called off before, it has no body left.
                underWay = error is BackgroundUploader.HandedOff || error is CancellationError && FileManager.default.fileExists(atPath: body.path)
                throw error
            }
        }
        guard api.accountSession == session else { throw BackgroundUploader.TakenBack() }
        // (a part of a hidden photo is never listed)
        if !part {
            Ledger.shared.addCloud(CloudItem(entryID: entry.id, hash: entry.hash, name: entry.name, size: size, fileHash: sha,
                                             parentID: folder.entry.id, folder: folder.path, mime: mime, captured: taken,
                                             modified: taken, thumbnail: nil, workspace: folder.entry.workspaceId == 0 ? nil : folder.entry.workspaceId))
        }
        if part, type?.conforms(to: .image) != true, type?.conforms(to: .movie) != true {
            return Sent(entry: entry, sha256: sha, size: size, isNew: true, verified: false, contentID: cid)
        }
        // Capture date and place for Drime's photo timeline and map (Drime reads EXIF in the browser, not from API uploads).
        var exif: [String: Any] = ["DateTimeOriginal": ISO8601DateFormatter().string(from: taken)]
        if let l = a.location?.coordinate { exif["latitude"] = l.latitude; exif["longitude"] = l.longitude }
        if a.pixelWidth > 0 { exif["ImageWidth"] = a.pixelWidth; exif["ImageHeight"] = a.pixelHeight }
        try? await api.setMetadata(entry.id, lastModified: Int64(taken.timeIntervalSince1970 * 1000), exif: exif, livePhotoCID: nil)
        return Sent(entry: entry, sha256: sha, size: size, isNew: true, verified: false, contentID: cid)
    }

    /// Drime may name a file that lies in its trash (deleted here, then recovered in Photos), or in a folder that does: that is no backup, it
    /// goes away for good. The listing can be hours old, so it is never enough.
    func inDrime(_ e: DrimeEntry) async throws -> Bool {
        let now = try await DrimeNow.recent()
        // (without a folder it may just not have been said)
        return e.parentId == nil ? try await now.file(e.id) != nil : try await now.holds(e)
    }

    /// Copies a file out of Photos. PhotoKit offers no time limit and sometimes never answers for originals in iCloud –
    /// one such item kept a run (and every run after it) waiting. Nothing arriving for 5 minutes counts as failed.
    nonisolated static func export(_ res: PHAssetResource, to file: URL, network: Bool, stall: TimeInterval = 300, moved: (@Sendable () -> Void)? = nil) async throws {
        try await MediaSource.write(res, to: file, network: network, stall: stall, progress: { _ in moved?() }, moved: moved)
    }

    /// The bytes of a file in Photos, piece by piece. Ends when nothing has come for `stall` seconds, and cancels the request then.
    nonisolated static func read(_ res: PHAssetResource, network: Bool, stall: TimeInterval, loading: (@Sendable (Double) -> Void)? = nil,
                                 _ piece: @escaping @Sendable (Data) -> Void) async throws {
        let wait = ExportWait(), request = ReadRequest()
        defer { request.cancel() }   // (nothing to cancel once it has ended by itself)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                wait.begin(c)
                Task.detached(priority: .utility) {
                    guard !wait.ended else { return }
                    let o = PHAssetResourceRequestOptions()
                    o.isNetworkAccessAllowed = network
                    o.progressHandler = { p in wait.moved(); loading?(p) }
                    request.set(PHAssetResourceManager.default().requestData(for: res, options: o) { d in
                        wait.moved()
                        if !wait.ended { piece(d) }
                    } completionHandler: { wait.end($0) })
                }
                Task.detached(priority: .utility) {
                    while !wait.ended {
                        try? await Task.sleep(for: .seconds(min(2, stall)))
                        if wait.idle > stall { wait.end(BackupError.stalled) }
                    }
                }
            }
        } onCancel: { wait.end(CancellationError()) }
    }

    nonisolated private static func exportData(_ a: PHAsset, to file: URL, network: Bool) async -> Bool {
        let o = PHImageRequestOptions()
        o.version = .original
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = network
        // whoever comes first, Photos or the clock
        final class Box: @unchecked Sendable { var data: Data? }
        let box = Box(), wait = ExportWait()
        try? await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            wait.begin(c)
            PHImageManager.default().requestImageDataAndOrientation(for: a, options: o) { d, _, _, _ in
                if !wait.ended { box.data = d }
                wait.end(nil)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + (network ? 180 : 20)) { wait.end(BackupError.stalled) }
        }
        guard let d = box.data, !d.isEmpty else { return false }
        return (try? d.write(to: file)) != nil
    }

    nonisolated static func sha256(of url: URL) throws -> (String, Int64) {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var sha = SHA256()
        var n: Int64 = 0
        while try autoreleasepool(invoking: { () throws -> Bool in
            guard let d = try h.read(upToCount: 4 << 20), !d.isEmpty else { return false }
            sha.update(data: d); n += Int64(d.count); return true
        }) {}
        return (sha.finalize().map { String(format: "%02x", $0) }.joined(), n)
    }

    /// Apple's Live Photo content identifier (pairs still and motion), read from the photo's maker note.
    nonisolated static func contentIdentifier(_ url: URL) -> String? {
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let apple = p[kCGImagePropertyMakerAppleDictionary] as? [String: Any], let cid = apple["17"] as? String { return cid }
        return nil
    }

    /// Temporary copies a killed app could not delete (iOS ends apps without running `defer`).
    nonisolated static func sweepLeftovers() async {
        // (what iOS is still sending stays)
        let needed = await BackgroundUploader.shared.activeBodies()
        await Task.detached(priority: .utility) { TempFiles.sweep(uploads: needed) }.value
    }

    /// A background upload finished while the app was not running: record it (photos without motion/edit only;
    /// the rest is matched by hash on the next run, nothing is uploaded twice).
    func adopt(_ e: DrimeEntry, meta: BackgroundUploader.Meta) {
        background = max(0, background - 1)
        if meta.kind == "part" { PhotoParts.arrived([meta.sha256: (e.id, e.hash)]); return }   // of a photo being hidden: never listed
        Ledger.shared.addCloud(CloudItem(entryID: e.id, hash: e.hash, name: e.name, size: meta.size, fileHash: meta.sha256,
                                         parentID: e.parentId, folder: meta.folder, mime: e.mime, captured: nil, modified: nil, thumbnail: nil,
                                         workspace: meta.storage?.workspace.flatMap { $0 == 0 ? nil : $0 } ?? e.workspaceId.flatMap { $0 == 0 ? nil : $0 }))
        DrimeLayout.shared.release(UploadNames.owner(meta.localID, meta.kind))
        guard meta.kind == "main", Ledger.shared.record(local: meta.localID) == nil,
              let a = PHAsset.fetchAssets(withLocalIdentifiers: [meta.localID], options: PhotoIndex.fetchOptions(hidden: true)).firstObject
        else { return }
        let res = PHAssetResource.assetResources(for: a)
        guard !a.mediaSubtypes.contains(.photoLive), !res.contains(where: { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }) else { return }
        var r = BackupRecord(localID: meta.localID, assetID: meta.assetID, modified: meta.modified, entryID: e.id,
                             entryHash: e.hash, sha256: meta.sha256, size: meta.size, name: e.name)
        r.sent = [FileProof(entry: e.id, sha: meta.sha256)]
        PhotoParts.take(over: PhotoParts.predecessor(of: a), &r)
        Ledger.shared.save(r)
        // what `send` does after an upload it waited for: capture date and place for Drime's timeline and map
        let taken = a.creationDate ?? Date()
        var exif: [String: Any] = ["DateTimeOriginal": ISO8601DateFormatter().string(from: taken)]
        if let l = a.location?.coordinate { exif["latitude"] = l.latitude; exif["longitude"] = l.longitude }
        if a.pixelWidth > 0 { exif["ImageWidth"] = a.pixelWidth; exif["ImageHeight"] = a.pixelHeight }
        nonisolated(unsafe) let fields = exif
        Task { try? await DrimeAPI.shared.setMetadata(e.id, lastModified: Int64(taken.timeIntervalSince1970 * 1000), exif: fields, livePhotoCID: nil) }
        PhotoIndex.shared.ledgerChanged()
        settled(meta.localID)
        if planned { publishPending() }
        else if let p = pending, p > 0 { pending = p - 1; UserDefaults.standard.set(p - 1, forKey: "backup.pending") }
        if UIApplication.shared.applicationState != .active { BackgroundHistory.shared.add(.delivered, saved: 1) }
        countAway(); toldIfDone()
        LongWork.shared.arrived()
        WorkStatus.publish()
    }

    /// Saved in Drime since the app was last in front
    @ObservationIgnored var savedAway = UserDefaults.standard.integer(forKey: "backup.savedAway") {
        didSet { UserDefaults.standard.set(savedAway, forKey: "backup.savedAway") }
    }
    private func countAway() { if UIApplication.shared.applicationState != .active { savedAway += 1; awayTotal += 1 } }
    /// The same since the app was started (`BackgroundHistory`)
    @ObservationIgnored private(set) var awayTotal = 0
    /// The last one arrived with the app closed
    private func toldIfDone() {
        guard pending == 0, background == 0, savedAway > 0, UIApplication.shared.applicationState != .active else { return }
        Notices.finished(savedAway); savedAway = 0
    }

    // MARK: Matching what is already in Drime

    @ObservationIgnored private var lastListing = UserDefaults.standard.object(forKey: "backup.lastListing") as? Date

    /// List again whatever the time: another folder belongs to the library
    @ObservationIgnored private var relist = false

    /// A recovered file may be back under Camera uploads. Include it at the next normal sync.
    func invalidateListing() {
        lastListing = nil
        UserDefaults.standard.removeObject(forKey: "backup.lastListing")
    }

    private var listingDue: Bool {
        relist || HiddenSync.due || lastListing.map { Date().timeIntervalSince($0) >= 6 * 3600 } ?? true
    }

    /// List "Camera uploads" (every phone's folder) and every other folder backups went to at most every 6 hours and link iPhone items to the files there.
    func reconcileIfDue(force: Bool = false) async throws {
        guard force || listingDue else { return }
        let session = DrimeAPI.shared.accountSession, startedAccount = DrimeAccountStore.account?.id
        func sameSession() -> Bool { DrimeAPI.shared.accountSession == session && DrimeAccountStore.account?.id == startedAccount }
        listing = true
        defer { listing = false }
        current = String(localized: "Checking what is already in Drime …")
        relist = false
        let began = Date()
        Log.note("listing: Drime is asked")
        let items: [CloudItem]
        do { items = try await DrimeLayout.shared.listLibrary() } catch {
            if sameSession() { relist = true }
            Log.note("listing: not complete after \(Int(Date().timeIntervalSince(began))) s – \((error as NSError).code)")
            throw error
        }
        guard sameSession() else { current = ""; return }
        Log.note("listing: \(items.count) files in Drime after \(Int(Date().timeIntervalSince(began))) s")
        try await HiddenSync.beforeListing(items)   // hidden photos are known before anything of it is shown
        guard sameSession() else { current = ""; return }
        var listed: [String: (entry: Int64, hash: String)] = [:]
        for i in items { if let h = i.fileHash { listed[h] = (i.entryID, i.hash) } }
        PhotoParts.arrived(listed)
        let spaces = Ledger.shared.cloud.mapValues { $0.workspace ?? 0 }
        Ledger.shared.replaceCloud(items)
        lastListing = Date(); UserDefaults.standard.set(lastListing, forKey: "backup.lastListing")
        await adoptStandIns()
        guard sameSession() else { current = ""; return }
        let unsized = await matchByNameAndSize(items)
        guard sameSession() else { current = ""; return }
        await matchAlternates(items, except: unsized)
        guard sameSession() else { current = ""; return }
        await HiddenSync.sync()   // with the records matched above
        guard sameSession() else { current = ""; return }
        PhotoIndex.shared.ledgerChanged()
        Task { await AndroidNotes.shared.sync() }     // the listing does not wait for it
        GoneFromDrime.shared.check(items, spaces: spaces)
        current = ""
    }

    /// Name + exact byte size, like Drime's app recognises its own uploads – no uploads.
    /// The hash is still checked against Drime before "Free Up Space" removes anything.
    /// Returns the items that could not be compared, because Photos doesn't say the size and the file isn't on the iPhone.
    private func matchByNameAndSize(_ items: [CloudItem]) async -> Set<String> {
        // Drime's own app may have uploaded compressed copies: never a photo's original
        let byKey = NamedFiles(items.filter { !StandIn.isMarked($0.name) }, Devices.shared.folders), byName = byKey.names
        var open = await matchByNameAndSize(nil, byKey, byName)
        guard !open.isEmpty else { return [] }
        // iOS 26: read once where it lies, a few at a time, and compared as they come
        Log.note("reconcile: \(open.count) items are measured")
        for start in stride(from: 0, to: open.count, by: 60) {
            guard !Task.isCancelled else { break }
            let part = Array(open[start..<min(open.count, start + 60)])
            var found: [String: Int64] = [:]
            await withTaskGroup(of: [String: Int64].self) { g in
                for some in stride(from: 0, to: part.count, by: 15).map({ Array(part[$0..<min(part.count, $0 + 15)]) }) {
                    let known = Ledger.shared.sizes
                    g.addTask(priority: .utility) { await Self.measured(some, byName, known) }
                }
                for await f in g { found.merge(f) { a, _ in a } }
            }
            Ledger.shared.saveSizes(found)
            _ = await matchByNameAndSize(part, byKey, byName)
        }
        open = await matchByNameAndSize(open, byKey, byName)
        return Set(open)
    }

    nonisolated private static func measured(_ lids: [String], _ byName: Set<String>, _ known: [String: Int64]) async -> [String: Int64] {
        var out: [String: Int64] = [:]
        for lid in lids {
            guard !Task.isCancelled else { break }
            guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject else { continue }
            for r in PHAssetResource.assetResources(for: a) where [.photo, .video, .pairedVideo].contains(r.type) && byName.contains(r.originalFilename.lowercased()) {
                let key = FileSizes.key(lid, r)
                if known[key] == nil { out[key] = await FileSizes.measure(r) }
            }
        }
        return out
    }

    /// `only`: these items (nil: all). Returns those with a file of that name in Drime whose size is still unknown.
    private func matchByNameAndSize(_ only: [String]?, _ byKey: NamedFiles, _ byName: Set<String>) async -> [String] {
        let account = DrimeAccountStore.account?.id, sizes = Ledger.shared.sizes
        let known = Set(Ledger.shared.records.keys).union(Ledger.shared.standIns.keys).union(Ledger.shared.markedCopies)
        let (found, open) = await Task.detached(priority: .utility) { () -> ([(record: BackupRecord, burst: Bool)], [String]) in
            var out: [(record: BackupRecord, burst: Bool)] = [], open: [String] = []
            let all = PhotoIndex.fetchOptions(hidden: true)
            (only.map { PHAsset.fetchAssets(withLocalIdentifiers: $0, options: all) } ?? PHAsset.fetchAssets(with: all)).enumerateObjects { a, _, _ in
                guard !known.contains(a.localIdentifier) else { return }
                autoreleasepool {
                    let res = PHAssetResource.assetResources(for: a)
                    let mainType: PHAssetResourceType = a.mediaType == .video ? .video : .photo
                    func bytes(_ r: PHAssetResource) -> Int64? { r.bytes ?? sizes[FileSizes.key(a.localIdentifier, r)] }
                    func isOpen(_ r: PHAssetResource) -> Bool { !PHAssetResource.sizesKnown && bytes(r) == nil && byName.contains(r.originalFilename.lowercased()) }
                    guard let main = res.first(where: { $0.type == mainType }), !StandIn.isMarked(main.originalFilename) else { return }
                    guard let size = bytes(main) else {
                        if isOpen(main) { open.append(a.localIdentifier) }
                        return
                    }
                    guard let c = byKey.find(main.originalFilename, size, taken: a.creationDate) else { return }
                    var r = BackupRecord(localID: a.localIdentifier, assetID: PhotoIndex.assetID(forLocal: a.localIdentifier),
                                         modified: (a.modificationDate ?? a.creationDate ?? Date()).timeIntervalSince1970,
                                         entryID: c.entryID, entryHash: c.hash, sha256: c.fileHash, size: c.size, name: c.name)
                    if a.mediaSubtypes.contains(.photoLive) {
                        // motion not in Drime yet → back up normally (the still is then found by its hash)
                        guard let pv = res.first(where: { $0.type == .pairedVideo }) else { return }
                        if isOpen(pv) { open.append(a.localIdentifier); return }
                        guard let ps = bytes(pv),
                              let v = byKey.find(pv.originalFilename, ps, beside: c) else { return }
                        r.liveEntryID = v.entryID; r.liveEntryHash = v.hash
                    }
                    if res.contains(where: { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }) {
                        r.modified = 0   // edited: the rendition is uploaded by the next run
                    }
                    out.append((r, a.burstIdentifier != nil))
                }
            }
            return (out, open)
        }.value
        // Reading the library took a while: what was recorded meanwhile (hidden, freed, uploaded) is newer than this
        await inPortions(found, of: account) { f in
            guard Ledger.shared.record(local: f.record.localID) == nil else { return }
            if f.burst { PhotoParts.save(new: f.record) } else { Ledger.shared.save(f.record) }
        }
        return open
    }

    /// Thousands of records: a few hundred at a time as one write, and the app stays usable in between.
    private func inPortions<T>(_ list: [T], of account: Int64?, _ save: (T) -> Void) async {
        for start in stride(from: 0, to: list.count, by: 200) {
            guard DrimeAccountStore.account?.id == account else { return }
            Ledger.shared.together { list[start..<min(list.count, start + 200)].forEach(save) }
            await Task.yield()
        }
    }

    /// The compressed copies Free Up Space left in Photos ("… (Drime preview)") that no record knows – after a
    /// reinstall (empty ledger), or when the app ended before it saved the record – belong to their originals again:
    /// the catalog build links them (`PhotoIndex.build`, `CatalogRules.fold`).
    private func adoptStandIns() async { await PhotoIndex.shared.linkCopies() }

    /// Drime files that are an iPhone photo in another form – same name stem (IMG_E1234 → IMG_1234, any extension)
    /// and taken at the same moment (time-zone offsets allowed: some uploaders store local time as UTC) – belong to
    /// that photo. Without this they showed as a second item, and the photo's original was uploaded again.
    /// `except`: a file of exactly their name is there, and whether it is the original isn't known yet. The backup finds out by the
    /// content (`existing(sha256:)`); taken for another form here, the photo would never count as backed up in full.
    private func matchAlternates(_ items: [CloudItem], except: Set<String> = []) async {
        let claimed = Ledger.shared.claimedEntries
        let loose = items.filter { !claimed.contains($0.entryID) && $0.captured != nil }
        guard !loose.isEmpty else { return }
        let account = DrimeAccountStore.account?.id
        // In another device's folder only beside the photo's own file: the same name at the same moment can be two photos of two phones
        let folders = Devices.shared.folders
        var beside: [String: String] = [:]
        if folders.places.contains(where: { !$0.mine }) {
            let cloud = Ledger.shared.cloud
            for r in Ledger.shared.records.values { if let d = cloud[r.entryID].flatMap({ folders.foreign($0.folder) }) { beside[r.localID] = d } }
        }
        let main = beside
        // An edit this app sent earlier lies beside the photo's own file
        var homes: [String: String] = [:]
        if loose.contains(where: { CatalogRules.isEditName($0.name) }) {
            let cloud = Ledger.shared.cloud
            for r in Ledger.shared.records.values { homes[r.localID] = cloud[r.entryID]?.folder }
        }
        let home = homes
        let found = await Task.detached(priority: .utility) { () -> [String: [Int64]] in
            var byStem: [String: [CloudItem]] = [:]
            for c in loose { byStem[Self.stem(c.name), default: []].append(c) }
            var out: [String: [Int64]] = [:]
            var used = Set<Int64>()
            PHAsset.fetchAssets(with: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
                guard let taken = a.creationDate, !except.contains(a.localIdentifier) else { return }
                autoreleasepool {
                    let res = PHAssetResource.assetResources(for: a)
                    let mainType: PHAssetResourceType = a.mediaType == .video ? .video : .photo
                    guard let file = res.first(where: { $0.type == mainType }),
                          !StandIn.isMarked(file.originalFilename) else { return }
                    var candidates = byStem[Self.stem(file.originalFilename)] ?? []
                    if a.mediaType == .image, let h = home[a.localIdentifier] {
                        candidates += (byStem[CatalogRules.editStem(of: file.originalFilename)] ?? []).filter { !$0.isVideo && $0.folder == h }
                    }
                    for c in candidates where !used.contains(c.entryID) && Self.sameMoment(taken, c.captured!) {
                        if let d = folders.foreign(c.folder), main[a.localIdentifier] != d { continue }
                        // a photo's alternates are pictures, a video's are videos (a Live Photo's motion is matched separately)
                        let isLiveMotion = c.isVideo && a.mediaType == .image && a.mediaSubtypes.contains(.photoLive)
                        guard c.isVideo == (a.mediaType == .video) || isLiveMotion else { continue }
                        out[a.localIdentifier, default: []].append(c.entryID); used.insert(c.entryID)
                    }
                }
            }
            return out
        }.value
        guard !found.isEmpty else { return }
        var claimedNow = 0, alternateOnly = 0
        let byID = Dictionary(loose.map { ($0.entryID, $0) }, uniquingKeysWith: { a, _ in a })
        await inPortions(Array(found), of: account) { lid, ids in
            // the record as it is now: reading the library took a while
            if var r = Ledger.shared.record(local: lid) {
                r.alternates = Array(Set((r.alternates ?? []) + ids)); Ledger.shared.save(r); claimedNow += ids.count
            } else if let a = PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject {
                let live = a.mediaSubtypes.contains(.photoLive) && a.mediaType == .image
                let forms = ids.compactMap { byID[$0] }
                // A Live Photo of which only one half is in Drime is not backed up: it is sent like a new one
                guard let c = forms.first(where: { $0.isVideo == (a.mediaType == .video) }),
                      let motion = live ? forms.first(where: \.isVideo) : c else { return }
                // Drime has this photo only in another form: count it as backed up, don't upload the original again
                let edited = PHAssetResource.assetResources(for: a).contains { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }
                var r = BackupRecord(localID: lid, assetID: PhotoIndex.assetID(forLocal: lid),
                                     modified: edited ? 0 : (a.modificationDate ?? a.creationDate ?? Date()).timeIntervalSince1970,
                                     entryID: c.entryID, entryHash: c.hash, sha256: nil, size: c.size, name: c.name)
                if live { r.liveEntryID = motion.entryID; r.liveEntryHash = motion.hash }
                r.alternates = ids.filter { $0 != r.entryID && $0 != r.liveEntryID }; r.alternateOnly = true
                PhotoParts.save(new: r); claimedNow += ids.count; alternateOnly += 1
            }
        }
        Log.note("reconcile: \(claimedNow) Drime files matched as another form of an iPhone photo (\(alternateOnly) without the original)")
    }

    /// The files in Drime by name and size, those in other devices' folders apart
    struct NamedFiles: Sendable {
        private var own: [String: CloudItem] = [:], others: [String: [CloudItem]] = [:]
        private(set) var names = Set<String>()
        private let folders: DeviceFolders
        private static func key(_ n: String, _ size: Int64) -> String { "\(n.lowercased())|\(size)" }

        init(_ items: [CloudItem], _ f: DeviceFolders) {
            folders = f
            for c in items {
                names.insert(c.name.lowercased())
                if f.foreign(c.folder) == nil { own[Self.key(c.name, c.size)] = c } else { others[Self.key(c.name, c.size), default: []].append(c) }
            }
        }
        /// In another device's folder it also has to be of the same moment: its camera counts IMG_0001 as well.
        func find(_ name: String, _ size: Int64, taken: Date?) -> CloudItem? {
            let k = Self.key(name, size)
            if let c = own[k] { return c }
            guard let taken else { return nil }
            return others[k]?.first { c in c.captured.map { BackupEngine.sameMoment(taken, $0) } ?? false }
        }
        /// The motion of a Live Photo, from the same device as its picture
        func find(_ name: String, _ size: Int64, beside c: CloudItem) -> CloudItem? {
            let k = Self.key(name, size)
            guard let d = folders.foreign(c.folder) else { return own[k] }
            return others[k]?.first { $0.parentID == c.parentID } ?? others[k]?.first { folders.foreign($0.folder) == d }
        }
    }

    nonisolated static func stem(_ name: String) -> String { CatalogRules.stem(name) }
    nonisolated static func sameMoment(_ a: Date, _ b: Date) -> Bool { CatalogRules.sameMoment(a, b) }

    // MARK: For the screens

    var backedUpCount: Int { Ledger.shared.records.count }
    func useAccount(_ user: String) {}
    func remoteID(forLocal lid: String) -> String? { Ledger.shared.record(local: lid)?.assetID }
    func editedID(forLocal lid: String) -> String? { nil }
    func localID(forRemote id: String) -> String? { Ledger.shared.record(asset: id)?.localID }
    func currentVersionBackedUp(_ a: PHAsset) -> Bool {
        guard let sent = Ledger.shared.record(local: a.localIdentifier)?.modified else { return false }
        return a.modificationDate.map { $0.timeIntervalSince1970 - sent <= 1 } ?? true
    }

    enum BackupError: LocalizedError {
        case noOriginal, onlyInICloud, stalled, folderGone
        var errorDescription: String? {
            switch self {
            case .noOriginal: String(localized: "Kein Original gefunden")
            case .onlyInICloud, .stalled: String(localized: "Liegt nur in iCloud (nicht auf dem iPhone)")
            case .folderGone: String(localized: "The backup folder is no longer in Drime. Choose another one in Backup.")
            }
        }
    }
}

/// A request to PhotoKit that can be cancelled before it has its number
private final class ReadRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var id: PHAssetResourceDataRequestID?, over = false
    func set(_ n: PHAssetResourceDataRequestID) {
        let late = lock.withLock { () -> Bool in id = n; return over }
        if late { PHAssetResourceManager.default().cancelDataRequest(n) }
    }
    func cancel() {
        let n = lock.withLock { () -> PHAssetResourceDataRequestID? in over = true; return id }
        if let n { PHAssetResourceManager.default().cancelDataRequest(n) }
    }
}

/// The result of an export, whoever comes first: PhotoKit, the clock or a cancelled run.
private final class ExportWait: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?
    private var last = Date()

    func begin(_ c: CheckedContinuation<Void, Error>) {
        let done: Result<Void, Error>? = lock.withLock { if result == nil { waiting = c }; return result }
        if let done { c.resume(with: done) }   // cancelled before it began
    }
    func end(_ error: Error?) {
        let (c, r): (CheckedContinuation<Void, Error>?, Result<Void, Error>) = lock.withLock {
            let r: Result<Void, Error> = error.map { .failure($0) } ?? .success(())
            guard result == nil else { return (nil, r) }
            result = r
            let c = waiting; waiting = nil
            return (c, r)
        }
        c?.resume(with: r)
    }
    func moved() { lock.withLock { last = Date() } }
    var ended: Bool { lock.withLock { result != nil } }
    var idle: TimeInterval { lock.withLock { Date().timeIntervalSince(last) } }
}

/// Where backups go in Drime, the way the library is already laid out there: "Camera uploads/<iPhone>/", or the folder the owner
/// chose (`BackupPlace`), and in it one folder per album, one per month, or none.
@MainActor
final class DrimeLayout {
    static let shared = DrimeLayout()
    struct Folder: Sendable { let entry: DrimeEntry; let path: String }

    private(set) var root: DrimeEntry?
    private(set) var device = ""
    /// The folder the owner chose; nil: this device's in "Camera uploads"
    private(set) var base: Folder?
    /// The chosen folder was deleted in Drime. Nothing is uploaded then: another one would not be what they asked for.
    private(set) var missing = false
    private var checked: (id: Int64, at: Date)?
    /// "<ID of the folder it starts from>/<path below it>"
    private var folders: [String: DrimeEntry] = [:]
    private var making: [String: Task<DrimeEntry, Error>] = [:]
    private var byID: [Int64: Folder] = [:]
    /// Asset localIdentifier → folder name of the album it is filed under (rebuilt every run).
    private var albumOf: [String: String] = [:]

    /// Finds "Camera uploads", what the other devices of this library say, this device's folder and the chosen one. Makes nothing:
    /// folders are made with the first upload.
    func prepare() async throws {
        await holdNames()
        let root = try await findRoot()
        albumOf = await Task.detached(priority: .utility) { Self.albumFolders() }.value
        if let root { try await Devices.shared.meet(in: root) }
        deviceChanged()
        try await openBase()
    }
    /// "Camera uploads" in the workspace of the library, if it is there
    func findRoot(again: Bool = false) async throws -> DrimeEntry? {
        if let root, !again { return root }
        let home = BackupPlace.shared.home, session = DrimeAPI.shared.accountSession
        let r = try await DrimeAPI.shared.children(of: nil, type: "folder", query: BackupEngine.cameraUploads, workspace: home)
            .first { $0.isFolder && $0.name == BackupEngine.cameraUploads }
        guard home == BackupPlace.shared.home, session == DrimeAPI.shared.accountSession else { throw CancellationError() }   // another library or account meanwhile
        root = r
        return r
    }
    func makeRoot() async throws -> DrimeEntry {
        if let r = try await findRoot() { return r }
        let home = BackupPlace.shared.home, session = DrimeAPI.shared.accountSession
        let r = try await DrimeAPI.shared.createFolder(BackupEngine.cameraUploads, in: nil, workspace: home)
        guard home == BackupPlace.shared.home, session == DrimeAPI.shared.accountSession else { throw CancellationError() }
        root = r
        return r
    }
    func deviceChanged() { device = BackupEngine.shared.deviceFolder }
    /// The chosen folder is another device's: from now on the one in it that is this device's (`Devices`)
    func rebase(_ f: DrimeEntry, _ l: BackupLocation) {
        base = Folder(entry: f, path: l.listed); missing = false; checked = (id: l.id, at: Date())
    }

    private func openBase() async throws {
        guard let l = BackupPlace.shared.chosen else { base = nil; missing = false; checked = nil; return }
        if let c = checked, c.id == l.id, Date().timeIntervalSince(c.at) < 600 { return }
        let found = try await locate(l.id, in: l)
        guard BackupPlace.shared.chosen?.id == l.id else { return }   // changed again meanwhile
        base = found?.folder; missing = found == nil
        if missing { checked = nil } else { checked = (id: l.id, at: Date()) }
        if let p = found?.names.joined(separator: "/"), p != l.path { BackupPlace.shared.moved(l.id, to: p) }
    }

    /// A folder by its ID, as it is in Drime now. nil: deleted, or in a folder that was (the trash still knows its ID).
    /// `place`: a folder in the same workspace
    func locate(_ id: Int64, in place: BackupLocation?) async throws -> (folder: Folder, names: [String])? {
        let api = DrimeAPI.shared, space = place?.workspace ?? 0
        func entry(_ id: Int64) async throws -> DrimeEntry? {
            do { return try await api.entry(id, workspace: space) } catch DrimeError.http(let c, _) where c == 404 || c == 403 { return nil }
        }
        guard let leaf = try await entry(id), leaf.isFolder else { return nil }
        var e = leaf, names = [leaf.name]
        while names.count <= 40 {
            var parent: DrimeEntry?
            if let p = e.parentId {
                guard let x = try await entry(p) else { return nil }
                parent = x
            }
            let there = try await api.children(of: parent, type: "folder", query: parent == nil ? e.name : nil, workspace: space)
            guard there.contains(where: { $0.id == e.id }) else { return nil }
            guard let parent else { return (Folder(entry: leaf, path: LocationRules.shown(names, workspace: place?.workspaceName)), names) }
            names.insert(parent.name, at: 0)
            e = parent
        }
        return nil
    }

    /// Which album folder each photo is filed under. A photo in several albums goes to the smallest
    /// (the most specific one, e.g. "Paris 2024" rather than "Travel"); ties go alphabetically.
    nonisolated static func albumFolders() -> [String: String] {
        var albums: [(name: String, members: [String])] = []
        let o = PHFetchOptions()
        o.includeHiddenAssets = true
        for sub in [PHAssetCollectionSubtype.albumRegular, .albumSyncedAlbum, .albumImported] {
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: sub, options: nil).enumerateObjects { c, _, _ in
                let name = folderName(c.localizedTitle ?? "")
                guard !name.isEmpty else { return }
                var ids: [String] = []
                PHAsset.fetchAssets(in: c, options: o).enumerateObjects { a, _, _ in ids.append(a.localIdentifier) }
                if !ids.isEmpty { albums.append((name, ids)) }
            }
        }
        albums.sort { $0.members.count != $1.members.count ? $0.members.count < $1.members.count
                                                           : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        var out: [String: String] = [:]
        for a in albums { for id in a.members where out[id] == nil { out[id] = a.name } }
        return out
    }

    /// An album title as a Drime folder name.
    nonisolated static func folderName(_ title: String) -> String {
        var n = title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: "\\", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while n.hasPrefix(".") { n.removeFirst() }
        return String(n.prefix(120))
    }

    static var defaultDeviceName: String {
        let n = UIDevice.current.name.trimmingCharacters(in: .whitespaces)
        return n.isEmpty ? "iPhone" : n.replacingOccurrences(of: "/", with: "-")
    }

    /// Where a new file of this photo goes: the backup folder, and in it the album's or the month's.
    func folder(for a: PHAsset) async throws -> Folder {
        if missing { throw BackupEngine.BackupError.folderGone }
        try await Devices.shared.claim()
        let sub: [String] = switch BackupPlace.shared.folders {
        case .album: albumOf[a.localIdentifier].map { [$0] } ?? []
        case .month: LocationRules.month(a.creationDate ?? a.modificationDate ?? Date())
        case .none: []
        }
        if let base {
            return Folder(entry: try await folder(sub, below: base.entry), path: ([base.path] + sub).filter { !$0.isEmpty }.joined(separator: "/"))
        }
        let root = try await makeRoot()
        let parts = [device] + sub
        return Folder(entry: try await folder(parts, below: root), path: parts.joined(separator: "/"))
    }

    /// Where files go that were shared to the app
    func sharedFolder() async throws -> Folder {
        if missing { throw BackupEngine.BackupError.folderGone }
        try await Devices.shared.claim()
        if BackupPlace.shared.chosen != nil, base == nil { try await openBase() }
        if let base { return Folder(entry: try await folder(["Shared"], below: base.entry), path: "\(base.path)/Shared") }
        guard BackupPlace.shared.chosen == nil else { throw BackupEngine.BackupError.folderGone }
        let root = try await makeRoot()
        return Folder(entry: try await folder([device, "Shared"], below: root), path: "\(device)/Shared")
    }

    /// The folder a file already backed up lives in (nil when it isn't known yet or no longer there).
    func folder(beside entryID: Int64) async throws -> Folder? {
        guard let item = Ledger.shared.cloud[entryID] else { return nil }
        guard let p = item.parentID else {
            let parts = item.folder.split(separator: "/").map(String.init)
            guard !parts.isEmpty, let root else { return nil }
            return Folder(entry: try await folder(parts, below: root), path: item.folder)
        }
        if let f = byID[p] { return f }
        let place = item.workspace.map { w in
            BackupPlace.shared.known.first { $0.workspace == w } ?? BackupLocation(id: p, path: "", workspace: w, workspaceName: BackupPlace.shared.workspaceName(w))
        }
        let f = try await locate(p, in: place)?.folder
        byID[p] = f
        return f
    }

    private func folder(_ parts: [String], below start: DrimeEntry) async throws -> DrimeEntry {
        var parent = start, key = "\(start.id)"
        let session = DrimeAPI.shared.accountSession
        for p in parts {
            key += "/" + p
            if let f = folders[key] { parent = f; continue }
            // two uploads at once ask for the same new folder: it is made once
            let above = parent
            let work = making[key] ?? Task { try await DrimeAPI.shared.folder(named: p, in: above) }
            making[key] = work
            defer { if making[key] == work { making[key] = nil } }   // (by now it may be another one's next try)
            let f = try await work.value
            guard DrimeAPI.shared.accountSession == session else { throw CancellationError() }
            folders[key] = f
            parent = f
        }
        return parent
    }

    /// A name not yet taken in the folder (Drime would otherwise store a new version of the other file), kept for `owner` until
    /// `release`: another upload under way is not in the listing yet.
    func reserve(_ name: String, in folder: Folder, for owner: String) async throws -> String {
        let id = folder.entry.id
        try await look(into: folder.entry)
        while true {
            let n = names.reserve(name, in: id, for: owner, taken: Ledger.shared.names(in: id).union(looked[id]?.names ?? []))
            // Asked once more right before the upload: a name somebody else (Drime's own app, the web page) took since would be lost for good.
            // Not possible now: then this photo waits.
            if let l = looked[id], -l.at.timeIntervalSinceNow < Self.fresh { return n }
            guard try await DrimeAPI.shared.isTaken(n, in: folder.entry) else { return n }
            Log.note("backup: a name was taken since the folder was listed")
            names.release(owner)
            looked[id, default: (Set(), .distantPast, .distantPast)].names.insert(n.lowercased())
        }
    }
    func release(_ owner: String) { names.release(owner) }
    /// So long a folder's listing counts as just read, in seconds (0 in the self-test)
    static var fresh = 10.0
    private var names = UploadNames()
    /// The names in a folder as Drime last said, and how long that is good for
    private var looked: [Int64: (names: Set<String>, until: Date, at: Date)] = [:]
    private var looking: [Int64: Task<[DrimeEntry], Error>] = [:]

    /// Somebody may have put a file there since the last listing. Asked again after a quarter of an hour, in a very large folder less often.
    private func look(into folder: DrimeEntry) async throws {
        let id = folder.id, now = Date()
        if let l = looked[id], l.until > now { return }
        // Many thousand names take longer than iOS gives the app in the background: then the last listing has to do, and `reserve` asks for the one
        if !LongWork.inFrontOrGranted, Ledger.shared.names(in: id).count > 3000 { return }
        let work = looking[id] ?? Task { try await DrimeAPI.shared.children(of: folder) }
        looking[id] = work
        defer { looking[id] = nil }
        let files = try await work.value
        looked[id] = (Self.names(files), Date().addingTimeInterval(max(900, 20 * Date().timeIntervalSince(now))), now)
    }
    private static func names(_ files: [DrimeEntry]) -> Set<String> { Set(files.map { $0.name.lowercased() }) }

    /// Uploads iOS went on with while the app was closed are in no listing yet: their names are taken.
    private func holdNames() async {
        guard !holding else { return }
        holding = true
        for m in await BackgroundUploader.shared.metas() where m.kind != "part" {
            guard let name = m.name ?? m.storage?.name, let folder = m.folderID ?? m.storage?.parentID else { continue }
            names.hold(name, in: folder, for: UploadNames.owner(m.localID, m.kind))
        }
    }
    private var holding = false

    /// Every photo and video below "Camera uploads" (all phones) and in every other folder backups ever went to, however
    /// they are sorted in there; folder by folder, 1 000 per request.
    func listLibrary() async throws -> [CloudItem] {
        guard DrimeAPI.shared.isConnected else { throw DrimeError.notConnected }
        let root = try await findRoot(again: true)      // it may have been deleted since
        var out: [CloudItem] = [], seen = Set<Int64>(), lists: [DrimeEntry] = [], there: [String: DrimeEntry] = [:]
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        func date(_ s: String?) -> Date? { s.flatMap { f.date(from: $0) ?? plain.date(from: $0) } }
        func walk(_ start: Folder) async throws {
            var queue: [(dir: Folder, below: String)] = [(start, "\(start.entry.id)")]
            while !queue.isEmpty {
                try Task.checkCancellation()
                let (dir, below) = queue.removeFirst()
                guard seen.insert(dir.entry.id).inserted else { continue }   // one chosen folder can lie in another
                byID[dir.entry.id] = dir
                let inside = try await DrimeAPI.shared.children(of: dir.entry)
                looked[dir.entry.id] = (Self.names(inside), Date().addingTimeInterval(900), Date())
                for e in inside {
                    if e.isFolder {
                        let key = "\(below)/\(e.name)"
                        queue.append((Folder(entry: e, path: dir.path.isEmpty ? e.name : "\(dir.path)/\(e.name)"), key))
                        folders[key] = e; there[key] = e
                        continue
                    }
                    if dir.entry.id == root?.id, LocationFile.matches(e.name) { lists.append(e); continue }
                    let media = e.type == "image" || e.type == "video" || (e.mime?.hasPrefix("image/") ?? false) || (e.mime?.hasPrefix("video/") ?? false)
                    guard media, !HiddenListFile.matches(e.name) else { continue }
                    let modified = e.clientLastModified.map { Date(timeIntervalSince1970: Double($0) / 1000) }
                    out.append(CloudItem(entryID: e.id, hash: e.hash, name: e.name, size: e.fileSize ?? 0, fileHash: e.fileHash,
                                         parentID: e.parentId, folder: dir.path, mime: e.mime,
                                         captured: date(e.capturedAt) ?? modified, modified: modified ?? date(e.createdAt),
                                         thumbnail: e.thumbnailURL, dated: date(e.capturedAt) != nil,
                                         workspace: e.workspaceId == 0 ? nil : e.workspaceId))
                }
            }
        }
        if let root { try await walk(Folder(entry: root, path: "")) }
        // (if one can't be read now, the listing fails: with less than all folders photos would vanish from the app)
        for l in try await BackupPlace.shared.gather(lists, in: root) where !seen.contains(l.id) {
            if let f = try await locate(l.id, in: l) { try await walk(f.folder) }
        }
        folders = there     // nothing goes into a folder that is gone (one made meanwhile is found by its name)
        return out
    }

    /// A folder of the backup, as of the last listing
    func knows(_ folder: Int64?) -> Bool { folder.map { byID[$0] != nil } ?? false }

    /// Another folder was chosen: what was found so far stays in use until `prepare` has found the new one.
    func placeChanged() { checked = nil; Devices.shared.lookAgain() }
    /// A folder as the last listing named it
    func path(of folder: Int64) -> String? { byID[folder].map(\.path) }

    func reset() {
        root = nil; device = ""; base = nil; missing = false; checked = nil
        folders = [:]; making = [:]; byID = [:]; albumOf = [:]; names = UploadNames(); looked = [:]; looking = [:]
        Devices.shared.lookAgain()
    }
}
