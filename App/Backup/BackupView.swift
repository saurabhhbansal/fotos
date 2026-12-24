import SwiftUI

/// Backup & Offline (account menu in Collections), laid out like iCloud Photos in Settings: how it stands on top, the
/// few switches that matter with a line of explanation each, everything else one level down.
/// Tasks and dialogs hang on the list, a page or a button, never on a `Section`: in a `List` those run once per row.
struct BackupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var engine = BackupEngine.shared
    @State private var optimize = OptimizeStorage.shared
    @State private var sync = OfflineSync.shared
    @State private var indexer = VisionIndexer.shared
    @State private var drime = DrimeConnection.shared
    @State private var askBackup = false
    private var connected: Bool { drime.connected }

    var body: some View {
        NavigationStack {
            List {
                BackupHeader(connected: connected)
                if !connected { connect }
                backup
                storage
                offline
                details
            }
            .navigationTitle(String(localized: "Backup & Offline"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(String(localized: "Fertig")) { dismiss() } } }
        }
        .onAppear { drime.refresh(); ShareInboxSender.shared.count() }
        .task { await engine.refreshPending(); sync.refreshStats(); indexer.refreshCounts() }
        .sheet(isPresented: $askBackup) { BackupConsentView() }
        .onChange(of: engine.enabled) { engine.schedule(); if engine.enabled { engine.start() } }
        .onChange(of: engine.chargingOnly) { if !engine.chargingOnly { engine.runIfDue() } }
        .onChange(of: engine.wifiOnly) { if !engine.wifiOnly { engine.runIfDue() } }
    }

    private var connect: some View {
        let again = drime.needsReconnect
        return Section {
            DrimeConnectForm {
                // signing in again keeps the switch as it was; "Not now" before: ask, never upload unasked
                if !again, !engine.enabled { askBackup = true } else if engine.enabled { engine.start() } else { engine.browse() }
            }
        } header: { HeaderWithInfo(title: "Drime", topic: .drime) }
    }

    private var backup: some View {
        @Bindable var engine = engine
        return Section {
            Toggle(String(localized: "Fotos sichern"), isOn: $engine.enabled)
                .accessibilityIdentifier("backup.enabled")
            if engine.enabled {
                Toggle(String(localized: "Nur im WLAN"), isOn: $engine.wifiOnly)
                Toggle(String(localized: "Only While Charging"), isOn: $engine.chargingOnly)
            }
        } footer: {
            Text("New photos and videos go to your Drime in full quality, also in the background. Nothing is removed from this iPhone.")
        }
    }

    private var storage: some View {
        @Bindable var optimize = optimize
        return Section {
            Toggle("Optimize iPhone Storage", isOn: $optimize.auto)
                .accessibilityIdentifier("optimize.auto")
            if optimize.auto, !optimize.ready.isEmpty {
                NavigationLink { OptimizeReviewPage() } label: {
                    LabeledContent("Review \(optimize.ready.count) Verified Items",
                                   value: ByteCountFormatter.string(fromByteCount: optimize.readyBytes, countStyle: .file))
                }
                .accessibilityIdentifier("optimize.review")
            }
            NavigationLink(String(localized: "Free Up Space")) { FreeUpPage() }
        } footer: {
            Text("Older originals are kept in Drime, compressed copies on this iPhone. You are asked before anything is removed.")
        }
    }

    private var offline: some View {
        @Bindable var sync = sync
        return Section {
            Toggle(String(localized: "Vorschauen auf dem iPhone speichern"), isOn: $sync.enabled)
            NavigationLink { OfflinePage() } label: {
                LabeledContent(String(localized: "Offline Previews"),
                               value: ByteCountFormatter.string(fromByteCount: Int64(sync.thumbBytes + sync.previewBytes), countStyle: .file))
            }
        } footer: {
            Text("Small previews of photos that are only in Drime, so the library opens without a connection.")
        }
    }

    private var details: some View {
        Section {
            if connected || drime.needsReconnect { NavigationLink("Account") { DrimePage() } }
            NavigationLink { SearchAnalysisPage() } label: {
                LabeledContent(String(localized: "On-Device Search"), value: searchState)
            }
            NavigationLink { BackgroundPage() } label: {
                LabeledContent("Background Activity", value: LongWork.shared.enabled ? String(localized: "On") : String(localized: "Off"))
            }
            .accessibilityIdentifier("backup.background")
            ShareLink(item: PerfLog.url, preview: SharePreview("Performance Log")) { Text("Share Performance Log") }
                .accessibilityIdentifier("backup.log")
        } footer: {
            // installierte Version, zum Vergleich mit dem neuesten Release (GitHub-Issue #12)
            Text(verbatim: "Fotos \(AppInfo.version)").frame(maxWidth: .infinity).padding(.top, 8)
        }
    }

    private var searchState: String {
        guard indexer.enabled else { return String(localized: "Off") }
        guard indexer.total > 0 else { return "" }
        return indexer.analyzed >= indexer.total ? String(localized: "Up to Date")
            : String(localized: "\(indexer.analyzed.formatted()) of \(indexer.total.formatted())")
    }
}

/// Previews kept on the iPhone for what is only in Drime (browsing without a connection).
private struct OfflinePage: View {
    @State private var sync = OfflineSync.shared
    @State private var connectivity = Connectivity.shared
    @State private var confirmClear = false
    @State private var confirmLarge = false
    @State private var batch = 25
    @State private var rate = RateMeter()

    var body: some View {
        List {
            small
            large
            Section {
                Button(String(localized: "Offline-Speicher leeren"), role: .destructive) { confirmClear = true }
                    .confirmationDialog(String(localized: "Gespeicherte Vorschauen löschen?"), isPresented: $confirmClear, titleVisibility: .visible) {
                        Button(String(localized: "Löschen"), role: .destructive) { sync.stop(); OfflineStore.shared.clear(); sync.refreshStats() }
                    } message: { Text(String(localized: "Auf dem Server bleibt alles. Die Vorschauen werden danach im WLAN neu geladen.")) }
            }
        }
        .navigationTitle(String(localized: "Offline Previews"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            while !Task.isCancelled {
                sync.refreshStats(); rate.add(sync.thumbs)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private var small: some View {
        @Bindable var sync = sync
        return Section {
            if sync.enabled {
                ActivityStatusRow(title: String(localized: "Kleine Vorschauen"), state: state,
                                  progress: sync.thumbs < sync.total ? (sync.thumbs, sync.total) : nil)
            }
            LabeledContent("Space Used", value: size(sync.thumbBytes))
            if sync.enabled {
                Toggle(isOn: $sync.prioritise) {
                    Text("Download While Browsing")
                    Text("Keep loading previews while you scroll or watch a video. This can slow down browsing.")
                }
                if !sync.running && sync.thumbs < sync.total {
                    Button("Retry Missing Previews") { sync.retry() }
                        .disabled(!connectivity.previewNetworkOK)
                }
            }
        } header: { HeaderWithInfo(title: String(localized: "Kleine Vorschauen"), topic: .previews) }
    }

    private var large: some View {
        @Bindable var sync = sync
        return Section {
            LabeledContent("Space Used", value: size(sync.previewBytes))
            Toggle("Keep Large Previews Offline", isOn: $sync.keepLarge)
            if sync.keepLarge {
                if sync.enabled { download }
            } else {
                Picker(String(localized: "Große Vorschauen höchstens"), selection: $sync.previewLimitGB) {
                    Text(String(localized: "Keine")).tag(-1)
                    Text("2 GB").tag(2); Text("10 GB").tag(10); Text("30 GB").tag(30); Text(String(localized: "Alle")).tag(0)
                }
            }
        } header: { Text(String(localized: "Große Vorschauen")) } footer: {
            Text(sync.keepLarge
                 ? "Every large preview stays on this iPhone, so photos that are only in Drime open full screen without a connection."
                 : "Saved when you open a photo that is only in Drime, so it opens at once the next time. The ones not seen for longest make room. Photos on this iPhone need none.")
        }
    }

    @ViewBuilder private var download: some View {
        let remaining = max(0, sync.total - sync.previews)
        let count = batch == 0 ? remaining : min(batch, remaining)
        if sync.fetchingLarge {
            Button("Stop Large Previews") { sync.cancelLarge() }
        } else if remaining > 0 {
            Picker("Large previews per download", selection: $batch) {
                Text("25").tag(25)
                Text("100").tag(100)
                Text("All missing").tag(0)
            }
            Button("Download \(count) Large Previews") { confirmLarge = true }
                .disabled(!connectivity.previewNetworkOK)
                .confirmationDialog("Download up to \(count) large previews?", isPresented: $confirmLarge, titleVisibility: .visible) {
                    Button("Download") { sync.downloadLarge(limit: count) }
                } message: {
                    Text("This may fetch full originals over Wi-Fi, newest first. Keep the app open. You can stop at any time. Saved previews are kept.")
                }
        }
        if let progress = sync.largeProgress {
            Text(progress).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }

    private var state: ActivityState {
        let left = max(0, sync.total - sync.thumbs)
        if sync.lowSpace { return .paused(String(localized: "iPhone storage almost full – keeps 10 GB free")) }
        if left == 0, sync.total > 0, !sync.preparing { return .done(String(localized: "All small previews are on this iPhone")) }
        if sync.total == 0, !sync.preparing, sync.timeline?.restoring == false, sync.timeline?.loading == false {
            return .done("No cloud-only previews needed")
        }
        if let reason = connectivity.networkWait { return .waiting(reason) }
        if !sync.running, sync.failedCount > 0 {
            if sync.failedVideos == sync.failedCount {
                return .problem("Couldn’t create \(sync.failedVideos) video thumbnails. Tap Retry Missing Previews below.")
            }
            return .problem("\(left.formatted()) small previews missing. Tap Retry Missing Previews below.")
        }
        if sync.running {
            if sync.preparing { return .working(String(localized: "Finding what is missing …")) }
            if sync.yielding { return .waiting(String(localized: "Held back while you scroll or watch – goes on right after")) }
            return .working(rate.describe(remaining: left) ?? String(localized: "\(left.formatted()) left – measuring speed …"))
        }
        if sync.total == 0 { return .done(String(localized: "Nothing to store – every photo is on this iPhone")) }
        return .waiting("\(left.formatted()) small previews left. Tap Retry Missing Previews below.")
    }
}

/// On-device search: how far the analysis is (it runs on the charger, like Photos).
private struct SearchAnalysisPage: View {
    @State private var rate = RateMeter()
    /// People at a glance (to tell whether faces are found and recognised on this iPhone); counted now and then,
    /// not with every redraw
    @State private var faces = (found: 0, usable: 0, once: 0)
    @State private var confirmStartOver = false
    @State private var confirmRegroup = false
    @State private var confirmRescan = false
    @State private var indexer = VisionIndexer.shared

    var body: some View {
        List { section }
            .navigationTitle(String(localized: "On-Device Search"))
            .navigationBarTitleDisplayMode(.inline)
            .task {
                while !Task.isCancelled {
                    indexer.refreshCounts()
                    rate.add(indexer.analyzed + (indexer.faceProgress?.done ?? 0))
                    let visible = LocalServer.shared.visibleIDs
                    let all = FaceStore.shared.allFaces().filter { visible.contains($0.asset) }
                    let once = FaceStore.usesApple ? FaceStore.shared.photoCounts(visible: visible).values.filter { $0 == 1 }.count : 0
                    faces = (all.count, all.filter { $0.face.usable }.count, once)
                    try? await Task.sleep(for: .seconds(3))
                }
            }
    }

    /// iOS 27: Apple's face grouping, as it comes
    @ViewBuilder private var applePeople: some View {
        LabeledContent("Faces") { Text("\(faces.found.formatted()) found").monospacedDigit() }
        LabeledContent("People") {
            Text("\(indexer.peopleShown.formatted()), \(faces.once.formatted()) of them in one photo").monospacedDigit()
        }
        if indexer.grouping { LabeledContent("Grouping Faces") { ProgressView() } }
        if let problem = indexer.peopleProblem { Text(problem).font(.footnote).foregroundStyle(.secondary) }
        if indexer.facesDue > 0 {
            Button("Group Faces Now") { indexer.findPeopleNow() }.disabled(indexer.running || indexer.regrouping)
        }
        Button("Start People Over…") { confirmStartOver = true }
            .disabled(indexer.running || indexer.regrouping)
            .confirmationDialog("Start people over?", isPresented: $confirmStartOver, titleVisibility: .visible) {
                Button("Start Over", role: .destructive) { Task { await indexer.startPeopleOver() } }
            } message: {
                Text("All faces are found and grouped again by iOS. Names, merged people and corrections are removed. Your photos stay as they are.")
            }
    }

    @ViewBuilder private var ownPeople: some View {
        LabeledContent(String(localized: "Faces")) {
            Text(String(localized: "\(faces.found.formatted()) found · \(faces.usable.formatted()) recognisable · \(indexer.peopleShown.formatted()) people"))
                .monospacedDigit()
        }
        if indexer.rescanning {
            Button("Stop Rescan") { indexer.stopRescan() }
        } else {
            Button("Rescan Faces and Regroup…") { confirmRescan = true }
                .disabled(indexer.running || indexer.regrouping)
                .confirmationDialog("Rescan faces with Apple Vision?", isPresented: $confirmRescan, titleVisibility: .visible) {
                    Button("Rescan and Regroup") { indexer.rescanPeople() }
                } message: {
                    Text("Keep the app open. This uses photos on your iPhone and downloaded large previews to refresh existing detections. Unnamed groups can change. Names and manual choices are kept. Results sync to Drime like other analysis.")
                }
        }
        if let note = indexer.rescanNote { Text(note).font(.footnote).foregroundStyle(.secondary) }
        Button(indexer.regrouping && !indexer.rescanning ? "Regrouping…" : "Regroup Unnamed People") { confirmRegroup = true }
            .disabled(indexer.running || indexer.regrouping)
            .confirmationDialog("Regroup unnamed people?", isPresented: $confirmRegroup, titleVisibility: .visible) {
                Button("Regroup") { Task { await indexer.regroupPeople() } }
            } message: {
                Text("Automatic groups may split or combine. Names, favorites, hidden people, key photos and manual choices are kept. This uses existing face data on your iPhone.")
            }
    }

    private var section: some View {
        @Bindable var indexer = indexer
        return Section {
            if indexer.enabled {
                ActivityStatusRow(title: String(localized: "On-Device Search"), state: state,
                                  progress: indexer.analyzed < indexer.total ? (indexer.analyzed, indexer.total) : nil)
            }
            Toggle(String(localized: "Analyse Photos on iPhone"), isOn: $indexer.enabled)
            if indexer.enabled {
                LabeledContent(String(localized: "Analysed")) {
                    HStack(spacing: 6) {
                        if indexer.running {
                            LoadingIndicator(value: Double(indexer.analyzed), total: Double(indexer.total), diameter: 22)
                        }
                        Text(String(localized: "\(indexer.analyzed.formatted()) of \(indexer.total.formatted())")).monospacedDigit()
                    }
                }
                // what the total is made of: the whole library = this iPhone + what only Drime has
                LabeledContent(String(localized: "On This iPhone")) {
                    Text(String(localized: "\(indexer.localAnalyzed.formatted()) of \(indexer.localTotal.formatted())")).monospacedDigit()
                }
                if FaceStore.usesApple { applePeople } else { ownPeople }
                if indexer.retryCount > 0 && !indexer.running {
                    Button("Retry Analysis (\(indexer.retryCount))") { indexer.retryFailed() }
                }
                // faces found before that are being recognised again (faces-only pass, also on battery)
                if let p = indexer.faceProgress {
                    LabeledContent(String(localized: "Recognising Faces")) {
                        HStack(spacing: 6) {
                            LoadingIndicator(value: Double(p.done), total: Double(p.total), diameter: 22)
                            Text(String(localized: "\(p.done.formatted()) of \(p.total.formatted())")).monospacedDigit()
                        }
                    }
                } else if indexer.facesDue > 0 {
                    LabeledContent(String(localized: "Faces Waiting")) {
                        Text(String(localized: "\(indexer.facesDue.formatted()) photos")).monospacedDigit()
                    }
                }
                LabeledContent(String(localized: "Only in Drime")) {
                    Text(String(localized: "\((indexer.analyzed - indexer.localAnalyzed).formatted()) of \((indexer.total - indexer.localTotal).formatted())"))
                        .monospacedDigit()
                }
            }
        } header: { HeaderWithInfo(title: String(localized: "On-Device Search"), topic: .analysis) }
    }

    private var state: ActivityState {
        if let p = indexer.faceProgress {
            return .working(String(localized: "Recognising faces: \(p.done.formatted()) of \(p.total.formatted())"))
        }
        let left = max(0, indexer.total - indexer.analyzed)
        if indexer.running {
            return .working(rate.describe(remaining: left) ?? String(localized: "\(left.formatted()) left – measuring speed …"))
        }
        if indexer.regrouping { return .working("Regrouping unnamed people…") }
        if indexer.retryCount > 0 { return .problem("Some items couldn’t be analysed. Use Retry Analysis below.") }
        if left == 0, indexer.facesDue == 0 { return .done(String(localized: "All photos analysed")) }
        if let why = indexer.waitReason { return .waiting(why) }
        return .waiting(String(localized: "\(left.formatted()) left – continues when the app is open or at night on the charger"))
    }
}

/// Account and storage.
private struct DrimePage: View {
    var body: some View {
        List {
            DrimeSection()
            DrimeSignInSection()
        }
            .navigationTitle("Account")
            .navigationBarTitleDisplayMode(.inline)
    }
}

/// The account, and the space the library's own files take in Drime (not everything stored there).
private struct DrimeSection: View {
    @State private var engine = BackupEngine.shared
    @State private var inbox = ShareInboxSender.shared
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDisconnect = false
    @State private var index = PhotoIndex.shared

    private var disconnectText: String {
        let text = String(localized: "Your files stay in Drime. Photos that are only in Drime disappear from this app until you connect again.")
        guard DrimeConnection.shared.signedIn else { return text }
        return text + " " + String(localized: "This also ends the sign-in of this app on your other devices.")
    }

    var body: some View {
        Section {
            if let email = DrimeAccountStore.account?.email {
                Text(verbatim: email).textSelection(.enabled)
            }
            DrimeStorageRow()
            LabeledContent("Photos in Drime", value: PhotoStorage.text(index.counts))
            if !index.clips.isEmpty {
                NavigationLink { ClipsPage() } label: { LabeledContent("Live Photo Clips", value: index.clips.count.formatted()) }
            }
            if inbox.waiting > 0 { LabeledContent("Shared Items Waiting", value: inbox.waiting.formatted()) }
            Button(String(localized: "Disconnect Drime"), role: .destructive) { confirmDisconnect = true }
                .confirmationDialog(String(localized: "Disconnect Drime?"), isPresented: $confirmDisconnect, titleVisibility: .visible) {
                    Button(String(localized: "Disconnect"), role: .destructive) {
                        engine.cancel()
                        ImmichClient.shared.logout()
                        DrimeLayout.shared.reset()
                        dismiss()
                        DrimeConnection.shared.refresh()
                    }
                } message: { Text(verbatim: disconnectText) }
        } header: { HeaderWithInfo(title: "Drime", topic: .drime) }
    }
}

/// How much of the Drime storage is used, like iCloud in Settings. An earlier sign-in lacks the permission: once more then.
private struct DrimeStorageRow: View {
    @State private var usage: DrimeAPI.Usage?
    @State private var allowed = DrimeAPI.shared.mayReadUsage
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Group {
            if let u = usage, u.used + u.available > 0 {
                let total = u.used + max(0, u.available)
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("Drime Storage") {
                        Text("\(size(u.used)) of \(size(total)) used").monospacedDigit()
                    }
                    ProgressView(value: min(1, Double(u.used) / Double(total)))
                        .tint(Double(u.used) > Double(total) * 0.9 ? .orange : .accentColor)
                        .accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("drime.storage")
            } else if !allowed {
                Button { Task { await ask() } } label: {
                    HStack { Text("Show Drime Storage"); Spacer(); if busy { LoadingIndicator() } }
                }
                .disabled(busy)
                .accessibilityIdentifier("drime.storage.allow")
            } else {
                LabeledContent("Drime Storage", value: "–")     // a row must be there for the task to run
            }
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
        }
        .task(id: allowed) { if allowed { usage = try? await DrimeAPI.shared.usage() } }
    }

    private func size(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

    /// Signing in again to the same account changes nothing else.
    private func ask() async {
        busy = true; error = nil; defer { busy = false }
        do {
            _ = try await DrimeConnection.shared.signIn()
            allowed = DrimeAPI.shared.mayReadUsage
            if !allowed { error = String(localized: "Drime did not allow the app to see your storage.") }
        } catch DrimeSignIn.Failure.cancelled {
        } catch { self.error = error.localizedDescription }
    }
}

/// For who is connected with an access token: change to "Sign in with Drime". Everything stays as it is.
private struct DrimeSignInSection: View {
    @State private var drime = DrimeConnection.shared
    @State private var busy = false
    @State private var error: String?
    @State private var replaced = false

    var body: some View {
        if replaced {
            Section {
                Label("Connected with Your Drime Account", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Link("Delete the Old Access Token in Drime", destination: DrimeConnectForm.tokenPage)
            } footer: { Text("Photos no longer uses the access token and has removed it from this iPhone. You can delete it in Drime under Settings → Developers.") }
        } else if DrimeOAuth.available, drime.connected, !drime.signedIn {
            Section {
                Button { Task { await change() } } label: {
                    HStack {
                        Text("Sign In with Drime Instead")
                        Spacer()
                        if busy { LoadingIndicator() }
                    }
                }
                .disabled(busy)
                .accessibilityIdentifier("drime.change")
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            } footer: {
                Text("You are connected with an access token. Signing in to the same account replaces it. Your backup, previews and people stay as they are.")
            }
        }
    }

    private func change() async {
        busy = true; error = nil; defer { busy = false }
        do {
            replaced = try await drime.signIn()
            Haptics.success()
        } catch DrimeSignIn.Failure.cancelled {
        } catch {
            Haptics.error()
            self.error = error.localizedDescription
        }
    }
}

/// Top of Backup & Offline: one line that says how the backup stands (and what it waits for), a bar while it runs, and
/// the one button that fits.
private struct BackupHeader: View {
    let connected: Bool
    @State private var engine = BackupEngine.shared
    @State private var issues = BackupIssues.shared
    @State private var connectivity = Connectivity.shared
    @State private var rate = RateMeter()
    /// Battery and Low Power Mode are not observable: read again now and then.
    @State private var tick = 0

    var body: some View {
        let _ = tick
        let now = status
        Section {
            HStack(alignment: .center, spacing: 14) {
                BackupStateIcon(state: now.state)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: now.title).font(.headline)
                        .accessibilityIdentifier("backup.status")
                    if !now.detail.isEmpty {
                        Text(verbatim: now.detail).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if engine.phase == .uploading, engine.total > 0 {
                        ProgressView(value: Double(min(engine.finished, engine.total)), total: Double(engine.total))
                            .animation(.smooth, value: engine.finished)
                            .padding(.top, 6)
                    }
                }
            }
            .padding(.vertical, 6)
            .task {
                while !Task.isCancelled {
                    rate.add(engine.finished)
                    tick &+= 1
                    try? await Task.sleep(for: .seconds(engine.running ? 1 : 3))
                }
            }
            if connected, engine.enabled { action }
            if connected, let n = engine.pending, n > 0, !engine.running {
                NavigationLink { NotBackedUpPage() } label: { LabeledContent("Not Backed Up", value: n.formatted()) }
                    .accessibilityIdentifier("backup.pending")
            }
        }
    }

    @ViewBuilder private var action: some View {
        if engine.paused {
            Button(String(localized: "Fortsetzen")) { engine.resume() }
        } else if engine.running {
            Button(String(localized: "Für einen Tag pausieren")) { engine.pause() }
        } else {
            Button(String(localized: "Jetzt sichern")) { engine.startNow() }
        }
    }

    private struct Status { let state: ActivityState; let title: String; var detail = "" }

    /// What keeps a backup from running now, if anything
    private var obstacle: String? {
        if engine.waitingForPower { return "Waiting for power (Only While Charging is on)" }
        if connectivity.serverOffline { return "No network connection" }
        return engine.wifiOnly ? connectivity.networkWait : nil
    }

    private var status: Status {
        if DrimeConnection.shared.needsReconnect {
            return Status(state: .problem(""), title: "Reconnect Drime", detail: "Drime ended the sign-in. Sign in again below to go on with the backup. Nothing was lost.")
        }
        if !connected { return Status(state: .waiting(""), title: "Connect Drime", detail: "Your photos are not backed up yet.") }
        if !engine.enabled { return Status(state: .off, title: "Backup Is Off", detail: "You still see everything that is in your Drime.") }
        if engine.paused, let until = engine.pausedUntil {
            return Status(state: .paused(""), title: "Backup Paused", detail: "Until \(until.formatted(.dateTime.weekday(.wide).hour().minute()))")
        }
        switch engine.phase {
        case .scanning: return Status(state: .working(""), title: "Checking Your Library")
        case .uploading: return uploading
        default: break
        }
        if case .failed(let why) = engine.phase { return Status(state: .problem(""), title: "Backup Stopped", detail: why) }
        guard let pending = engine.pending else { return Status(state: .waiting(""), title: "Not Backed Up Yet", detail: obstacle ?? "") }
        guard pending > 0 else { return Status(state: .done(""), title: "Library Backed Up", detail: summary) }
        let title = pending == 1 ? "1 Item Not Backed Up" : "\(pending.formatted()) Items Not Backed Up"
        if let obstacle { return Status(state: .waiting(""), title: title, detail: obstacle) }
        let failed = issues.all.count
        if failed > 0 {
            return Status(state: .problem(""), title: title, detail: failed == 1 ? "1 item couldn’t be uploaded." : "\(failed.formatted()) items couldn’t be uploaded.")
        }
        if engine.background > 0 {
            return Status(state: .waiting(""), title: title, detail: "iOS is sending \(engine.background.formatted()) in the background.")
        }
        return Status(state: .waiting(""), title: title, detail: "Waiting for the next backup.")
    }

    private var uploading: Status {
        let left = max(0, engine.total - engine.finished)
        return Status(state: .working(""), title: left == 1 ? "Backing Up 1 Item" : "Backing Up \(left.formatted()) Items",
                      detail: rate.describe(remaining: left) ?? "\(engine.finished.formatted()) of \(engine.total.formatted())")
    }

    private var summary: String {
        guard let l = engine.lastRun else { return String(localized: "Noch nicht gelaufen") }
        let last = String(localized: "Zuletzt \(l.formatted(.relative(presentation: .named).locale(.autoupdatingCurrent)))")
        let new = engine.uploadedOriginals + engine.uploadedCompanions
        return new > 0 ? "\(new.formatted()) uploaded · \(last)" : last
    }
}

/// The state's symbol in its colour (turning while it works).
private struct BackupStateIcon: View {
    let state: ActivityState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 32)).symbolRenderingMode(.hierarchical)
            .foregroundStyle(state.color)
            .symbolEffect(.pulse, options: .repeat(.continuous), isActive: state.isWorking && !reduceMotion)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 44)
            .accessibilityHidden(true)
    }

    private var symbol: String {
        switch state {
        case .working: "arrow.triangle.2.circlepath.icloud.fill"
        case .waiting: "icloud.fill"
        case .paused: "pause.circle.fill"
        case .done: "checkmark.icloud.fill"
        case .problem: "exclamationmark.icloud.fill"
        case .off: "icloud.slash.fill"
        }
    }
}
