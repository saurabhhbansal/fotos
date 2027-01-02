import SwiftUI

/// The items that are not in Drime yet, each with its reason: failed ones first (with Retry), then those that simply
/// wait for the next run. Pushed from Backup.
struct NotBackedUpPage: View {
    @State private var engine = BackupEngine.shared
    @State private var issues = BackupIssues.shared
    private static let shown = 100

    private var failed: [BackupIssue] {
        issues.all.values.sorted { ($0.last, $0.localID) > ($1.last, $1.localID) }
    }
    private var waiting: [String] { engine.pendingItems.filter { issues.all[$0] == nil } }

    var body: some View {
        let failed = self.failed, waiting = self.waiting
        List {
            if failed.isEmpty, waiting.isEmpty {
                ContentUnavailableView("Everything Is Backed Up", systemImage: "checkmark.icloud",
                                       description: engine.scope.limits ? Text("Everything you chose to back up is in Drime.") : Text("Every photo and video on this iPhone is in Drime."))
                    .listRowBackground(Color.clear)
            }
            if !failed.isEmpty {
                Section {
                    ForEach(failed.prefix(Self.shown)) { i in
                        PendingRow(localID: i.localID, name: i.name, reason: i.reason, detail: Self.tried(i)) { engine.retry(i.localID) }
                    }
                    if failed.count > Self.shown { more(failed.count - Self.shown) }
                } header: { Text("Couldn’t Be Backed Up") } footer: {
                    Text("These are tried again automatically, less often after each failure. Everything stays on this iPhone.")
                }
            }
            if !waiting.isEmpty {
                Section("Waiting") {
                    ForEach(waiting.prefix(Self.shown), id: \.self) { lid in
                        PendingRow(localID: lid, name: "", reason: state(lid), detail: nil, retry: nil)
                    }
                    if waiting.count > Self.shown { more(waiting.count - Self.shown) }
                }
            }
        }
        .navigationTitle("Not Backed Up")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Retry All") { engine.startNow() }
                    .disabled(engine.running || engine.paused || !engine.enabled || (failed.isEmpty && waiting.isEmpty))
                    .accessibilityIdentifier("backup.retryAll")
            }
        }
        .task { await engine.refreshPending() }
    }

    private func more(_ n: Int) -> some View {
        Text("and \(n.formatted()) more").font(.footnote).foregroundStyle(.secondary)
    }

    private func state(_ lid: String) -> String {
        if engine.uploading[lid] != nil { return "Uploading now" }
        return Ledger.shared.record(local: lid) == nil ? "Waiting to be uploaded" : "Edited – the new version is waiting to be uploaded"
    }

    private static func tried(_ i: BackupIssue) -> String {
        guard i.last > .distantPast else { return "Trying again" }
        let when = i.last.formatted(.relative(presentation: .named))
        return i.attempts == 1 ? "Tried \(when)" : "Tried \(i.attempts) times, last \(when)"
    }
}

/// Photos whose backup was deleted in Drime (`GoneFromDrime`). Sent again only when the owner says so. Pushed from Backup.
struct DeletedInDrimePage: View {
    @State private var gone = GoneFromDrime.shared
    @State private var engine = BackupEngine.shared
    private static let shown = 100

    var body: some View {
        let here = gone.here, freed = gone.freed, waits = engine.blocked || !engine.connected
        List {
            if here.isEmpty, freed.isEmpty {
                ContentUnavailableView("Nothing Missing", systemImage: "checkmark.icloud", description: Text("Everything that was backed up is still in Drime."))
                    .listRowBackground(Color.clear)
            }
            if !here.isEmpty {
                Section {
                    ForEach(here.prefix(Self.shown), id: \.self) { lid in
                        PendingRow(localID: lid, name: "", reason: gone.sending.contains(lid) ? "Waiting to be uploaded" : "Only on this iPhone", detail: nil, action: "Back Up Again",
                                   retry: gone.sending.contains(lid) || waits ? nil : { Task { await gone.backUpAgain([lid]) } })
                    }
                    if here.count > Self.shown { more(here.count - Self.shown) }
                } footer: {
                    Text("These were backed up and then deleted in Drime. They are only on this iPhone now and are not sent again by themselves.")
                }
            }
            if !freed.isEmpty {
                Section {
                    ForEach(freed.prefix(Self.shown), id: \.self) { lid in
                        PendingRow(localID: lid, name: "", reason: "Original deleted in Drime", detail: nil, retry: nil)
                    }
                    if freed.count > Self.shown { more(freed.count - Self.shown) }
                } header: { Text("Removed from This iPhone") } footer: {
                    Text("The originals of these left this iPhone to free up space and were deleted in Drime since. As long as they are in Drime’s trash, you can restore them in Recently Deleted.")
                }
            }
        }
        .navigationTitle("Deleted in Drime")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Back Up All Again") { Task { await gone.backUpAgain(here) } }
                    .disabled(here.isEmpty || waits || !gone.sending.isEmpty)
                    .accessibilityIdentifier("gone.all")
            }
        }
        .onAppear { gone.recount() }
    }

    private func more(_ n: Int) -> some View {
        Text("and \(n.formatted()) more").font(.footnote).foregroundStyle(.secondary)
    }
}

/// Backed-up photos that are gone from Apple's Photos, where the owner decides what becomes of their files in Drime (`GalleryDeletions`)
struct DeletedInPhotosPage: View {
    @State private var gallery = GalleryDeletions.shared
    @State private var confirm: Kind?
    @State private var busy = false
    @State private var error: String?
    private static let shown = 100
    /// Each has buttons of its own: of the ones iOS doesn't show, some may still be there.
    private enum Kind { case deleted, notFound }
    private func ids(_ k: Kind) -> [String] { k == .deleted ? gallery.asking : gallery.missing }

    var body: some View {
        List {
            if gallery.open.isEmpty {
                ContentUnavailableView("Nothing to Decide", systemImage: "checkmark.circle", description: gallery.waiting > 0 ? Text("Nothing else is missing in Photos.")
                                       : Text("Every backed-up photo is still in Photos, or its files have gone to Drime’s trash."))
                    .listRowBackground(Color.clear)
            }
            if gallery.waiting > 0 {
                Section {
                    Label("Waiting to go to Drime’s trash: \(gallery.waiting.formatted())", systemImage: "clock").accessibilityIdentifier("gallery.waiting")
                } footer: { Text("They follow when Drime can be reached and no other device needs them any more.") }
            }
            section(.deleted, "Deleted in Photos", "You deleted these in Photos. They are still in Drime.")
            section(.notFound, "Not Found in Photos", "These may have been deleted before Fotos kept track of it. Photos in Apple’s Hidden album are listed here as well, because iOS doesn’t show them to apps while the album is locked. They are still in Drime, and the ones you keep are shown in Fotos.")
            if !gallery.open.isEmpty, !gallery.silent.isEmpty {
                Section {
                    ForEach(gallery.silent, id: \.id) { d in
                        HStack {
                            Text(verbatim: d.name)
                            Spacer()
                            Button("No Longer Used") { run { try await gallery.unused(d.id) } }.disabled(busy)
                        }
                    }
                } header: { Text("Other Devices") } footer: {
                    Text("These devices have an earlier version of Fotos, which doesn’t say which photos it still needs in Drime. Until they are updated, Fotos asks before photos go to the trash. Mark the ones you no longer use.")
                }
            }
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
        }
        .navigationTitle("No Longer in Photos")
        .navigationBarTitleDisplayMode(.inline)
        .task { await gallery.refresh() }
        .disabled(busy)
    }

    @ViewBuilder private func section(_ kind: Kind, _ title: LocalizedStringKey, _ note: LocalizedStringKey) -> some View {
        let ids = self.ids(kind), name = kind == .deleted ? "deleted" : "missing"
        if !ids.isEmpty {
            Section {
                Button("Keep in Drime") { gallery.keep(ids) }
                    .accessibilityIdentifier("gallery.keep.\(name)")
                Button("Move to Trash", role: .destructive) { confirm = kind }
                    .accessibilityIdentifier("gallery.trash.\(name)")
                    .confirmationDialog("Move \(ids.count.formatted()) to Drime’s trash?", isPresented: Binding(get: { confirm == kind }, set: { if !$0, confirm == kind { confirm = nil } }), titleVisibility: .visible) {
                        Button("Move to Trash", role: .destructive) { run { await gallery.delete(ids) } }
                    } message: { Text(warning(kind)) }
                ForEach(ids.prefix(Self.shown), id: \.self) { PendingRow(localID: $0, name: "", reason: "Only in Drime", detail: nil, retry: nil) }
                if ids.count > Self.shown { Text("and \((ids.count - Self.shown).formatted()) more").font(.footnote).foregroundStyle(.secondary) }
            } header: { Text(title) } footer: { Text(note) }
        }
    }

    private func warning(_ kind: Kind) -> String {
        var s = [String(localized: "You can restore them in Recently Deleted.")]
        if kind == .notFound { s.append(String(localized: "Photos in Apple’s Hidden album may be among them, and would have no backup then.")) }
        if !gallery.silent.isEmpty { s.append(String(localized: "If another device freed up space, its originals may be among them.")) }
        return s.joined(separator: " ")
    }

    private func run(_ work: @escaping () async throws -> Void) {
        busy = true; error = nil
        Task {
            do { try await work() } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

private struct PendingRow: View {
    let localID: String
    let name: String
    let reason: String
    let detail: String?
    var action = "Retry"
    let retry: (() -> Void)?

    /// (hidden in this app: the ledger knows at once, the index only after its next build)
    private var hidden: Bool {
        let index = PhotoIndex.shared, id = PhotoIndex.assetID(forLocal: localID)
        return index.id(forLocal: localID).flatMap { index.item($0)?.asset.isHidden } == true
            || Ledger.shared.isHidden(id, entries: Ledger.shared.record(local: localID)?.entries ?? [])
    }

    var body: some View {
        HStack(spacing: 12) {
            Group {
                // this page is not behind Face ID: hidden photos are listed without their picture and name
                if hidden { Color(.tertiarySystemFill).overlay { Image(systemName: "eye.slash").foregroundStyle(.secondary) } }
                else if let id = PhotoIndex.shared.id(forLocal: localID) ?? Ledger.shared.record(local: localID)?.assetID { AssetThumb(id: id) } else { Color(.tertiarySystemFill) }
            }
            .frame(width: 52, height: 52)
            .clipShape(.rect(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                if !name.isEmpty, !hidden { Text(verbatim: name).font(.subheadline).lineLimit(1).truncationMode(.middle) }
                Text(verbatim: reason).font(name.isEmpty || hidden ? .subheadline : .footnote)
                    .foregroundStyle(name.isEmpty || hidden ? Color.primary : Color.secondary)
                if let detail { Text(verbatim: detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            if let retry {
                Button(action, action: retry).buttonStyle(.bordered).controlSize(.small)
            }
        }
    }
}
