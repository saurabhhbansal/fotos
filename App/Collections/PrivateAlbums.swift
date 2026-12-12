import SwiftUI

/// Only constructed inside LockGate. PhotoKit can withhold the system's protected Hidden album.
struct HiddenAlbum: View {
    @State private var assets: [Asset]?

    var body: some View {
        let index = PhotoIndex.shared
        Group {
            if let assets, !assets.isEmpty {
                AssetGridScreen(title: Category.hidden.title,
                                subtitle: assets.count == 1 ? String(localized: "1 Objekt") : String(localized: "\(assets.count) Objekte"),
                                assets: assets)
            } else {
                ZStack {
                    Color.appBackground.ignoresSafeArea()
                    if assets == nil {
                        LoadingIndicator()
                    } else {
                        ContentUnavailableView {
                            Label(String(localized: "No hidden photos available here"), systemImage: "eye.slash")
                        } description: {
                            Text(String(localized: "iOS can limit access to hidden photos. In Apple Photos, open Collections → Utilities → Hidden and unlock the album to see all hidden items on this iPhone."))
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("hidden.status")
                    }
                }
                .overlay(alignment: .top) { ScreenHeader(title: Category.hidden.title) }
                .toolbar(.hidden, for: .navigationBar)
            }
        }
        .task(id: index.version) {
            await index.settled()
            guard !Task.isCancelled else { return }
            assets = index.hiddenIDs.compactMap { index.item($0)?.asset }
        }
    }
}

/// PhotoKit doesn't expose Recently Deleted. Drime's trash is separate from the iPhone's.
struct RecentlyDeletedAlbum: View {
    @Environment(AppModel.self) private var app
    @State private var entries: [DrimeEntry]?
    @State private var pending: DrimeEntry?
    @State private var restoring: Int64?
    @State private var loading = false
    @State private var failed = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                Text(String(localized: "Apple Photos")).font(.title3.bold())
                    .accessibilityIdentifier("trash.photos")
                Text(String(localized: "Only Apple Photos can show deleted items on this iPhone. Open Collections → Utilities → Recently Deleted, unlock the album, select an item and tap Recover. Items stay there for up to 30 days."))
                    .foregroundStyle(.secondary)
                Divider()
                Text(String(localized: "Drime Trash")).font(.title3.bold())
                    .accessibilityIdentifier("trash.drime")
                if !DrimeAPI.shared.isConnected {
                    Text(String(localized: "Connect Drime in Settings to see deleted photos and videos from your personal drive."))
                        .foregroundStyle(.secondary)
                    Button(String(localized: "Open Settings")) { app.showSettings = true }
                        .buttonStyle(.glass)
                } else if failed {
                    Text(String(localized: "Couldn’t load Drime Trash. Check your connection and try again."))
                    Button(String(localized: "Try Again")) { Task { await load() } }
                } else if let entries {
                    if entries.isEmpty {
                        Text(String(localized: "No photos or videos in Drime Trash.")).foregroundStyle(.secondary)
                    }
                    ForEach(entries, id: \.id) { entry in
                        row(entry)
                        Divider()
                    }
                } else {
                    LoadingIndicator().frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 20).padding(.top, 84).padding(.bottom, 120)
        }
        .background(Color.appBackground)
        .overlay(alignment: .top) { ScreenHeader(title: Category.trash.title) }
        .toolbar(.hidden, for: .navigationBar)
        .task(id: app.showSettings) { if !app.showSettings { await load() } }
        .refreshable { await load() }
        .confirmationDialog(String(localized: "Restore to Drime?"),
                            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { entry in
            Button(String(localized: "Restore")) { Task { await restore(entry) } }
        } message: { entry in
            Text(String(localized: "“\(entry.name)” will return to its original folder in Drime. Recover the iPhone copy separately in Apple Photos."))
        }
    }

    private func row(_ entry: DrimeEntry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.type == "video" || entry.mime?.hasPrefix("video/") == true ? "video" : "photo")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading) {
                Text(verbatim: entry.name).lineLimit(2).truncationMode(.middle)
                if let bytes = entry.fileSize {
                    Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if restoring == entry.id {
                LoadingIndicator(diameter: 22)
            } else {
                Button(String(localized: "Restore")) { pending = entry }
                    .buttonStyle(.glass).disabled(restoring != nil || loading)
                    .accessibilityIdentifier("trash.restore")
            }
        }
    }

    private func load() async {
        guard !loading, restoring == nil, app.privateUnlocked else { return }
        entries = nil
        failed = false
        guard DrimeAPI.shared.isConnected else { return }
        loading = true
        defer { loading = false }
        do {
            let media = try await DrimeAPI.shared.trashedMedia()
            guard !Task.isCancelled, app.privateUnlocked else { return }
            entries = media
        } catch { failed = !Task.isCancelled }
    }

    private func restore(_ entry: DrimeEntry) async {
        guard app.privateUnlocked, restoring == nil, entries?.contains(entry) == true else { return }
        restoring = entry.id
        defer { restoring = nil }
        do {
            try await DrimeAPI.shared.restoreFromTrash(entry)
            entries?.removeAll { $0.id == entry.id }
            BackupEngine.shared.invalidateListing()
            app.toast(String(localized: "Restored to Drime"))
        } catch {
            app.toast(String(localized: "Couldn’t confirm the restore. Refresh Drime Trash and try again."))
        }
    }
}
