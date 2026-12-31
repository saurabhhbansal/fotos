import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// The file of `MoveBox`. Not declared to iOS: nothing but the import asks for it.
    static let fotosMove = UTType(filenameExtension: "fotosmove") ?? .data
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
    @State private var saving = false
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
                    Button("Save to Files…") { saving = true }.accessibilityIdentifier("move.save")
                } else {
                    Button { export() } label: {
                        if let sizes { LabeledContent("Export Everything", value: size(sizes.rest + (previews ? sizes.previews : 0))) } else { Text("Export Everything") }
                    }
                    .accessibilityIdentifier("move.export")
                }
                if let problem { Text(verbatim: problem).foregroundStyle(.red) }
            } footer: {
                Text("Save it in the Files app under “On My \(Devices.kind)”, and keep this app open meanwhile. The export holds small pictures of your library, hidden photos too, and the names of people, and it isn’t encrypted. Your Drime sign-in and keys of AI services are not in it. Delete it when the new app has it.")
            }
            Section {
                Text("Open the new Fotos app and choose “Import from the Other Fotos App”.")
                Text("Pick the export, then sign in to Drime once more.")
                Text("When everything is there, delete the export and this app.")
            } header: { Text("Then") } footer: {
                Text("Once the export is saved, this app stops backing up, so the two don’t get in each other’s way. AI services and assistants have to be connected again.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Move to the New App").navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(done != nil || file != nil)
        .navigationBarBackButtonHidden(done != nil || file != nil)
        .toolbar { if file != nil { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { giveUp() } } } }
        .fileMover(isPresented: $saving, file: file) { r in
            switch r {
            case .success: saved = true; file = nil; MoveArchive.discard(); MoveArchive.handOver(); app.movedAway = true
            case .failure(let e): problem = e.localizedDescription
            }
        }
        .task { sizes = await MoveArchive.sizes(); await engine.refreshPending() }
        .onDisappear { if !saved, work != nil || file != nil { giveUp() } }
    }

    private func export() {
        problem = nil; done = 0
        MoveArchive.rest(true); ScreenAwake.set(.move, true)
        let time = BackgroundTime.begin("move")
        work = Task {
            do {
                file = try await MoveArchive.export(previews: previews) { p in Task { @MainActor in if done != nil { done = p } } }
                saving = true
            } catch {
                if !(error is CancellationError) { problem = error.localizedDescription }
                MoveArchive.rest(false)
            }
            done = nil; work = nil
            ScreenAwake.set(.move, false); time.end()
        }
    }
    private func giveUp() {
        work?.cancel(); file = nil
        MoveArchive.discard(); MoveArchive.rest(false)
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
            Text("Go on in the new Fotos app and import the export there. This app no longer backs up. Delete it once everything is in the new one.")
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
                Text("If you used Fotos before under its old app: export everything there, in the menu under Move to the New App, and choose that file here. Everything goes on where it was.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let problem { Text(verbatim: problem).font(.footnote).foregroundStyle(.red) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16).background(Color.card, in: .rect(cornerRadius: 20))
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
        work = Task {
            do { try await MoveArchive.take(u) { p in Task { @MainActor in if done != nil { done = p } } }; ready() } catch {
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
