import SwiftUI

/// Einstellungen und Fortschritt des iPhone-Backups (aus dem Konto-Menü in „Sammlungen“).
struct BackupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var engine = BackupEngine.shared

    var body: some View {
        @Bindable var engine = engine
        NavigationStack {
            List {
                StatusSection()
                DrimeSection()
                Section {
                    Toggle(String(localized: "Fotos sichern"), isOn: $engine.enabled)
                    Toggle(String(localized: "Nur im WLAN"), isOn: $engine.wifiOnly)
                    Toggle(String(localized: "Only While Charging"), isOn: $engine.chargingOnly)
                } header: { HeaderWithInfo(title: String(localized: "Backup"), topic: .backup) }
                FreeUpSection()
                OfflineSection()
                AnalysisSection()
                Section {
                    ShareLink(item: PerfLog.url, preview: SharePreview("Leistungsprotokoll")) {
                        Label(String(localized: "Leistungsprotokoll teilen"), systemImage: "waveform.path.ecg")
                    }
                    Button(String(localized: "Protokoll leeren"), role: .destructive) { PerfLog.clear() }
                } header: { HeaderWithInfo(title: String(localized: "Leistung"), topic: .performance) }
                if !engine.problems.isEmpty {
                    Section(String(localized: "Nicht gesichert (\(engine.problems.count))")) {
                        ForEach(engine.problems.prefix(50), id: \.self) { Text($0).font(.footnote) }
                    }
                }
                Section {
                    NavigationLink {
                        HelpPage()
                    } label: {
                        Label(String(localized: "Help"), systemImage: "questionmark.circle")
                    }
                }
                // installierte Version, zum Vergleich mit dem neuesten Release (GitHub-Issue #12)
                Section {} footer: { Text(verbatim: "HomeRoll \(AppInfo.version)").frame(maxWidth: .infinity) }
            }
            .navigationTitle(String(localized: "Backup & Offline"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(String(localized: "Fertig")) { dismiss() } } }
            .onChange(of: engine.enabled) { engine.schedule(); if engine.enabled { engine.start() } }
            .onChange(of: engine.chargingOnly) { if !engine.chargingOnly { engine.runIfDue() } }
            .onChange(of: engine.wifiOnly) { if !engine.wifiOnly { engine.runIfDue() } }
        }
    }

}


/// Vorschauen dauerhaft auf dem iPhone (Mediathek ohne Internet durchblättern).
private struct OfflineSection: View {
    @State private var sync = OfflineSync.shared
    @State private var confirmClear = false
    @State private var confirmLarge = false
    @State private var batch = 25

    var body: some View {
        @Bindable var sync = sync
        Section {
            Toggle(String(localized: "Vorschauen auf dem iPhone speichern"), isOn: $sync.enabled)
            row(String(localized: "Kleine Vorschauen"), sync.thumbs, sync.thumbBytes)
            if sync.enabled {
                Toggle(isOn: $sync.prioritise) {
                    Text("Download While Browsing")
                    Text("Keep loading previews while you scroll or watch a video. This can slow down browsing.")
                }
                if !sync.running && sync.thumbs < sync.total {
                    Button("Retry Missing Previews") { sync.retry() }
                        .disabled(!Connectivity.shared.previewNetworkOK)
                }
            }
            row(String(localized: "Große Vorschauen"), sync.previews, sync.previewBytes)
            Picker(String(localized: "Große Vorschauen höchstens"), selection: $sync.previewLimitGB) {
                Text(String(localized: "Keine")).tag(-1)
                Text("2 GB").tag(2); Text("10 GB").tag(10); Text("30 GB").tag(30); Text(String(localized: "Alle")).tag(0)
            }
            if sync.enabled, sync.previewLimitGB >= 0 {
                let remaining = max(0, sync.total - sync.previews)
                let count = batch == 0 ? remaining : min(batch, remaining)
                if sync.fetchingLarge {
                    Button("Stop Large Previews") { sync.cancelLarge() }
                } else if sync.previewLimitGB > 0 && sync.previewBytes >= sync.previewLimitGB << 30 {
                    Text("Large preview limit reached").foregroundStyle(.secondary)
                } else if remaining > 0 {
                    Picker("Large previews per download", selection: $batch) {
                        Text("25").tag(25)
                        Text("100").tag(100)
                        Text("All missing").tag(0)
                    }
                    Button("Download \(count) Large Previews") { confirmLarge = true }
                        .disabled(!Connectivity.shared.previewNetworkOK)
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
            Text("Large previews are also saved as you open photos. The limit applies to new optional copies. Free Up Space keeps a viewing copy even at the limit.")
                .font(.footnote).foregroundStyle(.secondary)
            Button(String(localized: "Offline-Speicher leeren"), role: .destructive) { confirmClear = true }
        } header: { HeaderWithInfo(title: String(localized: "Ohne Internet"), topic: .previews) }
        .confirmationDialog(String(localized: "Gespeicherte Vorschauen löschen?"), isPresented: $confirmClear, titleVisibility: .visible) {
            Button(String(localized: "Löschen"), role: .destructive) { sync.stop(); OfflineStore.shared.clear(); sync.refreshStats() }
        } message: { Text(String(localized: "Auf dem Server bleibt alles. Die Vorschauen werden danach im WLAN neu geladen.")) }
        .task {
            while !Task.isCancelled { sync.refreshStats(); try? await Task.sleep(for: .seconds(2)) }
        }
    }

    private func row(_ title: String, _ n: Int, _ bytes: Int) -> some View {
        LabeledContent(title) {
            Text(String(localized: "\(n.formatted()) von \(sync.total.formatted()) · \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"))
                .monospacedDigit()
        }
    }
}


/// On-device search: how far the analysis is (it runs on the charger, like Photos).
private struct AnalysisSection: View {
    @State private var confirmRegroup = false
    @State private var confirmRescan = false
    @State private var indexer = VisionIndexer.shared

    var body: some View {
        @Bindable var indexer = indexer
        Section {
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
                // People at a glance (to tell whether faces are found and recognised on this iPhone)
                LabeledContent(String(localized: "Faces")) {
                    let visible = LocalServer.shared.visibleIDs
                    let faces = FaceStore.shared.allFaces().filter { visible.contains($0.asset) }
                    Text(String(localized: "\(faces.count.formatted()) found · \(faces.filter { $0.face.usable }.count.formatted()) recognisable · \(indexer.peopleShown.formatted()) people"))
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
        .task { while !Task.isCancelled { indexer.refreshCounts(); try? await Task.sleep(for: .seconds(3)) } }
    }
}

/// Report only measured account usage. The space endpoint does not identify the subscribed plan.
private struct DrimeSection: View {
    @State private var engine = BackupEngine.shared
    @State private var connected = DrimeAPI.shared.isConnected
    @State private var confirmDisconnect = false
    @State private var usage: String?

    var body: some View {
        Section {
            if connected {
                if let email = DrimeAccountStore.account?.email {
                    Text(verbatim: email).textSelection(.enabled)
                }
                LabeledContent("Cloud storage used", value: usage ?? "Unavailable")
                Button(String(localized: "Disconnect Drime"), role: .destructive) { confirmDisconnect = true }
            } else {
                DrimeConnectForm {
                    connected = true
                    if !engine.enabled { engine.enabled = true }
                    engine.start()
                }
            }
        } header: { HeaderWithInfo(title: "Drime", topic: .drime) }
        .task(id: connected) {
            guard connected else { return }
            usage = nil
            if let u = try? await DrimeAPI.shared.usage(), !Task.isCancelled, u.used >= 0 {
                usage = ByteCountFormatter.string(fromByteCount: u.used, countStyle: .file)
            }
        }
        .confirmationDialog(String(localized: "Disconnect Drime?"), isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button(String(localized: "Disconnect"), role: .destructive) {
                engine.cancel()
                ImmichClient.shared.logout()
                DrimeLayout.shared.reset()
                connected = false
            }
        } message: { Text(String(localized: "Your files stay in Drime. Photos that are only in Drime disappear from this app until you connect again.")) }
    }
}

/// Top of Backup & Offline: each background job with what it is doing right now – running (and how fast), waiting
/// (and for what), paused or up to date – so a slow phase can be told from a stalled one.
private struct StatusSection: View {
    @State private var engine = BackupEngine.shared
    @State private var sync = OfflineSync.shared
    @State private var indexer = VisionIndexer.shared
    @State private var connectivity = Connectivity.shared
    @State private var backupRate = RateMeter()
    @State private var previewRate = RateMeter()
    @State private var analysisRate = RateMeter()
    /// Battery, Low Power Mode and heat are not observable: re-read them every second.
    @State private var tick = 0

    var body: some View {
        let _ = tick
        Section {
            ActivityStatusRow(title: String(localized: "Backup"), state: backupState,
                              progress: engine.phase == .uploading && engine.total > 0 ? (engine.finished, engine.total) : nil)
            if engine.running, !engine.current.isEmpty {
                Text(engine.current).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            if engine.paused {
                Button(String(localized: "Fortsetzen")) { engine.resume() }.disabled(!engine.enabled)
            } else if engine.running {
                Button(String(localized: "Für einen Tag pausieren")) { engine.pause() }
            } else if engine.enabled {
                Button(String(localized: "Jetzt sichern")) { engine.start() }
            }
            if sync.enabled {
                ActivityStatusRow(title: String(localized: "Offline Previews"), state: previewState,
                                  progress: !sync.fetchingLarge && sync.total > 0 ? (sync.thumbs, sync.total) : nil)
            }
            if indexer.enabled {
                ActivityStatusRow(title: String(localized: "On-Device Search"), state: analysisState,
                                  progress: indexer.total > 0 ? (indexer.analyzed, indexer.total) : nil)
            }
        } header: { HeaderWithInfo(title: String(localized: "Status"), topic: .status) }
        .task {
            while !Task.isCancelled {
                backupRate.add(engine.finished)
                previewRate.add(sync.thumbs)
                analysisRate.add(indexer.analyzed + (indexer.faceProgress?.done ?? 0))
                tick &+= 1
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var backupState: ActivityState {
        if !engine.enabled { return .off }
        if !engine.connected { return .waiting(String(localized: "Connect Drime to start")) }
        if engine.paused, let until = engine.pausedUntil {
            return .paused(String(localized: "Until \(until.formatted(date: .omitted, time: .shortened)) tomorrow"))
        }
        if !engine.running, engine.pending == 0, engine.phase == .done { return .done(summary) }
        if case .failed(let message) = engine.phase { return .problem(message) }
        if engine.waitingForPower { return .waiting("Only While Charging is on. Connect power to back up.") }
        if connectivity.serverOffline { return .waiting("No network connection") }
        if engine.wifiOnly, let reason = connectivity.networkWait { return .waiting(reason) }
        switch engine.phase {
        case .scanning:
            return .working(String(localized: "Checking the library against Drime …"))
        case .uploading:
            let left = max(0, engine.total - engine.finished)
            return .working(backupRate.describe(remaining: left) ?? String(localized: "\(left.formatted()) left – measuring speed …"))
        case .failed(let m):
            return .problem(m)
        default:
            let pending = engine.pending ?? 0
            if pending > 0 {
                if engine.failed > 0 { return .problem("\(engine.failed) failed. Tap Back Up Now to retry.") }
                if engine.background > 0 { return .waiting("iOS is handling background uploads") }
                return .waiting("\(pending.formatted()) pending. Tap Back Up Now to retry.")
            }
            return .done(summary)
        }
    }

    private var summary: String {
        var parts: [String] = []
        if engine.uploadedOriginals > 0 { parts.append(String(localized: "\(engine.uploadedOriginals) new originals")) }
        if engine.uploadedCompanions > 0 { parts.append(String(localized: "\(engine.uploadedCompanions) Live Photo videos or edits")) }
        if engine.duplicates > 0 { parts.append(String(localized: "\(engine.duplicates) schon da")) }
        if engine.failed > 0 { parts.append(String(localized: "\(engine.failed) fehlgeschlagen")) }
        if let l = engine.lastRun {
            parts.append(String(localized: "Zuletzt \(l.formatted(.relative(presentation: .named).locale(.autoupdatingCurrent)))"))
        }
        return parts.isEmpty ? String(localized: "Noch nicht gelaufen") : parts.joined(separator: " · ")
    }

    private var previewState: ActivityState {
        if sync.fetchingLarge { return .working(sync.largeProgress ?? "Downloading large previews…") }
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
            return .working(previewRate.describe(remaining: left) ?? String(localized: "\(left.formatted()) left – measuring speed …"))
        }
        if sync.total == 0 { return .done(String(localized: "Nothing to store – every photo is on this iPhone")) }
        return .waiting("\(left.formatted()) small previews left. Tap Retry Missing Previews below.")
    }

    private var analysisState: ActivityState {
        if let p = indexer.faceProgress {
            return .working(String(localized: "Recognising faces: \(p.done.formatted()) of \(p.total.formatted())"))
        }
        let left = max(0, indexer.total - indexer.analyzed)
        if indexer.running {
            return .working(analysisRate.describe(remaining: left) ?? String(localized: "\(left.formatted()) left – measuring speed …"))
        }
        if indexer.regrouping { return .working("Regrouping unnamed people…") }
        if indexer.retryCount > 0 { return .problem("Some items couldn’t be analysed. Use Retry Analysis below.") }
        if left == 0, indexer.facesDue == 0 { return .done(String(localized: "All photos analysed")) }
        if let why = indexer.waitReason { return .waiting(why) }
        return .waiting(String(localized: "\(left.formatted()) left – continues when the app is open or at night on the charger"))
    }
}
