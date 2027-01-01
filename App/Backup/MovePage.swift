import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// The file of `MoveBox`, declared in project.yml
    static let fotosMove = UTType(exportedAs: "dev.saurabhbansal.fotos.move")
}

/// In the old app: write the file, and rest from then on
struct MovePage: View {
    /// Only once there is somewhere to go
    static var offered: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["HR_TEST_MOVE"] == "1" { return true }
        #endif
        #if APPSTORE
        return false
        #else
        return MoveArchive.isOld && (AppInfo.newApp != nil || MoveArchive.otherInstalled)
        #endif
    }
    @Environment(\.openURL) private var openURL
    @Environment(AppModel.self) private var app
    @State private var engine = BackupEngine.shared
    @State private var sizes: MoveArchive.Sizes?
    @State private var previews = true
    @State private var done: Double?
    @State private var work: Task<Void, Never>?
    @State private var file: URL?
    @State private var saved = false
    @State private var problem: String?
    private func size(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

    var body: some View {
        List {
            Section {
                Text("Fotos continues as a new app. iOS keeps the data of two apps apart, so this one hands over everything once: previews, search, people, albums, settings, and what is backed up. Nothing has to be uploaded or analyzed again.")
            }
            #if !APPSTORE
            if !MoveArchive.otherInstalled, let l = AppInfo.newApp, let u = AgentConfig.url(l) {
                Section { Button("Get the New Fotos App") { openURL(u) } } footer: { Text("Install it beside this one. Don’t delete this app yet.") }
            }
            #endif
            Section {
                if let n = engine.pending, n > 0 {
                    NavigationLink { BackupPage() } label: { LabeledContent("Not in Drime Yet", value: n.formatted()) }
                }
                if let sizes, sizes.previews > 0 {
                    Toggle(isOn: $previews) { LabeledContent("Large Previews", value: size(sizes.previews)) }.disabled(done != nil || file != nil)
                }
                if let done {
                    ProgressView(value: done) { Text("Exporting…") }.accessibilityIdentifier("move.progress")
                    Button("Cancel", role: .cancel) { work?.cancel() }
                } else if file != nil {
                    Button("Send to the New App…") { send() }.accessibilityIdentifier("move.save")
                    // iOS doesn't always tell what became of it
                    Button("The New App Has It") { finish() }.accessibilityIdentifier("move.has")
                } else {
                    Button { export() } label: {
                        if let sizes { LabeledContent("Export Everything", value: size(sizes.rest + (previews ? sizes.previews : 0))) } else { Text("Export Everything") }
                    }
                    .accessibilityIdentifier("move.export")
                }
                if let problem { Text(verbatim: problem).foregroundStyle(.red) }
            } footer: {
                Text("Keep this app open meanwhile. The export holds small pictures of your library, hidden photos too, and the names of people, and it isn’t encrypted. Your Drime sign-in and keys of AI services are not in it. Send it nowhere but to the new app.")
            }
            Section {
                Text("Choose Fotos in the list that opens. The new app starts and takes everything over.")
                Text("Sign in to Drime there once more.")
                Text("When everything is there, delete this app.")
            } header: { Text("Then") } footer: {
                Text("Once the new app has the export, this app stops backing up, so the two don’t get in each other’s way. AI services and assistants have to be connected again.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Move to the New App").navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(done != nil || file != nil)
        .navigationBarBackButtonHidden(done != nil || file != nil)
        .toolbar { if file != nil { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { giveUp() } } } }
        .task { sizes = await MoveArchive.sizes(); await engine.refreshPending() }
        .onDisappear { if !saved, work != nil || file != nil { giveUp() } }
    }

    private func export() {
        problem = nil; done = 0
        MoveArchive.rest(true); ScreenAwake.set(.move, true)
        let time = BackgroundTime.begin("move")
        work = Task {
            do {
                file = try await MoveArchive.export(previews: previews) {
                    let gate = MoveProgressGate.export
                    return { p in if gate.shouldSend(p) { Task { @MainActor in if done != nil { done = p } } } }
                }()
                send()
            } catch {
                if !(error is CancellationError) { problem = error.localizedDescription }
                MoveArchive.rest(false)
            }
            done = nil; work = nil
            ScreenAwake.set(.move, false); time.end()
        }
    }
    /// The share sheet has the new app in it, and Files for somebody who wants to keep the export or choose it there
    private func send() {
        guard let file, var top = AppWindow.key?.rootViewController else { return }
        while let next = top.presentedViewController { top = next }
        let vc = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        vc.excludedActivityTypes = [.copyToPasteboard, .mail, .message, .print, .addToReadingList]
        vc.popoverPresentationController?.sourceView = top.view
        vc.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
        vc.popoverPresentationController?.permittedArrowDirections = []
        vc.completionWithItemsHandler = { _, completed, _, error in
            if completed, error == nil { finish() }
        }
        top.present(vc, animated: true)
    }
    /// The file stays until the next start: the other app may still be copying it.
    private func finish() {
        guard !saved else { return }
        saved = true; file = nil
        MoveArchive.handOver(); app.movedAway = true
    }
    private func giveUp() {
        work?.cancel(); file = nil
        MoveArchive.discard(); MoveArchive.rest(false)
    }
}

private final class MoveProgressGate: @unchecked Sendable {
    static var export: MoveProgressGate { MoveProgressGate() }
    private let lock = NSLock()
    private var lastTime: TimeInterval = 0
    private var lastValue: Double = -1
    func shouldSend(_ p: Double) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        return lock.withLock {
            guard p >= 1 || now - lastTime >= 0.1 || p - lastValue >= 0.01 else { return false }
            lastTime = now; lastValue = p
            return true
        }
    }
}

/// All the old app shows after that
struct MovedPage: View {
    let stay: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var asked = false

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "arrow.right.circle").font(.system(size: 52)).foregroundStyle(.tint)
            Text("Fotos Has Moved").font(.title2.bold()).accessibilityIdentifier("moved.title")
            Text("Go on in the new Fotos app. This app no longer backs up. Delete it once everything is in the new one.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            if MoveArchive.otherInstalled, let u = URL(string: "\(MoveArchive.newID)://") {
                Button { openURL(u) } label: { Text("Open the New App").font(.headline).frame(maxWidth: .infinity, minHeight: 50) }.buttonStyle(.glassProminent)
            }
            Button("Use This App Again") { asked = true }.accessibilityIdentifier("moved.stay")
                .confirmationDialog("Use This App Again?", isPresented: $asked, titleVisibility: .visible) {
                    Button("Use This App Again") { stay() }
                    Button("Cancel", role: .cancel) {}
                } message: { Text("Only if you don’t use the new one. Both would back up the same photos.") }
        }
        .padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// In the new app, before it knows anything: choose the file
struct MoveImport: View {
    /// Everything is read: the app has to start once more
    let ready: () -> Void
    /// Sent by the other app: begins at once
    var sent: URL? = nil
    @State private var choosing = false
    @State private var done: Double?
    @State private var work: Task<Void, Never>?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let done {
                ProgressView(value: done) { Text("Importing…") }
                Button("Cancel") { work?.cancel() }.font(.subheadline)
            } else {
                Button("Import from the Other Fotos App…") { choosing = true }.font(.headline).accessibilityIdentifier("move.import")
                Text("If you used Fotos before under its old app: tap your picture there, choose Move to the New App, and send everything to this app. If you saved the export in Files instead, choose it here.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let problem { Text(verbatim: problem).font(.footnote).foregroundStyle(.red) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16).background(Color.card, in: .rect(cornerRadius: 20))
        .task { if let sent, work == nil { take(sent) } }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.fotosMove, .data]) { r in
            switch r {
            case .success(let u): take(u)
            case .failure(let e): problem = e.localizedDescription
            }
        }
    }
    private func take(_ u: URL) {
        problem = nil; done = 0
        ScreenAwake.set(.move, true)
        let time = BackgroundTime.begin("move")
        let gate = MoveProgressGate.export
        work = Task {
            do { try await MoveArchive.take(u) { p in if gate.shouldSend(p) { Task { @MainActor in if done != nil { done = p } } } }; ready() } catch {
                if !(error is CancellationError) { problem = error.localizedDescription }
            }
            done = nil; work = nil
            ScreenAwake.set(.move, false); time.end()
        }
    }
}

/// It counts with the next start only
struct MoveReady: View {
    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "checkmark.circle").font(.system(size: 52)).foregroundStyle(.tint)
            Text("Everything Is Ready").font(.title2.bold())
            Text("Close Fotos in the App Switcher and open it again. It then goes on where the other app was.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine).accessibilityIdentifier("consent.again")
        .interactiveDismissDisabled()
    }
}

/// The other app has just sent its export: nothing else is shown until it is in, or the owner goes on without it
struct MoveIncoming: View {
    let file: URL
    let cancel: () -> Void
    @State private var ready = MoveArchive.ready
    var body: some View {
        if ready { MoveReady() }
        else {
            VStack(spacing: 18) {
                Image(systemName: "arrow.down.circle").font(.system(size: 52)).foregroundStyle(.tint)
                Text("Moving Everything Here").font(.title2.bold()).accessibilityIdentifier("incoming.title")
                Text("Keep Fotos open until this is done.").foregroundStyle(.secondary)
                MoveImport(ready: { ready = true }, sent: file)
                Button("Not Now") { MoveArchive.discardIncoming(file); cancel() }
            }
            .multilineTextAlignment(.center).padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The same later, for somebody who went past the first page
struct MoveImportPage: View {
    @State private var ready = MoveArchive.ready
    var body: some View {
        if ready { MoveReady().navigationBarBackButtonHidden() }
        else { ScrollView { MoveImport { ready = true }.padding(16) }.navigationTitle("Import").navigationBarTitleDisplayMode(.inline) }
    }
}

/// The first page after it: sign in, and the file can go
struct MoveArrivedPage: View {
    @Environment(\.dismiss) private var dismiss
    @State private var connected = DrimeAPI.shared.isConnected
    @State private var file = MoveArchive.file != nil
    @State private var problem: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "checkmark.circle").font(.system(size: 52)).foregroundStyle(.tint).padding(.top, 40)
                Text("Everything Is Here").font(.title2.bold()).accessibilityIdentifier("arrived.title")
                Text("Your previews, search, people, albums, and settings came along, and what is backed up is known. Sign in to Drime to go on.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
                if connected { Label("Connected to Drime", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                else { DrimeConnectForm { connected = true } }
                if file {
                    Button("Delete the Export", role: .destructive) {
                        do { try MoveArchive.deleteFile(); file = false } catch { problem = "It could not be deleted here. Delete it in the Files app." }
                    }
                    Text("It holds small pictures of your library and is no longer needed.").font(.footnote).foregroundStyle(.secondary)
                }
                if let problem { Text(verbatim: problem).font(.footnote).foregroundStyle(.secondary) }
                Text("When everything looks right, delete the old Fotos app.").font(.footnote).foregroundStyle(.secondary)
                Button(connected ? "Done" : "Not Now") { dismiss() }.accessibilityIdentifier("arrived.done")
            }
            .multilineTextAlignment(.center).padding(28)
        }
        .interactiveDismissDisabled()
        .presentationDetents([.large])
        .onDisappear { MoveArchive.arrived = false }
    }
}
