import Photos
import SwiftUI

/// Asked once instead of uploading unasked: connect Drime, which library, then back up (or not now). Where other devices are in the
/// library already, the backup of this one is the second choice, and no folder that is there is taken without a word.
struct BackupConsentView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var count: Int?
    @State private var connected = DrimeAPI.shared.isConnected
    @State private var place = BackupPlace.shared
    @State private var choosing = false
    @State private var limiting = false
    @State private var engine = BackupEngine.shared
    @State private var devices = Devices.shared
    @State private var spaces: [DrimeWorkspace] = []
    @State private var library: Int64 = BackupPlace.shared.home
    /// Drime is asked who else is there
    @State private var looking = DrimeAPI.shared.isConnected
    @State private var problem: String?
    @State private var tries = 0
    @State private var name = Devices.shared.name
    @State private var folder = Folder.new
    /// What earlier installs left for this one (`MoveFile`), and the one to go on from
    @State private var offers: [MoveIn.Offer] = []
    @State private var from: Int64?
    /// Everything is read, but the app has to start once more
    @State private var restart = MoveIn.ready
    private struct Look: Hashable { let connected: Bool; let library: Int64; let tries: Int }

    private enum Folder: Hashable { case new, loose(String), of(String) }
    /// A choice only while this device knows nothing of any library
    private var fresh: Bool { Ledger.shared.records.isEmpty && Ledger.shared.cloud.isEmpty }
    private var mayChoose: Bool { !spaces.isEmpty && fresh }
    private var further: Bool { connected && devices.further }

    var body: some View {
        if restart { again } else { questions }
    }

    private var questions: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "arrow.triangle.2.circlepath.icloud").font(.system(size: 52)).foregroundStyle(.tint)
                    .padding(.top, 24)
                Text(further ? "Add This \(Devices.kind) to Your Library?" : String(localized: "Back up your photos to Drime?")).font(.title2.bold()).multilineTextAlignment(.center)
                if connected, mayChoose { libraries }
                if !offers.isEmpty { earlier }
                if further { others }
                if !further || folder == .new { VStack(spacing: 8) {
                    Text("Originals go to this folder in your Drime:").foregroundStyle(.secondary)
                    Text(verbatim: place.title).font(.headline)
                    if connected {
                        Button("Choose Another Folder…") { choosing = true }.font(.subheadline).accessibilityIdentifier("consent.folder")
                    }
                    if let count { Text(String(localized: "\(count.formatted()) photos and videos on this iPhone")).font(.subheadline).foregroundStyle(.secondary) }
                    Text(String(localized: "Photos Drime’s app already uploaded are recognised and not uploaded again."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center) }
                VStack(spacing: 4) {
                    Text(verbatim: engine.scope.summary).font(.subheadline)
                    Button("Choose What to Back Up…") { limiting = true }.font(.subheadline).accessibilityIdentifier("consent.scope")
                }
                .sheet(isPresented: $limiting) { BackupScopePicker() }
                if !connected {
                    DrimeConnectForm { connected = true }
                } else if let a = DrimeConnection.shared.account {
                    Label(a.email, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
                Text(String(localized: "Nothing is deleted from this iPhone. You can change this any time in Backup."))
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if looking, connected { LoadingIndicator() }
                if let problem {
                    Text(verbatim: problem).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Try Again") { tries += 1 }.font(.subheadline)
                }
                answers.disabled(connected && looking)
            }
            .padding(.horizontal, 28)
        }
        .interactiveDismissDisabled()
        .sheet(isPresented: $choosing) { FolderPicker() }
        .presentationDetents([.large])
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

    // MARK: Going on from an earlier install

    private var earlier: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Settings", selection: $from) {
                ForEach(offers) { Text("Continue from “\(title($0))”").tag(Int64?.some($0.id)) }
                Text("Start Anew").tag(Int64?.none)
            }
            .labelsHidden().accessibilityIdentifier("consent.from")
            Text(from == nil ? "Fotos starts with its usual settings. What was saved stays in Drime."
                 : "Takes over the settings, captions, favorites and albums that were saved there, and goes on in its folder. Choose this only if this app takes the place of that one.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16).background(Color.card, in: .rect(cornerRadius: 20))
        .onChange(of: from) { follow() }
    }
    private func title(_ o: MoveIn.Offer) -> String {
        let d = devices.others.first { $0.id == o.device }
        return d.map { $0.name.isEmpty ? $0.model : $0.name } ?? Devices.kind
    }
    /// Its folder and its name go along.
    private func follow() {
        guard let o = offers.first(where: { $0.id == from }), let d = devices.others.first(where: { $0.id == o.device }) else { folder = .new; return }
        if d.hasFolder { folder = .of(d.id) }
        if !d.name.isEmpty { name = d.name }
    }
    private var again: some View {
        VStack(spacing: 18) {
            Image(systemName: "checkmark.circle").font(.system(size: 52)).foregroundStyle(.tint)
            Text("Everything Is Ready").font(.title2.bold())
            Text("Close Fotos in the App Switcher and open it again. It then starts with your settings, and names and captions follow once your library in Drime is listed.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine).accessibilityIdentifier("consent.again")
        .interactiveDismissDisabled()
    }

    // MARK: Which library, and who is in it

    @ViewBuilder private var answers: some View {
        if further {
            Button { answer(false) } label: { Text("Use Without Backup").font(.headline).frame(maxWidth: .infinity, minHeight: 50) }
                .buttonStyle(.glassProminent).accessibilityIdentifier("consent.later")
            Button("Back Up This \(Devices.kind) Too") { answer(true) }.accessibilityIdentifier("consent.backup")
        } else {
            Button { answer(true) } label: {
                Text(String(localized: "Back Up to Drime")).font(.headline).frame(maxWidth: .infinity, minHeight: 50)
            }
            .buttonStyle(.glassProminent)
            .disabled(!connected)
            Button(connected ? "Use Without Backup" : String(localized: "Not now")) { answer(false) }.accessibilityIdentifier("consent.later")
        }
        if connected {
            Text("Without backup, new photos on this \(Devices.kind) are not sent to Drime by themselves. You see the whole library, and what you hide, delete or change here is changed for all your devices. A photo you hide is uploaded first.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.bottom, 8)
        }
    }

    private var libraries: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Library")
                Spacer()
                Picker("Library", selection: $library) {
                    Text("Personal").tag(Int64(0))
                    ForEach(spaces) { Text(verbatim: $0.name).tag($0.id) }
                }
                .labelsHidden().accessibilityIdentifier("consent.library")
            }
            Text(library == 0 ? "Everything lies in one workspace of your Drime: photos, hidden photos and the trash. For a library of its own, choose another workspace. To change it later, disconnect Drime and connect again."
                 : "Other members of this workspace can see the photos backed up here, hidden ones too, and may be able to delete them. If you leave the workspace, you lose access to them.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(16).background(Color.card, in: .rect(cornerRadius: 20))
    }

    private var others: some View {
        let known = devices.others, names = known.map { $0.name.isEmpty ? $0.model : $0.name } + devices.loose
        return VStack(alignment: .leading, spacing: 12) {
            Text("Already in this library: \(names.formatted(.list(type: .and)))").accessibilityIdentifier("consent.others")
            HStack {
                Text("Name of This Device")
                TextField("Name", text: $name).multilineTextAlignment(.trailing).submitLabel(.done).accessibilityIdentifier("consent.name")
                    .onSubmit { devices.rename(name) }
            }
            HStack {
                Text("Its Folder")
                Spacer()
                Picker("Its Folder", selection: $folder) {
                    Text("New Folder").tag(Folder.new)
                    ForEach(devices.loose, id: \.self) { Text("Go On in “\($0)”").tag(Folder.loose($0)) }
                    ForEach(known.filter(\.hasFolder)) { Text("Replaces “\($0.name)”").tag(Folder.of($0.id)) }
                }
                .labelsHidden().accessibilityIdentifier("consent.place")
            }
            Text(folder == .new ? "Every device has its own folder. It is made with the first upload. If this \(Devices.kind) was here before, or takes the place of another one, choose that folder."
                 : "Choose this only if no other device backs up to that folder any more.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(16).background(Color.card, in: .rect(cornerRadius: 20))
    }

    private func look() async {
        guard connected else { return }
        looking = true; problem = nil
        defer { if !Task.isCancelled { looking = false } }
        do {
            if spaces.isEmpty, DrimeAPI.shared.mayReadWorkspaces { spaces = try await DrimeFolders.workspaces() }
            // What is known about a library that is there already never changes here: an install from before libraries were chosen has not
            // decided either, and would lose its folder and what it has in other workspaces
            if fresh, place.undecided || place.home != library {
                place.choose(library: library, name: spaces.first { $0.id == library }?.name)
            }
            folder = .new; offers = []; from = nil
            try await devices.look()
            if fresh {
                offers = try await MoveIn.shared.offers()
                from = offers.first?.id
                follow()
            }
        } catch {
            guard !Task.isCancelled else { return }
            problem = "Drime could not be asked which devices are in this library: \(error.localizedDescription)"
        }
    }

    private func answer(_ yes: Bool) {
        devices.rename(name)
        guard connected else { engine.consent(yes); dismiss(); return }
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
            if let o = offers.first(where: { $0.id == from }) {
                // nothing is sent before the settings count: they say what is to be backed up, and when
                do { try await MoveIn.shared.take(o, backup: yes); restart = true } catch { problem = error.localizedDescription }
                looking = false
                return
            }
            engine.consent(yes)
            dismiss()
        }
    }
}
