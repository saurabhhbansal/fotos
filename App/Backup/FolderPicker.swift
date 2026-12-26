import SwiftUI

/// The folders in Drime, one level at a time
@MainActor
enum DrimeFolders {
    #if DEBUG && targetEnvironment(simulator)
    /// Made-up folders for the walkthrough, without an account
    static let isSample = ProcessInfo.processInfo.environment["HR_FOLDERS_SAMPLE"] != nil
    private static let sample: [(id: Int64, parent: Int64?, name: String)] = [
        (1, nil, LocationRules.standard), (2, 1, "iPhone"), (3, 1, "Old Phone"), (4, nil, "Family Photos"), (5, 4, "2025"), (6, 4, "2026"), (7, 6, "09"), (8, nil, "Documents")]
    #else
    static let isSample = false
    #endif

    /// Without what can't hold a backup: the app's own folder (copies in shared albums lie in there) and folders of other people.
    static func inside(_ dir: DrimeEntry?) async throws -> [DrimeEntry] {
        #if DEBUG && targetEnvironment(simulator)
        if isSample {
            return sample.filter { $0.parent == dir?.id }.map {
                DrimeEntry(id: $0.id, name: $0.name, type: "folder", hash: "", parentId: $0.parent, fileSize: nil, fileHash: nil, mime: nil,
                           capturedAt: nil, clientLastModified: nil, createdAt: nil, thumbnailURL: nil)
            }
        }
        #endif
        let api = DrimeAPI.shared
        var l = try await api.children(of: dir, type: "folder").filter(\.isFolder)
        if dir == nil {
            var not = Set(try await api.foldersSharedWithMe().map(\.entry.id))
            if let own = try await api.appFolder(create: false) { not.insert(own.id) }
            l.removeAll { not.contains($0.id) }
        }
        return l.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// Chooses the backup folder: open folder after folder, or type the path.
struct FolderPicker: View {
    @Environment(\.dismiss) private var dismiss
    @State private var place = BackupPlace.shared
    @State private var way: [DrimeEntry] = []
    @State private var typing = false
    @State private var busy = false
    @State private var error: String?
    @State private var missing: Missing?

    /// A typed path that is not there from some point on
    private struct Missing { let found: [DrimeEntry]; let names: [String] }

    var body: some View {
        NavigationStack(path: $way) {
            level([])
                .navigationDestination(for: DrimeEntry.self) { e in
                    level(Array(way.prefix { $0.id != e.id }) + [e])
                }
        }
        .sheet(isPresented: $typing) {
            TextPrompt(title: "Go to Folder", placeholder: "Photos/My Backup", text: "") { s in Task { await go(s) } }
                .presentationDetents([.medium])
        }
        .alert("Create This Folder?", isPresented: Binding(get: { missing != nil }, set: { if !$0 { missing = nil } }), presenting: missing) { m in
            Button("Create") { Task { await make(m) } }
            Button("Cancel", role: .cancel) {}
        } message: { m in Text("“\((m.found.map(\.name) + m.names).joined(separator: "/"))” is not in your Drime yet.") }
        .alert("Couldn’t Open the Folder", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
        .disabled(busy)
    }

    private func level(_ here: [DrimeEntry]) -> some View {
        FolderLevel(here: here, open: { way = here + [$0] }) { sorted in
            guard let last = here.last else { return }
            place.choose(LocationRules.choice(id: last.id, names: here.map(\.name)), sorted: sorted)
            Haptics.success()
            dismiss()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { Button("Cancel") { dismiss() } }
            if here.isEmpty {
                ToolbarItem(placement: .bottomBar) {
                    Button("Type a Path…") { typing = true }.accessibilityIdentifier("folders.type")
                }
            }
        }
    }

    private func go(_ text: String) async {
        guard let names = LocationRules.typed(text) else { error = String(localized: "Type the names of the folders with a slash between them."); return }
        busy = true; defer { busy = false }
        do {
            var found: [DrimeEntry] = []
            for (n, name) in names.enumerated() {
                let l = try await DrimeFolders.inside(found.last)
                guard let i = LocationRules.match(name, in: l.map(\.name)) else {
                    // (the app's own folder and those of others are there, but no place for a backup)
                    if n == 0, try await DrimeAPI.shared.children(of: nil, type: "folder", query: name).contains(where: { $0.name == name }) {
                        error = String(localized: "This folder can’t be used for the backup."); return
                    }
                    missing = Missing(found: found, names: Array(names.dropFirst(n))); return
                }
                found.append(l[i])
            }
            way = found
        } catch { self.error = error.localizedDescription }
    }

    private func make(_ m: Missing) async {
        busy = true; defer { busy = false }
        do {
            var all = m.found
            for n in m.names { all.append(try await DrimeAPI.shared.createFolder(n, in: all.last)) }
            way = all
        } catch { self.error = error.localizedDescription }
    }
}

/// One folder: what is in it, and below the button that takes it
private struct FolderLevel: View {
    let here: [DrimeEntry]
    let open: (DrimeEntry) -> Void
    /// true: it has month folders
    let use: (Bool) -> Void
    @State private var place = BackupPlace.shared
    @State private var folders: [DrimeEntry]?
    @State private var error: String?
    @State private var naming = false
    @State private var tries = 0

    private var choice: LocationRules.Choice { LocationRules.choice(id: here.last?.id ?? 0, names: here.map(\.name)) }

    var body: some View {
        List {
            Section {
                ForEach(folders ?? []) { f in
                    Button { open(f) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "folder.fill").foregroundStyle(.tint)
                            Text(verbatim: f.name).foregroundStyle(Color.primary)
                            Spacer(minLength: 8)
                            if used(f) { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("Current backup folder") }
                            Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                    }
                    .accessibilityIdentifier("folder.\(f.name)")
                }
                if folders == nil, error == nil { HStack { Spacer(); ProgressView(); Spacer() } }
                if let error {
                    Text(error).foregroundStyle(.secondary)
                    Button("Try Again") { tries += 1 }
                }
                if folders?.isEmpty == true { Text("No Folders").foregroundStyle(.secondary) }
            } footer: { Text(verbatim: L(hint)) }
        }
        .navigationTitle(here.last?.name ?? "Drime")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !here.isEmpty, !DrimeFolders.isSample {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New Folder", systemImage: "folder.badge.plus") { naming = true }.accessibilityIdentifier("folders.new")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if choice != .nowhere {
                Button { use(LocationRules.sortedByMonth((folders ?? []).map(\.name))) } label: {
                    Text("Back Up to This Folder").font(.headline).frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.glassProminent)
                .disabled(folders == nil)
                .padding(.horizontal, 28).padding(.bottom, 8)
                .accessibilityIdentifier("folders.use")
            }
        }
        .sheet(isPresented: $naming) {
            TextPrompt(title: "New Folder", placeholder: "Name", text: "") { s in Task { await make(s) } }.presentationDetents([.medium])
        }
        .task(id: tries) {
            error = nil
            do { folders = try await DrimeFolders.inside(here.last) }
            catch is CancellationError {}
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private var hint: String {
        switch choice {
        case .nowhere: here.isEmpty ? "Open the folder your backup should go to." : "Each device has its own folder in here. Open one, or make a new one."
        default: "New photos go here. Photos and videos already in this folder and the folders in it appear in your library. Nothing is moved."
        }
    }

    private func used(_ f: DrimeEntry) -> Bool {
        let path = (here + [f]).map(\.name).joined(separator: "/")
        return place.path == path || place.path.hasPrefix(path + "/")
    }

    private func make(_ text: String) async {
        guard let n = LocationRules.typed(text)?.joined(separator: "-") else { return }
        do {
            // a folder with this name that is there already is opened
            open(try await DrimeAPI.shared.folder(named: n, in: here.last))
            tries += 1
        } catch { self.error = error.localizedDescription }
    }
}

/// Where the backup goes and how it is sorted, in Backup
struct BackupFolderSection: View {
    @State private var place = BackupPlace.shared
    @State private var choosing = false

    var body: some View {
        Section {
            Button { choosing = true } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Backup Folder").foregroundStyle(Color.primary)
                    Text(verbatim: place.path.replacingOccurrences(of: "/", with: " / ")).font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("backup.folder")
            Picker(selection: Binding(get: { place.folders }, set: { place.sort($0) })) {
                Text("By Album").tag(BackupFolders.album)
                Text("By Month").tag(BackupFolders.month)
                Text("No Folders").tag(BackupFolders.none)
            } label: { InfoLabel(title: "Sort into Folders", topic: .backupFolder) }
            .accessibilityIdentifier("backup.sort")
        }
        .sheet(isPresented: $choosing) { FolderPicker() }
    }
}
