import SwiftUI
import AVKit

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
                        ContentUnavailableView(String(localized: "No Hidden Photos"), systemImage: "eye.slash")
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

/// PhotoKit doesn't expose Recently Deleted. Keep the personal Drime trash outside the library index.
struct RecentlyDeletedAlbum: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [DrimeEntry]?
    @State private var preview: DrimeEntry?
    @State private var selecting = false
    @State private var selected = Set<Int64>()
    @State private var restoring = false
    @State private var loading = false
    @State private var failed = false

    var body: some View {
        Group {
            if failed {
                ContentUnavailableView {
                    Label(String(localized: "Couldn’t Load Drime Trash"), systemImage: "icloud.slash")
                } description: { EmptyView() } actions: {
                    Button(String(localized: "Try Again")) { Task { await load() } }
                        .buttonStyle(.glass)
                }
            } else if let entries {
                if entries.isEmpty {
                    status(String(localized: "No Recently Deleted Items"))
                } else {
                    grid(entries)
                }
            } else if !DrimeAPI.shared.isConnected && !TrashSample.enabled {
                status(String(localized: "Connect Drime"))
            } else {
                LoadingIndicator()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.appBackground)
        .navigationTitle(Category.trash.title)
        .navigationBarTitleDisplayMode(.large)
        .navigationBarBackButtonHidden()
        .toolbar {
            if entries?.isEmpty == false {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(selecting ? String(localized: "Abbrechen") : String(localized: "Auswählen")) {
                        selecting.toggle()
                        selected.removeAll()
                    }
                    .disabled(restoring || loading)
                    .accessibilityIdentifier("trash.select")
                }
            }
            if !selecting {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                        .accessibilityIdentifier("collection.close")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                recoverButton((entries ?? []).filter { selected.contains($0.id) })
                    .padding(.bottom, 8)
            }
        }
        .onChange(of: selecting) { _, active in app.hideTabBar = active }
        .onDisappear { if selecting { app.hideTabBar = false } }
        .fullScreenCover(item: $preview) { entry in
            if app.privateUnlocked {
                NavigationStack {
                    TrashMedia(entry: entry, preview: true)
                        .safeAreaInset(edge: .bottom) { recoverButton([entry]).padding(.vertical) }
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button(role: .close) { preview = nil }
                                    .disabled(restoring)
                            }
                        }
                }
                .interactiveDismissDisabled(restoring)
                .preferredColorScheme(.dark)
            }
        }
        .task(id: app.showSettings) {
            if app.showSettings {
                entries = nil
                selecting = false
                selected.removeAll()
            } else {
                await load()
            }
        }
    }

    private func status(_ title: String) -> some View {
        ContentUnavailableView {
            VStack(spacing: 12) {
                Image(systemName: "trash").font(.largeTitle).foregroundStyle(.secondary)
                Text(title).accessibilityIdentifier("trash.drime")
            }
        } description: { EmptyView() } actions: {
            if entries == nil {
                Button(String(localized: "Open Settings")) { app.showSettings = true }
                    .buttonStyle(.glass)
            }
        }
    }

    private func grid(_ items: [DrimeEntry]) -> some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 3), spacing: 2) {
                ForEach(items, id: \.id) { entry in
                    let checked = selected.contains(entry.id)
                    Button {
                        if !selecting { preview = entry }
                        else if checked { selected.remove(entry.id) }
                        else { selected.insert(entry.id) }
                    } label: {
                        Color.clear.aspectRatio(1, contentMode: .fit)
                            .overlay { TrashMedia(entry: entry, preview: false) }
                            .clipped()
                            .overlay(alignment: .topTrailing) {
                                if selecting {
                                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, Color.accentColor)
                                        .font(.title2).shadow(radius: 2).padding(6)
                                }
                            }
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(entry.trashVideo ? String(localized: "Video") : String(localized: "Foto"))
                    .accessibilityAddTraits(checked ? .isSelected : [])
                    .accessibilityIdentifier("trash.item")
                }
            }
            .padding(.bottom, selecting ? 0 : 74)
            .disabled(loading || restoring)
        }
        .scrollDisabled(restoring)
        .refreshable { await load() }
    }

    private func recoverButton(_ items: [DrimeEntry]) -> some View {
        TrashRecovery(count: items.count, restoring: restoring) {
            try await recover(items)
        }
        .disabled(items.isEmpty || restoring || loading)
    }

    private func load() async {
        guard !loading, !restoring, app.privateUnlocked else { return }
        failed = false
        #if DEBUG && targetEnvironment(simulator)
        if TrashSample.enabled {
            if entries == nil { entries = TrashSample.entries }
            return
        }
        #endif
        guard DrimeAPI.shared.isConnected else { entries = nil; return }
        loading = true
        defer { loading = false }
        do {
            let media = try await DrimeAPI.shared.trashedMedia()
            guard !Task.isCancelled, app.privateUnlocked else { return }
            entries = media
            selected.formIntersection(media.map(\.id))
            if media.isEmpty { selecting = false }
        } catch {
            if !Task.isCancelled {
                failed = true
                selecting = false
                selected.removeAll()
                entries = nil
            }
        }
    }

    private func recover(_ items: [DrimeEntry]) async throws {
        guard app.privateUnlocked, !restoring, !loading, !items.isEmpty,
              Set(items).isSubset(of: Set(entries ?? [])) else { return }
        restoring = true
        defer { restoring = false }
        if !TrashSample.enabled {
            try await DrimeAPI.shared.restoreFromTrash(items)
            BackupEngine.shared.invalidateListing()
        }
        guard app.privateUnlocked else { return }
        let ids = Set(items.map(\.id))
        entries?.removeAll { ids.contains($0.id) }
        preview = nil
        selecting = false
        selected.removeAll()
        app.toast(String(localized: "Restored to Drime"))
    }
}

private struct TrashRecovery: View {
    let count: Int
    let restoring: Bool
    let recover: () async throws -> Void
    @State private var confirming = false
    @State private var failed = false

    var body: some View {
        Button { confirming = true } label: {
            if restoring { LoadingIndicator(diameter: 22) }
            else { Text(count > 1 ? String(localized: "Recover \(count) Items") : String(localized: "Recover")) }
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .accessibilityIdentifier("trash.restore")
        .confirmationDialog(String(localized: "Recover to Drime?"), isPresented: $confirming, titleVisibility: .visible) {
            Button(String(localized: "Recover to Drime")) {
                Task {
                    do { try await recover() }
                    catch { failed = true }
                }
            }
            .accessibilityIdentifier("trash.confirm")
        }
        .alert(String(localized: "Couldn’t confirm the restore. Refresh Drime Trash and try again."), isPresented: $failed) {}
    }
}

private extension DrimeEntry {
    var trashVideo: Bool { type == "video" || mime?.hasPrefix("video/") == true }
}

/// Keep decoded pixels and players scoped to the unlocked view. Never populate OfflineStore or the originals cache.
private struct TrashMedia: View {
    let entry: DrimeEntry
    let preview: Bool
    @State private var image: UIImage?
    @State private var duration: Int?
    @State private var player: AVPlayer?
    @State private var finished = false

    var body: some View {
        Rectangle().fill(preview ? Color.black : Color(uiColor: .secondarySystemFill))
            .overlay {
                if let player {
                    VideoPlayer(player: player)
                } else if let image {
                    Image(uiImage: image).resizable().aspectRatio(contentMode: preview ? .fit : .fill)
                } else if !finished {
                    LoadingIndicator(diameter: 22)
                } else if preview {
                    ContentUnavailableView(String(localized: "Preview Unavailable"), systemImage: "icloud.slash")
                } else {
                    Image(systemName: entry.trashVideo ? "video" : "photo").foregroundStyle(.secondary)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !preview && entry.trashVideo {
                    Group {
                        if let duration { Text(Fmt.duration(duration)).monospacedDigit() }
                        else { Image(systemName: "video.fill") }
                    }
                    .font(.caption.weight(.semibold)).foregroundStyle(.white)
                    .shadow(radius: 2).padding(5)
                }
            }
            .task(id: entry) { await load() }
            .onDisappear { player?.pause() }
    }

    private func load() async {
        guard image == nil, player == nil else { return }
        finished = false
        defer { finished = true }
        #if DEBUG && targetEnvironment(simulator)
        if TrashSample.enabled {
            image = entry.id == -1 ? UIImage(contentsOfFile: "/tmp/hr-tall.png") ?? UIImage(systemName: "photo")
                                    : UIImage(systemName: "leaf.fill")
            return
        }
        #endif
        if entry.trashVideo {
            if !preview { image = await thumbnail() }
            guard !Task.isCancelled, let asset = MediaSource.shared.stream(entry.hash) else { return }
            if preview {
                guard (try? await asset.load(.isPlayable)) == true, !Task.isCancelled else {
                    image = await thumbnail()
                    return
                }
                let video = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                video.allowsExternalPlayback = false
                player = video
            } else {
                if let time = try? await asset.load(.duration), time.isNumeric, time.seconds > 0, time.seconds < 1e8 {
                    duration = Int(time.seconds * 1000)
                }
                guard !Task.isCancelled, image == nil else { return }
                let generator = AVAssetImageGenerator(asset: asset)
                generator.maximumSize = CGSize(width: 400, height: 400)
                generator.appliesPreferredTrackTransform = true
                if let frame = try? await generator.image(at: .zero).image {
                    image = UIImage(cgImage: frame)
                }
            }
        } else {
            if !preview { image = await thumbnail() }
            // Bound fallback downloads for entries without a usable server thumbnail.
            if image == nil, let bytes = entry.fileSize, bytes <= (preview ? 40 : 5) << 20,
               !Task.isCancelled, let data = try? await DrimeAPI.shared.data(entry.hash) {
                image = await Self.decode(data, edge: preview ? 2000 : 400)
            }
            if preview && image == nil { image = await thumbnail() }
        }
    }

    private func thumbnail() async -> UIImage? {
        guard let path = entry.thumbnailURL, !path.isEmpty, !Task.isCancelled,
              let data = try? await DrimeAPI.shared.thumbnail(path) else { return nil }
        return await Self.decode(data, edge: 400)
    }

    nonisolated private static func decode(_ data: Data, edge: CGFloat) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        return MediaSource.downscale(data, edge: edge)
    }
}

private enum TrashSample {
    #if DEBUG && targetEnvironment(simulator)
    static let enabled = ProcessInfo.processInfo.environment["HR_TEST_TRASH"] == "sample"
    static let entries = [-1, -2].map { id in
        DrimeEntry(id: Int64(id), name: "", type: "image", hash: "", parentId: nil, fileSize: nil,
                   fileHash: nil, mime: "image/png", capturedAt: nil, clientLastModified: nil,
                   createdAt: nil, thumbnailURL: nil)
    }
    #else
    static let enabled = false
    #endif
}
