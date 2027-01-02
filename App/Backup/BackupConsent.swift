import Photos
import SwiftUI

/// Asked once instead of uploading unasked: which library, which folder, then back up (or not). Where other devices are in the
/// library already, the backup of this one is the second choice, and no folder that is there is taken without a word.
struct BackupConsentView: View {
    /// Closes the page; nil: it is a sheet of its own
    var done: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var count: Int?
    @State private var drime = DrimeConnection.shared
    @State private var place = BackupPlace.shared
    @State private var choosing = false
    @State private var engine = BackupEngine.shared
    @State private var devices = Devices.shared
    @State private var spaces: [DrimeWorkspace] = []
    @State private var library: Int64 = BackupPlace.shared.home
    /// Drime is asked who else is there
    @State private var looking = DrimeAPI.shared.isConnected
    @State private var problem: String?
    @State private var tries = 0
    /// Drime didn't say which libraries and devices there are: a backup now could go to the wrong place, and the library can't be changed later
    private var unknown: Bool { connected && problem != nil }
    /// What was typed as the name of this device
    @State private var name: String?
    @State private var folder = Folder.new
    private struct Look: Hashable { let connected: Bool; let library: Int64; let tries: Int }

    private enum Folder: Hashable { case new, loose(String), of(String) }
    private var connected: Bool { drime.connected }
    /// A choice only while this device knows nothing of any library
    private var fresh: Bool { Ledger.shared.records.isEmpty && Ledger.shared.cloud.isEmpty }
    private var mayChoose: Bool { !spaces.isEmpty && fresh }
    private var further: Bool { connected && devices.further }

    var body: some View {
        // read from the old app: it counts with the next start only
        if MoveArchive.ready { MoveReady() } else { question }
    }

    private var question: some View {
        SetupPage(art: .symbol("arrow.triangle.2.circlepath.icloud"),
                  title: further ? "Add This \(Devices.kind) to Your Library?" : "Back Up to Drime?",
                  titleID: "consent.title") {
            if !connected {
                Section { DrimeConnectForm() }.listRowBackground(Color.clear).listRowInsets(EdgeInsets()).listRowSeparator(.hidden)
            }
            if connected, mayChoose { libraries }
            if further { others }
            what
            if looking, connected { Section { LoadingIndicator().frame(maxWidth: .infinity) }.listRowBackground(Color.clear) }
            if let problem {
                Section {
                    Text(verbatim: problem).foregroundStyle(.secondary)
                    Button("Try Again") { tries += 1 }
                }
            }
            if connected {
                Section {} footer: {
                    Text("Without backup, new photos on this \(Devices.kind) are not sent to Drime by themselves. You see the whole library, and what you hide, delete or change here is changed for all your devices. A photo you hide is uploaded first.")
                }
            }
        } answers: {
            answers.disabled(connected && looking)
        }
        .interactiveDismissDisabled()
        .presentationDetents([.large])
        .sheet(isPresented: $choosing) { FolderPicker() }
        .task(id: Look(connected: connected, library: library, tries: tries)) { await look() }
        .task {
            let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if s == .notDetermined {
                _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                PhotoIndex.shared.rebuild()
                PhotosWatch.shared.start()   // new photos count from now on
            }
            let now = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if now == .authorized || now == .limited { count = PHAsset.fetchAssets(with: PhotoIndex.fetchOptions(hidden: true)).count }
        }
    }

    // MARK: What goes where

    private var what: some View {
        Section {
            if !further || folder == .new {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Folder in Drime")
                    Text(verbatim: place.title).font(.footnote).foregroundStyle(.secondary)
                }
                if connected {
                    Button("Choose Another Folder…") { choosing = true }.accessibilityIdentifier("consent.folder")
                }
            }
            BackupScopeRow()
        } footer: {
            Text(verbatim: [count.map { "\($0.formatted()) photos and videos on this \(Devices.kind)." },
                            "Photos Drime’s app already uploaded are recognised and not uploaded again.",
                            "Nothing is deleted from this \(Devices.kind). A photo you delete in Photos later goes to Drime’s trash, too. You can change this any time in Backup."]
                .compactMap { $0 }.joined(separator: " "))
        }
    }

    // MARK: The two answers

    @ViewBuilder private var answers: some View {
        if further {
            AnswerButton(title: "Use Without Backup") { answer(false) }.accessibilityIdentifier("consent.later")
            AnswerButton(title: "Back Up This \(Devices.kind) Too", prominent: false) { answer(true) }.disabled(unknown).accessibilityIdentifier("consent.backup")
        } else {
            AnswerButton(title: "Back Up to Drime") { answer(true) }.disabled(!connected || unknown).accessibilityIdentifier("consent.backup")
            AnswerButton(title: connected ? "Use Without Backup" : "Not Now", prominent: false) { answer(false) }
                .accessibilityIdentifier("consent.later")
        }
    }

    // MARK: Which library, and who is in it

    private var libraries: some View {
        Section {
            Picker("Library", selection: $library) {
                Text("Personal").tag(Int64(0))
                ForEach(spaces) { Text(verbatim: $0.name).tag($0.id) }
            }
            .accessibilityIdentifier("consent.library")
        } footer: {
            Text(library == 0 ? "Everything lies in one workspace of your Drime: photos, hidden photos and the trash. For a library of its own, choose another workspace. To change it later, disconnect Drime and connect again."
                 : "Other members of this workspace can see the photos backed up here, hidden ones too, and may be able to delete them. If you leave the workspace, you lose access to them.")
        }
    }

    private var others: some View {
        let known = devices.others, names = known.map { $0.name.isEmpty ? $0.model : $0.name } + devices.loose
        return Section {
            LabeledContent("Name of This Device") {
                TextField("Name", text: Binding(get: { name ?? devices.name }, set: { name = $0 }))
                    .multilineTextAlignment(.trailing).submitLabel(.done).accessibilityIdentifier("consent.name")
                    .onSubmit { rename() }
            }
            Picker("Its Folder", selection: $folder) {
                Text("New Folder").tag(Folder.new)
                ForEach(devices.loose, id: \.self) { Text("Go On in “\($0)”").tag(Folder.loose($0)) }
                ForEach(known.filter(\.hasFolder)) { Text("Replaces “\($0.name)”").tag(Folder.of($0.id)) }
            }
            .accessibilityIdentifier("consent.place")
        } header: {
            Text("Already in this library: \(names.formatted(.list(type: .and)))").textCase(nil).accessibilityIdentifier("consent.others")
        } footer: {
            Text(folder == .new ? "Every device has its own folder. It is made with the first upload. If this \(Devices.kind) was here before, or takes the place of another one, choose that folder."
                 : "Choose this only if no other device backs up to that folder any more.")
        }
    }

    private func rename() {
        if let name { devices.rename(name) }
    }

    private func look() async {
        guard connected else { return }
        looking = true; problem = nil
        defer { if !Task.isCancelled { looking = false } }
        do {
            if spaces.isEmpty, DrimeAPI.shared.mayReadWorkspaces {
                // (an account that may not see them has none to choose from)
                do { spaces = try await DrimeFolders.workspaces() } catch let e where DrimeAPI.closed(e) {}
            }
            // What is known about a library that is there already never changes here: an install from before libraries were chosen has not
            // decided either, and would lose its folder and what it has in other workspaces
            if fresh, place.undecided || place.home != library {
                place.choose(library: library, name: spaces.first { $0.id == library }?.name)
            }
            folder = .new
            try await devices.look()
        } catch {
            guard !Task.isCancelled else { return }
            problem = "Drime could not be asked which devices are in this library: \(error.localizedDescription)"
        }
    }

    private func close() {
        if let done { done() } else { dismiss() }
    }

    private func answer(_ yes: Bool) {
        rename()
        guard connected else { engine.consent(yes); close(); return }
        let old: String?
        switch folder {
        case .new: old = nil
        case .loose(let n): place.choose(.device(n)); old = n
        case .of(let id):
            guard let d = devices.others.first(where: { $0.id == id }), let path = d.folderPath, let f = d.folderID else { old = nil; break }
            devices.replace(d)
            let c = LocationRules.choice(id: f, names: path.split(separator: "/").map(String.init),
                                         workspace: (d.workspace ?? place.home) == 0 ? nil : (d.workspace ?? place.home, place.workspaceName(d.workspace ?? place.home) ?? ""), home: place.home)
            place.choose(c)
            if case .device(let n) = c { old = n } else { old = nil }
        }
        // Drime's app sorted this folder by month: so does this one, from the first file on
        looking = true
        Task {
            if let old, (try? await DrimeFolders.sorted(old)) == true { place.sort(.month) }
            engine.consent(yes)
            close()
        }
    }
}
