#if !APPSTORE
import SwiftUI

/// Saves in Drime what only this install knows, for the one that takes its place (`MoveIn`).
@MainActor
enum MoveOut {
    enum Problem: LocalizedError {
        case notNow
        var errorDescription: String? { "Unlock your iPhone and make sure Drime is connected, then try again." }
    }

    static func file(people withPeople: Bool) async throws -> MoveFile {
        guard let device = Devices.shared.id else { throw Problem.notNow }
        let account = try await MoveIn.account()
        let ledger = Ledger.shared
        var f = MoveFile(device: device, account: account, saved: Date().timeIntervalSince1970, backup: BackupEngine.shared.enabled,
                         settings: MoveSettings.pack(UserDefaults.standard.dictionaryRepresentation(), people: withPeople), extras: [:], files: [:])
        for (id, e) in ledger.extras {
            let x = MoveFile.Extra(caption: e.caption, captionInPhotos: e.captionInPhotos, favorite: e.favorite, metadata: e.metadata.isEmpty ? nil : e.metadata)
            if !x.isEmpty { f.extras[id] = x }
        }
        if withPeople {
            let (people, faces) = await Task.detached(priority: .userInitiated) { () -> ([MoveFile.Person], [String: [MoveFile.Face]]) in
                let store = FaceStore.shared
                // a box of Apple's that may be upside down would name the wrong face
                let faces = store.allFaces().filter { ($0.person != nil || !$0.rejected.isEmpty) && (!FaceStore.usesApple || $0.face.fromTop == true) }
                return (store.allPeople().map(MoveFile.Person.init), Dictionary(grouping: faces, by: \.asset).mapValues { $0.map(MoveFile.Face.init) })
            }.value
            f.apple = FaceStore.usesApple; f.people = people; f.faces = faces
        }
        var ids = Set(f.extras.keys).union(f.faces.map { Set($0.keys) } ?? []).union(f.people?.compactMap(\.cover) ?? [])
        for (k, v) in f.settings where MoveSettings.namesItems(k) { if let v = MoveSettings.unpack(v) { ids.formUnion(MoveSettings.ids(of: v)) } }
        for id in ids {
            if let r = ledger.record(asset: id) { f.files[id] = r.entryID } else if id.hasPrefix("drime-"), let e = Int64(id.dropFirst(6)) { f.files[id] = e }
        }
        return f
    }

    /// Everything the new install needs, in Drime and proven by it
    static func save(people: Bool) async throws {
        let api = DrimeAPI.shared
        guard let device = Devices.shared.id, api.isConnected else { throw Problem.notNow }
        await HiddenSync.sync()
        await VisionSync.export()
        let f = try await file(people: people)
        let packed = try await Task.detached(priority: .userInitiated) { try f.packed() }.value
        guard let folder = try await api.appFolder(workspace: api.home) else { throw DrimeError.invalidResponse }
        let old = try await mine(device, in: folder)
        try await AnalysisFile.upload(packed, as: f.name, to: folder, replacing: old, proven: true)
        Log.note("move: \(f.settings.count) settings, \(f.extras.count) items, \(f.people?.count ?? 0) people saved in Drime")
    }
    static func mine(_ device: String, in folder: DrimeEntry) async throws -> [DrimeEntry] {
        try await DrimeAPI.shared.children(of: folder).filter { !$0.isFolder && MoveFile.parse($0.name)?.device == device }.sorted { $0.id > $1.id }
    }
    /// The newest copy of this device in Drime
    static func saved() async throws -> DrimeEntry? {
        let api = DrimeAPI.shared
        guard let device = Devices.shared.id, let folder = try await api.appFolder(create: false, workspace: api.home) else { return nil }
        return try await mine(device, in: folder).first
    }
    static func remove() async throws {
        let api = DrimeAPI.shared
        guard let device = Devices.shared.id, let folder = try await api.appFolder(create: false, workspace: api.home) else { return }
        let all = try await mine(device, in: folder)
        if !all.isEmpty { try await api.trash(all.map(\.id)) }
    }
}

/// From the app of a signer to the one in TestFlight: iOS deletes the data of the first, so it is saved, and then the steps are explained.
struct MovePage: View {
    /// Only once there is somewhere to go
    static var offered: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["HR_TEST_MOVE"] == "1" { return true }
        #endif
        return AppInfo.testFlight != nil
    }
    @Environment(\.openURL) private var openURL
    @State private var engine = BackupEngine.shared
    @State private var people = false
    @State private var working = false
    @State private var saved: Date?
    @State private var problem: String?
    private var hasPeople: Bool { FaceStore.shared.faceCount > 0 }

    var body: some View {
        List {
            Section {
                Text("Fotos in TestFlight comes from another signature. iOS doesn’t put it over this app, so this one has to be deleted first, and everything only it knows goes with it. Your photos stay in Photos and in Drime.")
            }
            Section {
                if let n = engine.pending, n > 0 {
                    NavigationLink { BackupPage() } label: { LabeledContent("Not in Drime Yet", value: n.formatted()) }
                } else {
                    Label("Everything to back up is in Drime", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                }
            } header: { Text("1. Finish the Backup") } footer: {
                if (engine.pending ?? 0) > 0 { Text("These photos are still in Photos, so they are not lost. The new app would have to upload them.") }
            }
            Section {
                if hasPeople { Toggle("Include People", isOn: $people).disabled(working).accessibilityIdentifier("move.people") }
                Button { save() } label: {
                    HStack { Text(saved == nil ? "Save in Drime" : "Save Again"); Spacer(); if working { LoadingIndicator() } }
                }
                .disabled(working).accessibilityIdentifier("move.save")
                if let saved { LabeledContent("Saved", value: saved.formatted(date: .abbreviated, time: .shortened)).accessibilityIdentifier("move.saved") }
                if saved != nil { Button("Delete the Saved Copy", role: .destructive) { remove() }.disabled(working) }
                if let problem { Text(verbatim: problem).foregroundStyle(.red) }
            } header: { Text("2. Save What Only This App Knows") } footer: {
                Text("Settings, captions, favorites, album folders, smart albums and pins go into a file in your own Drime. The new app deletes it once it has everything. With people, the names, birthdays, places of faces and your corrections are in it too. Drime could technically read it.")
            }
            Section {
                Text("Install TestFlight from the App Store.")
                Text("Delete Fotos from this iPhone. Don’t disconnect Drime before.")
                Text("Install Fotos in TestFlight and sign in to Drime.")
                Text("Choose “Continue from” this iPhone when Fotos asks about the backup.")
                if let t = AppInfo.testFlight, let u = AgentConfig.url(t) {
                    Button("Open TestFlight") { openURL(u) }.disabled(saved == nil).accessibilityIdentifier("move.open")
                }
            } header: { Text("3. Change Over") } footer: {
                Text("Nothing is uploaded twice. Previews are loaded and photos analyzed again, which takes a while. Allowed access to Photos, contacts and notifications is asked for again, and AI services and assistants have to be connected again.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Move to TestFlight").navigationBarTitleDisplayMode(.inline)
        .task {
            await engine.refreshPending()
            if let e = try? await MoveOut.saved() { saved = e.clientLastModified.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? saved }
        }
    }

    private func save() { run { try await MoveOut.save(people: people && hasPeople); saved = Date() } }
    private func remove() { run { try await MoveOut.remove(); saved = nil } }
    private func run(_ work: @escaping () async throws -> Void) {
        working = true; problem = nil
        Task {
            do { try await work() } catch { problem = error.localizedDescription }
            working = false
        }
    }
}
#endif
