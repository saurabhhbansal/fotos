import Foundation
import Photos
import UIKit
import BackgroundTasks
import CryptoKit

/// Analyzes the library on the iPhone, like Photos does: the whole backlog overnight on the charger
/// (BGProcessingTask), and only the newest photos while the app is open on battery.
@MainActor @Observable
final class VisionIndexer {
    static let shared = VisionIndexer()
    static let taskID = "org.homeroll.drime.analyze"

    /// Analyzed / analyzable items in the current library (for Settings).
    private(set) var analyzed = 0
    /// Of those, the photos in this iPhone's Photos library (the rest only live in Drime)
    private(set) var localTotal = 0
    private(set) var localAnalyzed = 0
    private(set) var total = 0
    private(set) var running = false
    /// Bumped while a run makes progress so open search results can refresh.
    private(set) var revision = 0
    /// Photos whose faces still need their identity vectors (People waits for them).
    private(set) var facesDue = 0
    /// The faces-only pass while it runs: photos done / photos in this pass.
    private(set) var faceProgress: (done: Int, total: Int)?
    /// Photos that still need their picture vector for search, and the pass that makes only those while it runs.
    private(set) var vectorsDue = 0
    private(set) var vectorProgress: (done: Int, total: Int)?
    /// People shown in Collections (enough photos, or named).
    private(set) var peopleShown = 0

    var enabled = UserDefaults.standard.object(forKey: "analysis.enabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: "analysis.enabled"); enabled ? kick() : stop() }
    }

    /// Nothing is looked at on battery, not even new photos. "Group Photos Now" still runs.
    var chargerOnly = UserDefaults.standard.bool(forKey: "analysis.chargerOnly") {
        didSet { UserDefaults.standard.set(chargerOnly, forKey: "analysis.chargerOnly"); kick() }
    }

    @ObservationIgnored private var task: Task<Void, Never>?
    private var failed = Set<String>()
    /// The night run iOS started: ended when its time is over
    @ObservationIgnored private var night: Task<Void, Never>?
    /// Photos analysed since the copy in Drime was last written (kept over a restart)
    @ObservationIgnored private var sinceExport = UserDefaults.standard.integer(forKey: "analysis.unsent") {
        didSet { if sinceExport % 25 == 0 || sinceExport < oldValue { UserDefaults.standard.set(sinceExport, forKey: "analysis.unsent") } }
    }
    @ObservationIgnored private var clusteredOnce = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {}

    // MARK: Scheduling

    nonisolated static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: .main) { t in
            nonisolated(unsafe) let task = t
            MainActor.assumeIsolated { VisionIndexer.shared.handle(task) }
        }
    }

    /// Long run on the charger, when iOS picks the time (usually at night).
    private func handle(_ t: BGTask) {
        schedule()      // first: if iOS ends the app now, the next night is still asked for
        t.expirationHandler = { Task { @MainActor in VisionIndexer.shared.night?.cancel(); VisionIndexer.shared.stop() } }
        night = Task {
            await PhotoIndex.shared.settled()
            await VisionSync.importIfDue()
            Processors.background = true
            await run(background: true)
            Processors.background = false
            night = nil
            t.setTaskCompleted(success: true)
            schedule()
            kick()          // opened meanwhile: on with it the way it goes in front
        }
    }

    func schedule() {
        guard enabled, !DrimeAPI.resting else { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskID); return }
        let r = BGProcessingTaskRequest(identifier: Self.taskID)
        r.requiresExternalPower = true
        r.requiresNetworkConnectivity = false
        r.earliestBeginDate = Date(timeIntervalSinceNow: 10 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }

    /// App became active, the library changed, or the charger was plugged in.

    func kick() {
        if !FaceStore.usesApple, FaceConsent.given, UserDefaults.standard.integer(forKey: "analysis.faceAlignment") < AnalysisFile.faceAlignment {
            UserDefaults.standard.set(AnalysisFile.faceAlignment, forKey: "analysis.faceAlignment")
            if FaceStore.shared.faceCount > 0 {
                FaceStore.shared.resetAutomaticGrouping()
                Log.note("people: faces from the old alignment reset, analysed again")
            }
        }
        if observers.isEmpty {
            UIDevice.current.isBatteryMonitoringEnabled = true
            let nc = NotificationCenter.default
            for n in [UIDevice.batteryStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange,
                      ProcessInfo.thermalStateDidChangeNotification] {
                observers.append(nc.addObserver(forName: n, object: nil, queue: .main) { _ in
                    Task { @MainActor in VisionIndexer.shared.kick() }
                })
            }
        }
        refreshCounts()
        if FaceConsent.shared.erasing { Task { await FaceConsent.shared.finishErasing() } }
        guard enabled, !RestoreOriginals.shared.running, !regrouping, task == nil, UIApplication.shared.applicationState == .active, PhotoIndex.shared.ready else { return }
        task = Task {
            await VisionSync.importIfDue()
            if !clusteredOnce, !FaceStore.usesApple, FaceStore.shared.faceCount > 0 { await cluster() }
            let plugged = charging
            await run(background: false)
            guard !Task.isCancelled else { return }
            task = nil
            if charging != plugged { kick() }        // on or off the charger meanwhile: another amount of work is right
        }
    }

    func stop() { task?.cancel(); task = nil; rescanTask?.cancel() }

    /// Stops and waits until nothing looks at photos any more.
    func rest() async {
        stop(); night?.cancel()
        for _ in 0..<300 where running || regrouping || looking { try? await Task.sleep(for: .milliseconds(100)) }
    }
    /// What may be looked for has changed (`FaceConsent`).
    func restart() { Task { await rest(); failed.removeAll(); kick() } }

    /// Everything about people was deleted: a later yes starts from nothing.
    func peopleErased() {
        UserDefaults.standard.set(false, forKey: Self.groupedKey)
        UserDefaults.standard.removeObject(forKey: "analysis.regrouped")
        clusteredOnce = false; peopleProblem = nil; rescanNote = nil
        revision += 1
        refreshCounts()
    }

    private var charging: Bool {
        let s = UIDevice.current.batteryState
        #if targetEnvironment(simulator)
        return s == .charging || s == .full || s == .unknown      // the simulator knows no battery
        #else
        // .unknown for a moment after monitoring was switched on: the change that follows starts the full amount (`kick`)
        return s == .charging || s == .full
        #endif
    }

    /// Never in Low Power Mode or when the iPhone is hot.
    private var conditionsOK: Bool {
        !ProcessInfo.processInfo.isLowPowerModeEnabled && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    private var waitsForCharger: Bool { chargerOnly && !charging }

    /// May the run go on? `everything` was decided on the charger; off it again, only the small daily amount is right.
    private func goesOn(background: Bool, everything: Bool) -> Bool {
        if waitsForCharger, !background, !peopleNow { return false }
        if Task.isCancelled || !conditionsOK { return false }
        if background { return true }
        return UIApplication.shared.applicationState == .active && (!everything || charging)
    }

    // MARK: Run

    /// Photos analysed on battery with the app open that only need their faces again (faces-only pass, about
    /// 0.1–0.3 s each on the Neural Engine). The full analysis on battery stays at the recent 200.
    static let facesOnlyBudget = 300
    /// Counted per day: opening the app ten times must not analyse ten times as much on battery.
    private static let budgetKey = "analysis.batteryFaces"
    /// The same for photos that only need their picture vector (a model run each).
    static let vectorBudget = 500
    private static let vectorKey = "analysis.batteryVectors"
    private var facesLeftToday: Int { leftToday(Self.budgetKey, of: Self.facesOnlyBudget) }
    private func spentOnBattery(_ n: Int) { spend(Self.budgetKey, n) }
    private func spentToday(_ key: String) -> Int {
        let d = UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:]
        return d["day"] == Self.today ? d["count"] ?? 0 : 0
    }
    private func leftToday(_ key: String, of budget: Int) -> Int { max(0, budget - spentToday(key)) }
    private func spend(_ key: String, _ n: Int) {
        guard n > 0 else { return }
        UserDefaults.standard.set(["day": Self.today, "count": spentToday(key) + n], forKey: key)
    }
    private static var today: Int { Int(Date().timeIntervalSinceReferenceDate / 86_400) }

    private func run(background: Bool) async {
        guard enabled, !running, !regrouping, conditionsOK else { return }
        running = true
        defer { running = false; faceProgress = nil; vectorProgress = nil; refreshCounts() }
        let everything = background || charging
        // iOS 27: people first, Apple's way. The rest (labels, text, picture vectors) is as before.
        if FaceStore.usesApple, FaceConsent.given, !waitsForCharger || background || peopleNow { await findPeople(background: background, everything: everything) }
        if waitsForCharger, !background { return }
        let due = candidates()
        // Photos analysed before that only need their face vectors again (new alignment, face model added later):
        // a quick faces-only pass, first and also on battery, so People fills again without waiting for a night.
        var quick = due.filter { Self.facesOnly($0) }
        // … or only their picture vector (another search model): after the new photos
        var vectors = due.filter { Self.vectorMissing($0) }
        var todo = due.filter { !VisionStore.shared.isDone($0.asset.id) }
        // the people somebody named first (new faces are compared with theirs), then every photo with a face, then
        // the ones where none was found in the smaller picture; newest first within each
        if quick.count > 1 {
            let known = FaceStore.shared.assetsOfKnownPeople()
            var turns: [[CatalogItem]] = [[], [], []]
            for it in quick {
                turns[known.contains(it.asset.id) ? 0 : (FaceStore.shared.faces(of: it.asset.id).isEmpty ? 2 : 1)].append(it)
            }
            quick = turns[0] + turns[1] + turns[2]
        }
        Log.note("analysis: \(due.count) due, \(quick.count) faces only, \(vectors.count) for search only, \(everything ? "all" : "recent only")")
        if !everything {
            // On battery with the app open: only what was taken lately (it is what people search for first).
            let recent = Date().addingTimeInterval(-30 * 86_400)
            todo = Array(todo.filter { $0.taken >= recent }.prefix(200))
            // looking again where no face was found waits for the charger
            quick = Array(quick.filter { FaceStore.shared.needsEmbedding($0.asset.id) }.prefix(facesLeftToday))
            vectors = Array(vectors.prefix(leftToday(Self.vectorKey, of: Self.vectorBudget)))
        }
        var done = 0, newFaces = 0

        // 1. faces only
        if !quick.isEmpty { faceProgress = (0, quick.count) }
        var quickDone = 0, quickNew = 0
        for it in quick {
            guard goesOn(background: background, everything: everything) else { break }
            let id = it.asset.id
            guard let picture = await Self.picture(it) else { failed.insert(id); continue }
            let (image, orientation) = picture
            let known = FaceStore.shared.placed(in: id)
            let found = await VisionWork.run { try? VisionAnalyzer.faces(image, orientation: orientation, known: known) }
            guard let found else { failed.insert(id); continue }
            // no face this time (a smaller picture than before?): keep the faces and who they are, not again
            if !found.isEmpty { FaceStore.shared.put(asset: id, found) }
            if FaceEmbedder.shared?.works ?? false {
                FaceStore.shared.markTried(id)
                VisionStore.shared.noteFaces(id, faces: found.filter { $0.w >= 0.04 }.count, pass: VisionAnalyzer.facePass,
                                             edge: Self.faceEdge(it, image))
            }
            // still without a vector (the model could not load): not again in this session
            if FaceStore.shared.needsEmbedding(id) { failed.insert(id) }
            if found.contains(where: \.usable) { quickNew += 1 }
            quickDone += 1; done += 1; sinceExport += 1
            faceProgress = (quickDone, quick.count)
            // group as it goes, so the first people show up within a minute or two
            if quickDone % 150 == 0, quickNew > 0 { await cluster(); quickNew = 0 }
        }
        if !everything { spentOnBattery(quickDone) }
        if quickDone > 0 { Log.note("analysis: faces again for \(quickDone) of \(quick.count) photos") }
        faceProgress = nil
        if !(background && Task.isCancelled) {
            if newModelReady() {
                // everyone's faces have their new vectors: form the unnamed groups anew once, and let go of faces that
                // were put to a named person by mistake (names and choices made by hand stay)
                await cluster(regroup: true)
                UserDefaults.standard.set(FaceModel.current.id, forKey: "analysis.regrouped")
            } else if quickNew > 0 || (quickDone > 0 && !clusteredOnce) { await cluster() }
        }

        // 2. the full analysis
        var fullDone = 0
        var counted = Date()
        for it in todo {
            guard goesOn(background: background, everything: everything) else { break }
            let id = it.asset.id
            guard let picture = await Self.picture(it) else { failed.insert(id); continue }
            let (image, orientation) = picture
            let started = Date()
            let known = FaceStore.shared.placed(in: id), people = FaceConsent.given
            let embedder = FaceStore.usesApple ? nil : FaceEmbedder.shared
            let result = await VisionWork.run(everything ? .utility : .background) {
                try? VisionAnalyzer.analyze(image, orientation: orientation, known: known, embedder: embedder, faces: people)
            }
            guard let result else { failed.insert(id); continue }
            // the picture model gave no vector for this one: not again in this session (it would stay due)
            if result.clip == nil, CLIPEncoder.shared != nil { failed.insert(id) }
            let faces = result.faces
            var analysis = result.analysis
            // without a face model, or a yes to People, the faces are due when it comes
            if people, Self.recognisesFaces { analysis.faceEdge = Self.faceEdge(it, image) } else { analysis.facePass = nil }
            VisionStore.shared.put(id, sha: Self.sha(it), analysis)
            if let v = result.clip { VisionStore.shared.putCLIP(id, CLIPEncoder.pack(v)) }
            if !FaceStore.usesApple, people, FaceConsent.given {
                FaceStore.shared.put(asset: id, faces)
                if FaceEmbedder.shared?.works ?? false { FaceStore.shared.markTried(id) }
            }
            if faces.contains(where: \.usable) { newFaces += 1 }
            done += 1; fullDone += 1; sinceExport += 1
            if fullDone <= 3 || !faces.isEmpty {
                Log.note("analysis: photo \(fullDone) of \(todo.count) took \(Int(Date().timeIntervalSince(started) * 1000)) ms, \(image.width)×\(image.height) px, \(faces.count) faces")
            }
            if fullDone % 25 == 0, Date().timeIntervalSince(counted) > 4 { refreshCounts(); revision += 1; counted = Date(); Log.note("analysis: \(fullDone) of \(todo.count)") }
            if fullDone % 500 == 0 { await cluster(); await writeCopy(wait: background) }
        }
        // 3. only the picture vector
        if !vectors.isEmpty { vectorProgress = (0, vectors.count) }
        var vectorsDone = 0
        for it in vectors {
            guard goesOn(background: background, everything: everything), CLIPEncoder.shared?.imageWorks ?? false else { break }
            let id = it.asset.id
            guard let picture = await Self.picture(it) else { failed.insert(id); continue }
            let (image, orientation) = picture
            let vector = await VisionWork.run(everything ? .utility : .background) { VisionAnalyzer.vector(image, orientation: orientation) }
            guard let vector else { failed.insert(id); continue }
            VisionStore.shared.putCLIP(id, CLIPEncoder.pack(vector))
            done += 1; vectorsDone += 1; sinceExport += 1
            vectorProgress = (vectorsDone, vectors.count)
            if vectorsDone % 100 == 0 { revision += 1 }
        }
        if !everything { spend(Self.vectorKey, vectorsDone) }
        if vectorsDone > 0 { Log.note("analysis: search only for \(vectorsDone) of \(vectors.count) photos") }
        vectorProgress = nil
        // after an expired night run the rest waits for the next start (iOS wants the task to end quickly)
        if !(background && Task.isCancelled), newFaces > 0 || (done > 0 && !clusteredOnce) { await cluster() }
        if done > 0 { revision += 1 }
        // Not a file for every new photo, but one a day when everything is done
        let last = UserDefaults.standard.object(forKey: "analysis.exported") as? Date ?? .distantPast
        if sinceExport >= 100 || (sinceExport > 0 && todo.count + quick.count + vectors.count == done && Date().timeIntervalSince(last) > 86_400) {
            await writeCopy(wait: background)
        }
        Log.note("analysis: \(done) new, \(VisionStore.shared.count) total")
    }

    /// In front, nothing waits for the upload: a slow connection held up the whole analysis.
    private func writeCopy(wait: Bool) async {
        let had = sinceExport
        let t = Task { if await VisionSync.export() { sinceExport = max(0, sinceExport - had) } }
        guard wait else { return }
        await withTaskCancellationHandler { await t.value } onCancel: { t.cancel() }
    }

    /// Not analyzed yet, newest first. Hidden items are left alone.
    private func candidates() -> [CatalogItem] {
        let hidden = Set(PhotoIndex.shared.hiddenIDs)
        #if DEBUG
        // Test: the analysis is busy while other screens open (it once froze the app together with Collections)
        if ProcessInfo.processInfo.environment["HR_TEST_ANALYSIS"] == "busy", VisionStore.shared.count > 0 {
            return Array(PhotoIndex.shared.items.values.filter { !hidden.contains($0.asset.id) && !failed.contains($0.asset.id) }.prefix(6))
        }
        #endif
        return PhotoIndex.shared.items.values
            .filter { !hidden.contains($0.asset.id) && !failed.contains($0.asset.id) && Self.due($0) }
            .sorted { $0.taken > $1.taken }
    }

    /// Group new faces into people (off the main thread). Faces of deleted or hidden photos take no part.
    /// Collections and People reload their list afterwards (`peopleChanged`).
    private(set) var regrouping = false
    var retryCount: Int { failed.count }
    func retryFailed() {
        guard !running, !regrouping else { return }
        failed.removeAll()
        kick()
    }

    @ObservationIgnored private var rescanTask: Task<Void, Never>?
    private(set) var rescanNote: String?
    var rescanning: Bool { regrouping && faceProgress != nil }

    func stopRescan() { rescanTask?.cancel() }

    /// Explicit, local-only refresh of existing face crops. Skip small cloud
    /// thumbnails and never fetch an original or erase unmatched records.
    func rescanPeople() {
        guard enabled, FaceConsent.given, !running, !regrouping, rescanTask == nil else { return }
        guard conditionsOK else { rescanNote = "Turn off Low Power Mode or let the iPhone cool down first."; return }
        regrouping = true
        rescanNote = nil
        rescanTask = Task {
            defer { faceProgress = nil; regrouping = false; rescanTask = nil }
            let library = Self.library()
            let ids = Set(FaceStore.shared.allFaces().filter { !$0.manual }.map(\.asset)).intersection(library).sorted()
            var refreshed = 0
            faceProgress = (0, ids.count)
            for (i, id) in ids.enumerated() {
                guard !Task.isCancelled, enabled, conditionsOK, UIApplication.shared.applicationState == .active else {
                    rescanNote = "Stopped after \(i) of \(ids.count) photos. Regrouping was skipped."
                    return
                }
                defer { faceProgress = (i + 1, ids.count) }
                guard let item = PhotoIndex.shared.item(id), !item.asset.isHidden else { continue }
                let found = await Task.detached(priority: .utility) { () -> [DetectedFace]? in
                    if item.isLocal {
                        guard let (image, orientation) = await Self.picture(item) else { return nil }
                        return await VisionWork.run { try? VisionAnalyzer.faces(image, orientation: orientation) }
                    }
                    guard let data = OfflineStore.shared.data(.preview, id), let image = Self.decode(data) else { return nil }
                    return await VisionWork.run { try? VisionAnalyzer.faces(image) }
                }.value
                guard !Task.isCancelled, let found, PhotoIndex.shared.item(id)?.token == item.token,
                      PhotoIndex.shared.item(id)?.asset.isHidden == false else { continue }
                if FaceStore.shared.refreshDetections(asset: id, found: found) > 0 { refreshed += 1 }
            }
            faceProgress = nil
            guard !Task.isCancelled, enabled else { rescanNote = "Rescan stopped."; return }
            await cluster(regroup: true)
            revision += 1
            rescanNote = "Refreshed faces in \(refreshed) of \(ids.count) photos. Other photos kept their previous face data."
            VisionSync.exportSoon()
        }
    }

    func regroupPeople() async {
        guard FaceConsent.given, !running, !regrouping else { return }
        regrouping = true
        defer { regrouping = false }
        await cluster(regroup: true)
        revision += 1
        VisionSync.exportSoon()
    }

    private func cluster(regroup: Bool = false) async {
        guard FaceConsent.given else { return }
        clusteredOnce = true
        if FaceStore.usesApple { return }   // `findPeople` groups them
        let library = Self.library()
        let (r, removed) = await Task.detached(priority: .utility) { () -> (PeopleClusterer.Result, Int) in
            let r = PeopleClusterer.run(library: library, regroup: regroup)
            return (r, FaceStore.shared.removeEmptyUnnamedPeople())
        }.value
        Log.note("people: \(r.joined) joined, \(r.created) new, \(r.merged) merged, \(removed) empty removed")
        refreshPeople()
        writeStatus()
        NotificationCenter.default.post(name: .peopleChanged, object: nil)
        ContactNaming.shared.refresh()
    }

    /// The faces of this library have the current model's vectors (all but a few that cannot be read) and the
    /// groups were not formed with them yet.
    private func newModelReady() -> Bool {
        guard FaceConsent.given, FaceEmbedder.shared?.works ?? false, FaceStore.shared.faceCount > 0,
              UserDefaults.standard.string(forKey: "analysis.regrouped") != FaceModel.current.id else { return false }
        let library = Self.library()
        let waiting = FaceStore.shared.assetsNeedingEmbedding().intersection(library).subtracting(failed).count
        return waiting * 50 <= FaceStore.shared.faceCount
    }

    /// This app's own face model does the recognising (before iOS 27), and may (`FaceConsent`).
    nonisolated static var recognisesFaces: Bool { !FaceStore.usesApple && FaceConsent.given && (FaceEmbedder.shared?.works ?? false) }

    // MARK: Apple's face grouping (iOS 27)

    /// Why People gets no further, in Apple's words
    private(set) var peopleProblem: String?
    private(set) var grouping = false
    /// Asked for: all photos now, also on battery
    @ObservationIgnored private var peopleNow = false
    /// Photos a day on battery with the app open; all of them on the charger
    static let peopleOnBattery = 1_500

    /// Not looked at yet, edited since, or only seen as a thumbnail while a bigger picture is here by now.
    private static func peopleDue(_ it: CatalogItem) -> Bool {
        guard let s = FaceStore.shared.seen(it.asset.id) else { return true }
        if s.token != it.token { return true }
        return s.edge < bigEnough && !it.isLocal && OfflineStore.shared.has(.preview, it.asset.id)
    }

    /// Every photo goes to Apple's analyzer once, newest first; it groups the faces now and then on the way, so that the first
    /// people show up soon, and at the end.
    private func findPeople(background: Bool, everything: Bool) async {
        let store = FaceStore.shared, library = Self.library()
        guard PhotoIndex.shared.ready, !library.isEmpty else { return }
        peopleProblem = nil
        ApplePeople.clean()
        defer { ApplePeople.clean(); faceProgress = nil; grouping = false; peopleNow = false }
        do {
            // Gone from the library or hidden: out of Apple's data, too (never on the word of a library that is suddenly empty).
            // Who is in a hidden photo stays known on this iPhone, shown nowhere: unhidden, it is with its people again,
            // with names and corrections, once it has been looked at anew.
            // With access to some photos only, one that can't be seen may still be there: only the hidden ones go.
            let full = PhotoAccess.full
            let seen = store.seenAssets
            let gone = full ? seen.subtracting(library) : seen.subtracting(library).intersection(PhotoIndex.shared.hiddenIDs)
            if !gone.isEmpty, gone.count * 2 < seen.count || gone.count < 200 {
                try await ApplePeople.remove(Array(gone))
                let hidden = gone.intersection(PhotoIndex.shared.hiddenIDs)
                store.forget(Array(hidden), faces: false)
                store.forget(Array(gone.subtracting(hidden)), faces: true)
                UserDefaults.standard.set(false, forKey: Self.groupedKey)
            }
            // hidden first, deleted later
            let lost = store.faceAssets.subtracting(PhotoIndex.shared.items.keys)
            if full, !lost.isEmpty, lost.count * 2 < store.faceAssets.count || lost.count < 200 { store.forget(Array(lost), faces: true) }
            store.forget(try await ApplePeople.missing(store.seenAssets), faces: false)

            let hidden = Set(PhotoIndex.shared.hiddenIDs)
            var due = PhotoIndex.shared.items.values
                .filter { !hidden.contains($0.asset.id) && !failed.contains($0.asset.id) && Self.peopleDue($0) }
                .sorted { $0.taken > $1.taken }
            let all = due.count, limited = !everything && !peopleNow
            if limited { due = Array(due.prefix(leftToday(Self.peopleKey, of: Self.peopleOnBattery))) }
            Log.note("people (Apple): \(all) photos due, \(due.count) now")
            if !due.isEmpty { faceProgress = (0, due.count) }
            var done = 0, refused = 0, next = 300
            while done < due.count {
                guard goesOn(background: background, everything: everything && !peopleNow) else { break }
                let batch = Array(due[done..<min(done + 12, due.count)])
                let (files, edges) = await Self.files(batch)
                let started = Date()
                var found: [String: [DetectedFace]] = [:]
                do { found = try await ApplePeople.add(files) } catch {
                    // one unreadable picture must not cost the others: each on its own
                    if Task.isCancelled { break }
                    for (id, url) in files { if let f = try? await ApplePeople.add([id: url]) { found.merge(f) { $1 } } }
                    if found.isEmpty, !files.isEmpty { refused += 1; if refused == 3 { throw error } }
                }
                for url in files.values { try? FileManager.default.removeItem(at: url) }
                if !found.isEmpty { refused = 0; UserDefaults.standard.set(false, forKey: Self.groupedKey) }
                let down = Self.boxes[Self.system]
                store.put(batch.compactMap { it in
                    let id = it.asset.id
                    guard let f = found[id] else { failed.insert(id); return nil }
                    return (id, .init(token: it.token, edge: edges[id] ?? 0), down.map { d in f.map { Self.turned($0, d) } } ?? f)
                })
                done += batch.count
                if limited { spend(Self.peopleKey, batch.count) }
                faceProgress = (done, due.count)
                if done <= 36 { Log.note("people (Apple): \(files.count) photos, \(found.values.map(\.count).reduce(0, +)) faces in \(Int(Date().timeIntervalSince(started) * 1000)) ms") }
                if done >= next, done < due.count { next = done * 3; try await group() }
            }
            if !Task.isCancelled { try await group() }
            faceProgress = nil
            if !Task.isCancelled { await lookAtPeople(background: background, limit: limited ? leftToday(Self.looksKey, of: 400) : .max) }
        } catch is CancellationError {
        } catch {
            peopleProblem = error.localizedDescription
            Log.note("people (Apple): \(error)")
        }
        refreshCounts()
    }

    /// The grouping was taken over completely (the app may end in between).
    private static let groupedKey = "analysis.appleGrouped", peopleKey = "analysis.batteryPeople"
    private static let namedKey = "analysis.appleNames", looksKey = "analysis.batteryLooks", boxesKey = "analysis.appleBoxes"

    private func group() async throws {
        // once more after beta 7, which forgot Apple's names of the faces
        guard !UserDefaults.standard.bool(forKey: Self.groupedKey) || !UserDefaults.standard.bool(forKey: Self.namedKey) else { return }
        grouping = true
        defer { grouping = false }
        let started = Date()
        await settleBoxes()
        let groups = try await ApplePeople.group(FaceStore.shared.faceAssets)
        let took = Date().timeIntervalSince(started)
        let new = await Task.detached(priority: .utility) { FaceStore.shared.take(groups) }.value
        UserDefaults.standard.set(true, forKey: Self.groupedKey); UserDefaults.standard.set(true, forKey: Self.namedKey)
        Log.note("people (Apple): \(groups.count) faces in \(Set(groups.map(\.group)).count) groups after \(Int(took * 1000)) ms, \(new.people) new")
        revision += 1
        refreshPeople()
        writeStatus()
        NotificationCenter.default.post(name: .peopleChanged, object: nil)
    }

    // Which way up Apple's boxes are, for this version of iOS
    private static var boxes: [String: Bool] { UserDefaults.standard.dictionary(forKey: boxesKey) as? [String: Bool] ?? [:] }
    private static var system: String { let v = ProcessInfo.processInfo.operatingSystemVersion; return "\(v.majorVersion).\(v.minorVersion)" }
    private nonisolated static func turned(_ f: DetectedFace, _ upsideDown: Bool) -> DetectedFace {
        var f = f
        if upsideDown { f.y = 1 - f.y - f.h }
        f.fromTop = true
        return f
    }
    /// Compared with where Vision sees faces, on a few photos with somebody in them.
    private func settleBoxes() async {
        let store = FaceStore.shared
        guard Self.boxes[Self.system] == nil else { return }
        let library = Self.library()
        let some = Array(Set(store.allFaces().filter { library.contains($0.asset) && $0.face.w > 0.06 }.map(\.asset)).sorted().prefix(80))
        var votes: [Int] = []
        for id in some {
            if Task.isCancelled { return }
            guard let it = PhotoIndex.shared.item(id), let (image, orientation) = await Self.picture(it) else { continue }
            let look = await VisionWork.run(.utility) { () -> (URL, [CGRect])? in
                let up = VisionAnalyzer.upright(image, orientation)
                guard let seen = try? VisionAnalyzer.faces(up, embedder: nil), !seen.isEmpty, let url = ApplePeople.write(up) else { return nil }
                return (url, seen.map(\.box))
            }
            guard let (url, seen) = look else { continue }
            votes += ((try? await ApplePeople.boxes(url)) ?? []).map { FaceBoxes.vote($0, seen: seen) }
            try? FileManager.default.removeItem(at: url)
            guard let down = FaceBoxes.upsideDown(votes) else { continue }
            Log.note("people (Apple): face boxes count from the \(down ? "bottom" : "top") (\(votes.count) faces compared)")
            var all = Self.boxes; all[Self.system] = down
            await Task.detached(priority: .utility) { store.settleBoxes(upsideDown: down) }.value
            UserDefaults.standard.set(all, forKey: Self.boxesKey)
            showAnew(Set(store.allPeople().map(\.id)))
            return
        }
    }
    private func showAnew(_ people: Set<String>) {
        for p in people { PersonThumbs.forget(p); ImageCache.shared.bumpPerson(p) }
    }

    private(set) var looking = false
    /// Apple tells where a face is and whose, not how good it is or whom it resembles. This app's own face model looks at a
    /// few faces of everybody: for a picture that shows the face, and to find people who may be the same (Review More Photos).
    func lookAtPeople(first: String? = nil, background: Bool = false, limit: Int = .max) async {
        guard FaceStore.usesApple, FaceConsent.given, !looking, limit > 0 else { return }
        looking = true
        defer { looking = false }
        let store = FaceStore.shared, library = Self.library()
        var done = 0, changed = Set<String>(), had = Set<String>()
        // somebody whose biggest faces show none gets others in the next round
        rounds: for _ in 0..<4 {
            let todo = await Task.detached(priority: .utility) { store.toLookAt(visible: library, first: first) }.value.filter { had.insert($0).inserted }
            if todo.isEmpty { break }
            for id in todo {
                if Task.isCancelled || done >= limit || (first == nil && !conditionsOK) { break rounds }
                if !background, UIApplication.shared.applicationState != .active { break rounds }
                guard let it = PhotoIndex.shared.item(id), let (image, orientation) = await Self.picture(it) else { continue }
                let found = await VisionWork.run(first == nil ? .utility : .userInitiated) { try? VisionAnalyzer.faces(image, orientation: orientation) }
                guard let found, PhotoIndex.shared.item(id)?.token == it.token else { continue }
                changed.formUnion(store.saw(id, found)); done += 1
                if done % 25 == 0 { showAnew(changed); changed = [] }
            }
        }
        showAnew(changed)
        if first == nil, limit != .max { spend(Self.looksKey, done) }
        if done > 0 { Log.note("people (Apple): looked at faces in \(done) photos"); revision += 1 }
    }

    /// The pictures as files, a few at a time; without one the photo waits for the next session.
    private nonisolated static func files(_ batch: [CatalogItem]) async -> ([String: URL], [String: Int]) {
        await withTaskGroup(of: (String, URL, Int)?.self) { g in
            var rest = batch.makeIterator(), files: [String: URL] = [:], edges: [String: Int] = [:]
            func more() {
                guard let it = rest.next() else { return }
                g.addTask {
                    // A photo of this iPhone, or the preview kept here, is as big as it gets – whatever its size: a small
                    // one would be looked at again in every run
                    let best = it.isLocal || OfflineStore.shared.has(.preview, it.asset.id)
                    guard let (image, orientation) = await picture(it),
                          let url = await VisionWork.run(.utility, { ApplePeople.write(VisionAnalyzer.upright(image, orientation)) }) else { return nil }
                    return (it.asset.id, url, best ? bigEnough : max(image.width, image.height))
                }
            }
            for _ in 0..<3 { more() }
            while let r = await g.next() {
                if let (id, url, edge) = r { files[id] = url; edges[id] = edge }
                more()
            }
            return (files, edges)
        }
    }

    /// "Group Faces Now": all photos, also on battery.
    func findPeopleNow() {
        guard enabled, FaceStore.usesApple, FaceConsent.given, !running else { return }
        guard conditionsOK else { peopleProblem = "Turn off Low Power Mode or let the iPhone cool down first."; return }
        failed.removeAll()
        peopleNow = true
        kick()
    }

    /// Everything about people from nothing again: Apple's data, names and corrections.
    func startPeopleOver() async {
        guard FaceStore.usesApple, FaceConsent.given, !running, task == nil else { return }
        regrouping = true
        do { try await ApplePeople.startOver(); FaceStore.shared.reset() } catch { peopleProblem = error.localizedDescription }
        UserDefaults.standard.set(false, forKey: Self.groupedKey)
        regrouping = false
        revision += 1
        NotificationCenter.default.post(name: .peopleChanged, object: nil)
        findPeopleNow()
    }

    /// The photos People counts: in the library and not hidden.
    static func library() -> Set<String> {
        Set(PhotoIndex.shared.items.keys).subtracting(PhotoIndex.shared.hiddenIDs)
    }

    /// Analysed already (labels, text): only the faces need their identity vectors again, which the faces-only pass does in
    /// a fraction of the time.
    static func facesOnly(_ it: CatalogItem) -> Bool {
        VisionStore.shared.isDone(it.asset.id) && facesWaiting(it)
    }

    /// Analysed, but without a picture vector of this app's model: it was looked at before the model was there, with another
    /// model, or the analysis came from a device with another one. Only the vector is made.
    static func vectorMissing(_ it: CatalogItem) -> Bool {
        let id = it.asset.id
        return VisionStore.shared.isDone(id) && (CLIPEncoder.shared?.imageWorks ?? false) && !VisionStore.shared.hasCLIP(id)
    }

    /// Long edge noted with the faces. A preview counts as big enough whatever its size: there is nothing bigger to
    /// wait for (a small picture would be looked at again and again).
    static func faceEdge(_ it: CatalogItem, _ image: CGImage) -> Int {
        let edge = max(image.width, image.height)
        return it.isLocal || OfflineStore.shared.has(.preview, it.asset.id) ? max(edge, bigEnough) : edge
    }
    private nonisolated static let bigEnough = 900

    /// The faces need another look: a better face model, or a bigger picture than the one they were looked for in.
    /// A bigger picture is never downloaded for that: photos only in Drime wait until their preview is on the iPhone.
    static func facesWaiting(_ it: CatalogItem) -> Bool {
        guard recognisesFaces else { return false }
        let id = it.asset.id
        if FaceStore.shared.needsEmbedding(id) { return true }
        guard let a = VisionStore.shared.analysis(id) else { return false }
        let outdated = (a.facePass ?? 0) < VisionAnalyzer.facePass
        if it.isLocal { return outdated }
        return (outdated || (a.faceEdge ?? 0) < bigEnough) && OfflineStore.shared.has(.preview, id)
    }

    /// Not analyzed with the current analyzer, or analyzed before the face model (or the picture model) was there.
    /// Only the model files are checked here: the models load on the first picture, off the main thread.
    static func due(_ it: CatalogItem) -> Bool {
        !VisionStore.shared.isDone(it.asset.id) || facesWaiting(it) || vectorMissing(it)
    }

    func refreshCounts() {
        let hidden = Set(PhotoIndex.shared.hiddenIDs)
        let ids = PhotoIndex.shared.items.keys.filter { !hidden.contains($0) }
        total = ids.count
        analyzed = ids.filter { VisionStore.shared.isDone($0) }.count
        let local = ids.filter { PhotoIndex.shared.items[$0]?.isLocal == true }
        localTotal = local.count
        localAnalyzed = local.filter { VisionStore.shared.isDone($0) }.count
        vectorsDue = ids.filter { id in !failed.contains(id) && (PhotoIndex.shared.items[id].map(Self.vectorMissing) ?? false) }.count
        if !FaceConsent.given {
            facesDue = 0
        } else if FaceStore.usesApple {
            facesDue = ids.filter { id in !failed.contains(id) && (PhotoIndex.shared.items[id].map(Self.peopleDue) ?? false) }.count
        } else if FaceEmbedder.shared?.works ?? false {
            let waiting = FaceStore.shared.assetsNeedingEmbedding()
            facesDue = waiting.isEmpty ? 0 : ids.filter { waiting.contains($0) && !failed.contains($0) }.count
        } else {
            facesDue = 0
        }
        refreshPeople()
        writeStatus()
    }

    private func refreshPeople() {
        peopleShown = FaceStore.shared.shown(withHidden: false, visible: Self.library()).count
    }

    /// Simulator smoke test: progress where the UI test can read it (it waits for the analysis instead of sleeping).
    private func writeStatus() {
        #if DEBUG && targetEnvironment(simulator)
        let people = FaceStore.shared.shown(withHidden: false, visible: Self.library()).count
        let all = FaceStore.shared.allFaces()
        let s: [String: Any] = ["analyzed": analyzed, "total": total, "due": candidates().count, "running": running,
                                "faces": FaceStore.shared.faceCount, "people": people,
                                // why People may stay empty: faces with an identity vector / usable for grouping
                                "facesWithVectors": all.filter { $0.face.embedding != nil }.count,
                                "facesUsable": all.filter { $0.face.usable }.count,
                                "faceQualities": all.map { "\($0.face.quality)/\($0.face.w)" }.joined(separator: " "),
                                "faceModel": FaceEmbedder.shared == nil ? "missing" : (FaceEmbedder.shared!.works ? "ok" : "failed"),
                                "faceModelID": FaceModel.current.id,
                                "faceSims": Self.pairwise(all.compactMap(\.face.embedding)),
                                "facesInLibrary": all.filter { Self.library().contains($0.asset) }.count,
                                "lastCluster": PeopleClusterer.lastNote]
        if let d = try? JSONSerialization.data(withJSONObject: s) {
            try? d.write(to: URL(fileURLWithPath: "/tmp/hr-analysis.json"), options: .atomic)
        }
        #endif
    }

    /// Cosine similarity of every pair (simulator diagnostics only).
    static func pairwise(_ v: [[Float]]) -> String {
        var out: [String] = []
        for i in v.indices { for j in v.indices where j > i { out.append(String(format: "%.2f", FaceEmbedder.cosine(v[i], v[j]))) } }
        return out.joined(separator: " ")
    }

    /// Content hash of the item's original (the key of the copy in Drime).
    static func sha(_ it: CatalogItem) -> String? {
        switch it.source {
        case .local(let lid), .freed(let lid): return Ledger.shared.record(local: lid)?.sha256
        case .cloud(let e): return Ledger.shared.cloud[e]?.fileHash
        }
    }

    // MARK: Pictures

    /// The picture to analyze: from Photos (never downloading from iCloud), or the preview kept on the iPhone,
    /// or Drime's thumbnail for items that only live in Drime.
    nonisolated static func picture(_ it: CatalogItem) async -> (CGImage, CGImagePropertyOrientation)? {
        switch it.source {
        case .local(let lid):
            guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject
            else { return nil }
            for mode in [PHImageRequestOptionsDeliveryMode.highQualityFormat, .fastFormat] {
                if let img = await request(a, mode: mode), let cg = img.cgImage { return (cg, orientation(img.imageOrientation)) }
            }
            return nil
        case .freed, .cloud:
            if let d = OfflineStore.shared.data(.preview, it.asset.id), let cg = decode(d) { return (cg, .up) }
            if let img = await MediaSource.shared.image(it.asset.id, .thumbnail), let cg = img.cgImage {
                return (cg, orientation(img.imageOrientation))
            }
            return nil
        }
    }

    private nonisolated static func request(_ a: PHAsset, mode: PHImageRequestOptionsDeliveryMode) async -> UIImage? {
        let o = PHImageRequestOptions()
        o.deliveryMode = mode
        o.resizeMode = .fast
        o.isNetworkAccessAllowed = false
        o.isSynchronous = false
        let size = CGSize(width: VisionAnalyzer.faceEdge, height: VisionAnalyzer.faceEdge)
        return await PhotosAnswer<UIImage>.to(quiet: 15) { w in
            let id = PHImageManager.default().requestImage(for: a, targetSize: size, contentMode: .aspectFit, options: o) { img, _ in w.give(img) }
            return { PHImageManager.default().cancelImageRequest(id) }
        }
    }

    private nonisolated static func decode(_ d: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                                            kCGImageSourceThumbnailMaxPixelSize: VisionAnalyzer.faceEdge] as CFDictionary)
    }

    nonisolated static func orientation(_ o: UIImage.Orientation) -> CGImagePropertyOrientation {
        switch o {
        case .up: .up; case .down: .down; case .left: .left; case .right: .right
        case .upMirrored: .upMirrored; case .downMirrored: .downMirrored
        case .leftMirrored: .leftMirrored; case .rightMirrored: .rightMirrored
        @unknown default: .up
        }
    }
}

extension Notification.Name {
    /// People were grouped again (new people, faces joined): lists of people reload.
    static let peopleChanged = Notification.Name("peopleChanged")
}

/// The analysis is also kept in Drime, in the app's folder: labels, text and faces keyed by the files' SHA-256, plus the people and their
/// names. A new iPhone (or a reinstall) searches the whole library and knows everyone at once instead of analyzing again for nights.
/// Each device sends what it has found in parts of its own (`AnalysisParts`), and reads everybody's.
@MainActor
enum VisionSync {
    typealias File = AnalysisFile.File
    typealias SyncFace = AnalysisFile.SyncFace
    static func pack(_ v: [Float]) -> String { AnalysisFile.pack(v) }
    nonisolated static func unpack(_ s: String) -> [Float]? { AnalysisFile.unpack(s) }

    private static var exportTask: Task<Void, Never>?
    private static var exporting = false

    /// After a change by hand (name, merge …): upload in a little while, once the person is done.
    static func exportSoon() {
        exportTask?.cancel()
        exportTask = Task { try? await Task.sleep(for: .seconds(45)); if !Task.isCancelled { await export() } }
    }

    /// Pull the copies from Drime about once a day and adopt what this iPhone has not analyzed itself.
    static func importIfDue() async {
        guard DrimeAPI.shared.token != nil else { return }
        let last = UserDefaults.standard.object(forKey: "analysis.imported") as? Date ?? .distantPast
        guard Date().timeIntervalSince(last) > 86_400 else { return }
        do {
            guard let folder = try await DrimeAPI.shared.appFolder(create: false, workspace: DrimeAPI.shared.home) else {
                UserDefaults.standard.set(Date(), forKey: "analysis.imported"); return
            }
            let there = try await files(in: folder)
            await PhotoIndex.shared.settled()
            var bySHA: [String: [String]] = [:], wanted = Set<String>()
            for it in PhotoIndex.shared.items.values {
                guard let s = VisionIndexer.sha(it) else { continue }
                bySHA[s, default: []].append(it.asset.id)
                if VisionStore.shared.analysis(it.asset.id) == nil { wanted.insert(AnalysisParts.Read.short(s)) }
            }
            var read = kept(readFile, AnalysisParts.Read.self).flatMap { $0.scope == scope ? $0 : nil } ?? AnalysisParts.Read(scope: scope)
            read.keep(only: Set(there.map(\.entry.id)))
            let library = VisionIndexer.library(), people = FaceConsent.keepsCopy, asked = scope
            // The first one to know a photo counts: this device's own parts (after a reinstall), then those of the others, the newest first
            let mine = Devices.shared.id
            let list = there.sorted { a, b in
                func rank(_ f: (entry: DrimeEntry, device: String?, part: Int)) -> Int { f.device == nil ? 2 : f.device == mine ? 0 : 1 }
                return (rank(a), a.device ?? "", -a.part, -a.entry.id) < (rank(b), b.device ?? "", -b.part, -b.entry.id)
            }
            var n = 0, loaded = 0, over = Set<String>(), lists: [String: [PersonRecord]] = [:]
            for f in list {
                let device = f.device ?? "v1"
                guard !over.contains(device) else { read.done(f.entry.id, shas: [String]()); continue }     // a newer one holds it all
                guard read.due(f.entry.id, wanted: wanted) else { continue }
                let packed: Data
                do { packed = try await DrimeAPI.shared.data(f.entry.hash) } catch DrimeError.http(404, _) { continue }
                try Task.checkCancellation()
                guard asked == scope else { return }
                let name = f.entry.name
                guard var file = try? await Task.detached(priority: .utility, operation: { try AnalysisFile.decode(packed, name: name).usable }).value else {
                    read.done(f.entry.id, shas: [String]()); continue
                }
                loaded += 1
                if file.hasPeople { UserDefaults.standard.set(true, forKey: copyKey) }
                read.done(f.entry.id, shas: Set(file.items.keys).union(file.faces.map { Array($0.keys) } ?? []).union(file.clip.map { Array($0.keys) } ?? []))
                if f.device == nil || file.base == true { over.insert(device) }
                // Every list of people is whole: the newest one of a device counts, also for its older parts, whose faces
                // may belong to people the newest part itself has no face of.
                if let newest = lists[device] { file.people = newest } else { lists[device] = file.people }
                let take = file
                n += await Task.detached(priority: .utility) { adopt(take, bySHA: bySHA, library: library, people: people) }.value
            }
            keep(read, readFile)
            UserDefaults.standard.set(Date(), forKey: "analysis.imported")
            Log.note("analysis import: \(n) adopted, \(loaded) of \(there.count) files read")
            if n > 0 { VisionIndexer.shared.refreshCounts() }
        } catch {
            Log.note("analysis import failed: \(error.localizedDescription)")
        }
    }

    // MARK: What was sent and read

    private static var scope: String { "\(DrimeAccountStore.account?.id ?? 0)/\(DrimeAPI.shared.home)" }
    private static let sentFile = "analysis-sent.json", readFile = "analysis-read.json"
    private static func url(_ name: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Drime", isDirectory: true).appendingPathComponent(name)
    }
    private static func kept<T: Decodable>(_ name: String, _ type: T.Type) -> T? {
        (try? Data(contentsOf: url(name))).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
    private static func keep(_ v: some Encodable, _ name: String) {
        guard let d = try? JSONEncoder().encode(v) else { return }
        try? FileManager.default.createDirectory(at: url(name).deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: url(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    /// Read everything again: more may be taken over than before
    static func readAgain() {
        try? FileManager.default.removeItem(at: url(readFile))
        UserDefaults.standard.removeObject(forKey: "analysis.imported")
    }

    /// Everything about the analysis in the app's folder: parts, and the newest copy of the file of earlier versions
    private static func files(in folder: DrimeEntry) async throws -> [(entry: DrimeEntry, device: String?, part: Int)] {
        let all = try await DrimeAPI.shared.children(of: folder).filter { !$0.isFolder }
        let stem = (AnalysisFile.fileName as NSString).deletingPathExtension
        let parts = all.compactMap { e in AnalysisParts.parse(e.name).map { (entry: e, device: Optional($0.device), part: $0.part) } }
        return parts + all.filter { $0.name.hasPrefix(stem) }.sorted { $0.id > $1.id }.prefix(1).map { (entry: $0, device: nil, part: 0) }
    }

    /// Takes over analysis, faces and people for the items this iPhone has (matched by content hash).
    /// `people`: the owner keeps them in Drime (`FaceConsent`); else nothing about faces is taken over.
    nonisolated static func adopt(_ file: File, bySHA: [String: [String]], library: Set<String>, people: Bool) -> Int {
        var take: [(id: String, sha: String, analysis: ContentAnalysis)] = []
        for (sha, a) in file.items where a.version >= VisionAnalyzer.version {
            for id in bySHA[sha] ?? [] { take.append((id, sha, people ? a : a.withoutFaces)) }
        }
        let n = VisionStore.shared.merge(take)
        let faces = FaceStore.shared
        // people start from nothing with Apple's grouping: names and faces of the older one are not taken over
        var file = file
        if FaceStore.usesApple || !people { file.faces = nil; file.people = nil }
        // faces from an older alignment are not taken over, nor the unnamed people only they made up
        let remoteFaces = (file.faceAlignment ?? 1) >= AnalysisFile.faceAlignment ? (file.faces ?? [:]) : [:]
        let remoteUsed = Set(remoteFaces.values.flatMap { $0.compactMap(\.p) })
        for p in file.people ?? [] where !faces.isMergedAway(p.id) {      // the copy may be older than the merge
            if let mine = faces.person(p.id) {
                var named = mine
                if !faces.isUnnamed(p.id) { named.adoptName(of: p) }
                if named != mine { faces.save(named) }
            } else if !p.name.isEmpty || remoteUsed.contains(p.id) {
                faces.save(p)
            }
        }
        var adopted = 0
        for (sha, list) in remoteFaces {
            for id in bySHA[sha] ?? [] {
                let records = list.enumerated().map { i, f in
                    FaceRecord(id: "\(id)#\(i)", asset: id, face: f.face,
                               person: f.p.flatMap { !faces.isMergedAway($0) && faces.person($0) != nil ? $0 : nil },
                               manual: f.m ?? false, rejected: f.r ?? [])
                }
                if faces.adopt(asset: id, records) { adopted += 1 }
            }
        }
        if adopted > 0, !FaceStore.usesApple { PeopleClusterer.run(library: library) }
        var vectors = 0
        for (sha, b64) in file.clip ?? [:] {
            guard let d = Data(base64Encoded: b64) else { continue }
            for id in bySHA[sha] ?? [] where !VisionStore.shared.hasCLIP(id) { VisionStore.shared.putCLIP(id, d); vectors += 1 }
        }
        return n + adopted + vectors
    }

    /// The copy in Drime holds something about people, as far as this iPhone knows.
    private nonisolated static let copyKey = "people.copyInDrime"
    static var hasPeopleCopy: Bool { UserDefaults.standard.bool(forKey: copyKey) }

    /// Takes faces, people and their names out of everything in Drime, also what other devices and earlier versions wrote: those files are
    /// deleted for good, also in Drime's trash. Labels, text and picture vectors stay. Throws when Drime did not do all of it.
    static func erasePeople() async throws {
        exportTask?.cancel()
        guard !exporting else { throw CancellationError() }     // tried again
        exporting = true
        defer { exporting = false }
        let api = DrimeAPI.shared
        guard let folder = try await api.appFolder(create: false, workspace: api.home) else { UserDefaults.standard.set(false, forKey: copyKey); return }
        let stem = (AnalysisFile.fileName as NSString).deletingPathExtension
        var gone = Set<Int64>(), first = true
        let old = try await api.children(of: folder).filter { !$0.isFolder && ($0.name.hasPrefix(stem) || AnalysisParts.parse($0.name) != nil) }.sorted { $0.id > $1.id }
        for e in old {
            let earlier = AnalysisParts.parse(e.name) == nil
            // of earlier versions only the newest counts, the others go
            guard !earlier || first else { try await api.trash([e.id]); gone.insert(e.id); continue }
            if earlier { first = false }
            let packed = try await api.data(e.hash), name = e.name
            let clean = try await Task.detached(priority: .utility) { () -> Data? in
                guard let f = try? AnalysisFile.decode(packed, name: name) else { return Data() }      // a broken one holds nothing to keep
                guard f.hasPeople || f.items.values.contains(where: { $0 != $0.withoutFaces }) else { return nil }
                return try earlier ? AnalysisFile.encode(f.withoutPeople) : AnalysisFile.encodePart(f.withoutPeople)
            }.value
            guard let clean else { continue }       // says nothing about people
            if !clean.isEmpty {
                let to = AnalysisParts.parse(name).map { AnalysisParts.name($0.device, $0.part) } ?? AnalysisFile.fileName
                try await AnalysisFile.upload(clean, as: to, to: folder, replacing: [], proven: true)
            }
            try await api.trash([e.id]); gone.insert(e.id)
        }
        let trashed = try await api.trashedMedia(all: true).filter {
            !$0.isFolder && $0.id > 0 && ($0.name.hasPrefix(stem) && $0.name.hasSuffix(".lzfse") || AnalysisParts.parse($0.name) != nil)
                && (gone.contains($0.id) || $0.parentId == folder.id)
        }
        try await api.eraseTrashed(trashed.map(\.id))
        UserDefaults.standard.set(false, forKey: copyKey)
    }

    /// Uploads what this iPhone has found since the last time, as a part of its own (`AnalysisParts`). Other devices' files are never written.
    @discardableResult
    static func export() async -> Bool {
        guard DrimeAPI.shared.token != nil, !exporting, let device = Devices.shared.id else { return false }
        // the first part of a large library is tens of megabytes
        let net = Connectivity.shared
        guard !net.checked || (!net.serverOffline && (!BackupEngine.shared.wifiOnly || net.previewNetworkOK)) else { return false }
        if FaceConsent.shared.erasing {     // first what was asked for before
            await FaceConsent.shared.finishErasing()
            if FaceConsent.shared.erasing || exporting { return false }
        }
        exporting = true
        defer { exporting = false }
        // Hashes learned after the analysis (backed up since) are filled in first.
        var shaOf: [String: String] = [:]
        for it in PhotoIndex.shared.items.values {
            guard let s = VisionIndexer.sha(it) else { continue }
            shaOf[it.asset.id] = s
            if VisionStore.shared.analysis(it.asset.id) != nil { VisionStore.shared.setSHA(it.asset.id, s) }
        }
        let mine = VisionStore.shared.exportable()
        guard !mine.isEmpty else { return false }
        let ids = shaOf, withPeople = FaceConsent.keepsCopy, asked = scope
        do {
            let api = DrimeAPI.shared
            guard let folder = try await api.appFolder(workspace: api.home) else { throw DrimeError.invalidResponse }
            let own = try await files(in: folder).filter { $0.device == device }
            let before = kept(sentFile, AnalysisParts.Sent.self), there = Set(own.map(\.entry.id))
            let full = AnalysisParts.full(before, device: device, scope: asked, there: there)
            let known = full ? [:] : before?.items ?? [:]
            var all = await Task.detached(priority: .utility) { collect(mine, ids: ids, people: withPeople, known: known) }.value
            let people = all.people
            if !full, all.changed.isEmpty, people == nil || people == before?.people { return true }      // nothing new
            all.file.device = device; all.file.base = full
            all.file.part = AnalysisParts.next(before?.scope == asked && before?.device == device ? before : nil, there: own.map(\.part))
            var out = all.file, merged: [DrimeEntry] = []
            if full, !own.isEmpty {
                // Together with what only the parts know (photos that are gone from here, people from before iOS 27). One that can't be loaded now
                // is not an empty one: next time then. One that can't be understood stays where it is.
                var sum: File?
                for f in own.sorted(by: { ($0.part, $0.entry.id) < ($1.part, $1.entry.id) }) {
                    let packed: Data, name = f.entry.name, so = sum
                    do { packed = try await api.data(f.entry.hash) } catch DrimeError.http(404, _) { continue }
                    guard let next = try? await Task.detached(priority: .utility, operation: { () throws -> File in
                        let part = try AnalysisFile.decode(packed, name: name)
                        guard var s = so, part.base != true else { return part }
                        s.add(part)
                        return s
                    }).value else { continue }
                    sum = next
                    if withPeople || !next.hasPeople { merged.append(f.entry) }
                }
                if var s = sum {
                    if !withPeople { s = s.withoutPeople }
                    s.add(out)
                    s.version = out.version; s.device = out.device; s.part = out.part; s.base = true; s.finds = nil; s.clipModel = out.clipModel
                    out = s
                }
            }
            let file = out
            let packed = try await Task.detached(priority: .utility) { try AnalysisFile.encodePart(file) }.value
            guard asked == scope else { return false }      // another account or library meanwhile
            let entry = try await AnalysisFile.upload(packed, as: AnalysisParts.name(device, file.part ?? 1), to: folder, replacing: merged, proven: true)
            var sent = AnalysisParts.Sent(device: device, scope: asked)
            sent.part = file.part ?? 1; sent.count = full ? 1 : (before?.count ?? 0) + 1
            sent.entries = full ? [entry.id] : (before?.entries ?? []) + [entry.id]
            sent.items = known.merging(all.changed) { _, n in n }
            sent.people = people ?? (full ? nil : before?.people)
            keep(sent, sentFile)
            // (nothing to read in what comes from here)
            var read = kept(readFile, AnalysisParts.Read.self).flatMap { $0.scope == asked ? $0 : nil } ?? AnalysisParts.Read(scope: asked)
            read.done(entry.id, shas: file.items.keys)
            keep(read, readFile)
            Log.note("analysis export: \(file.items.count) items, \(packed.count) bytes\(full ? ", everything" : "")")
            UserDefaults.standard.set(Date(), forKey: "analysis.exported")
            if withPeople { UserDefaults.standard.set(true, forKey: copyKey) }
            return true
        } catch {
            Log.note("analysis export failed: \(error.localizedDescription)")
            return false
        }
    }

    private struct Collected: Sendable {
        var file: File
        /// SHA-256 → what to note once it is sent
        var changed: [String: String] = [:]
        /// Digest of the list of people; nil: nothing is said about them
        var people: String?
    }
    /// What this iPhone knows and has not sent (`known`)
    nonisolated private static func collect(_ mine: [String: ContentAnalysis], ids: [String: String], people withPeople: Bool, known: [String: String]) -> Collected {
        let coder = JSONEncoder()
        coder.outputFormatting = .sortedKeys
        func digest(_ d: Data) -> String { SHA256.hash(data: d).prefix(8).map { String(format: "%02x", $0) }.joined() }
        let store = FaceStore.shared
        var assets: [String: [String]] = [:]
        for (id, s) in ids where mine[s] != nil { assets[s, default: []].append(id) }
        var out = Collected(file: File(version: 2, items: [:], faces: withPeople ? [:] : nil, people: nil, clip: [:]))
        out.file.clipModel = AnalysisFile.clipModel
        if withPeople { out.file.faceAlignment = AnalysisFile.faceAlignment }
        for (sha, a) in mine {
            autoreleasepool {
                let copies = (assets[sha] ?? []).sorted()
                let clip = copies.lazy.compactMap { VisionStore.shared.clipData($0) }.first
                var data = (try? coder.encode(a.withoutFaces)) ?? Data()
                if let clip { data.append(clip) }
                var faces: [SyncFace] = [], state = AnalysisParts.State(analysis: digest(data), faces: nil)
                if withPeople {
                    faces = (copies.lazy.map { store.faces(of: $0) }.first { !$0.isEmpty } ?? []).sorted { $0.id < $1.id }.map { SyncFace($0) }
                    var d = (try? coder.encode(faces)) ?? Data()
                    d.append(Data("\(a.faces)/\(a.facePass ?? 0)/\(a.faceEdge ?? 0)".utf8))
                    state.faces = digest(d)
                }
                guard state.isNew(known[sha]) else { return }
                out.changed[sha] = state.sent(before: known[sha])
                out.file.items[sha] = withPeople ? a : a.withoutFaces
                if !faces.isEmpty { out.file.faces?[sha] = faces }
                if let clip { out.file.clip?[sha] = clip.base64EncodedString() }
            }
        }
        if withPeople {
            // names from the contacts that nobody confirmed stay on this iPhone
            let people = store.allPeople().map { $0.forCopy(remote: nil) }.sorted { $0.id < $1.id }
            out.file.people = people
            out.people = digest((try? coder.encode(people)) ?? Data())
        }
        return out
    }
}

extension VisionIndexer {
    /// Why the analysis is not running although photos are left (for the Search & People page).
    var waitReason: String? {
        guard enabled, !running else { return nil }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return String(localized: "Paused in Low Power Mode") }
        if !conditionsOK { return String(localized: "Paused while the iPhone is hot") }
        if waitsForCharger, analyzed < total || facesDue > 0 { return String(localized: "Waiting for power") }
        if analyzed < total, !charging {
            return String(localized: "On battery only recent photos are analysed – the rest continues on the charger")
        }
        return nil
    }
}
