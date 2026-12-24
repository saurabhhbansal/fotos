import SwiftUI
import AVKit

/// Only constructed inside LockGate. The app's own Hidden album (see PrivateHide): what is hidden here is in no other
/// place. Photos hidden in Apple's Photos are locked there and PhotoKit withholds them – the empty state says how to
/// bring them here.
struct HiddenAlbum: View {
    @State private var assets: [Asset]?
    @Environment(AppModel.self) private var app

    var body: some View {
        let index = PhotoIndex.shared
        Group {
            if assets?.isEmpty != true {
                // the same page while it loads: another one in between swapped title and buttons in the bar
                AssetGridScreen(title: Category.hidden.title, assets: assets ?? [], loading: assets == nil, hero: false, symbol: "eye.slash")
            } else {
                ZStack {
                    Color.appBackground.ignoresSafeArea()
                    ContentUnavailableView {
                        Label(String(localized: "No Hidden Photos"), systemImage: "eye.slash")
                    } description: {
                        Text(String(localized: "Photos hidden in Apple’s Photos stay locked there, out of reach of other apps. To keep them here instead, unhide them once in Apple’s Photos, then hide them in this app."))
                    }
                    .accessibilityIdentifier("hidden.status")
                }
                .modifier(PrivateAlbumHeader(title: Category.hidden.title))
            }
        }
        .safeAreaInset(edge: .bottom) { LeavingPhotos() }
        // there with the first frame, once the library has been read
        .onAppear { if assets == nil, index.ready { assets = index.hiddenIDs.compactMap { index.item($0)?.asset } } }
        .task(id: index.version) {
            await index.settled()
            guard !Task.isCancelled else { return }
            let now = index.hiddenIDs.compactMap { index.item($0)?.asset }
            if now != assets { assets = now }
        }
        .task {
            // not while the page slides in: with many photos the buttons of the page before stood there until it was done
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            // hidden here but still in Photos (Drime was out of reach, or iOS' prompt was declined): try again
            if HiddenSync.unreadable { app.toast(String(localized: "The list of hidden photos in Drime can’t be read. Photos hidden before the app was installed again may show in the library.")) }
            await PrivateHide.finishPending(auto: true)   // what stays, and why, stands at the bottom of the page
        }
    }
}

/// Hidden here but still in Apple's Photos: how far it is, how it ended, or how to go on.
private struct LeavingPhotos: View {
    @State private var open = false
    /// All have left: said for a moment
    @State private var said: Date?

    var body: some View {
        let p = PrivateHide.Progress.shared
        ZStack {
            if p.running || p.asked { progress(p) }
            else if p.waiting > 0 {
                if open { reasons(p.result?.report) } else {
                    Button(String(localized: "\(p.waiting) Still in iPhone Photos")) { withAnimation(.snappy) { open = true } }
                        .buttonStyle(.glass).padding(.bottom, 8)
                        .accessibilityIdentifier("hidden.left")
                }
            } else if let r = p.result, r.report.removed > 0, said != r.at, Date().timeIntervalSince(r.at) < 30 {
                Label(r.report.removed == 1 ? String(localized: "1 Item Has Left iPhone Photos") : String(localized: "\(r.report.removed) Items Have Left iPhone Photos"), systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium)).padding(.horizontal, 18).padding(.vertical, 12)
                    .glassEffect(.regular, in: .capsule).padding(.bottom, 8)
                    .accessibilityIdentifier("hidden.done")
                    .task { try? await Task.sleep(for: .seconds(6)); if !Task.isCancelled { withAnimation(.snappy) { said = r.at } } }
            }
        }
        .animation(.snappy, value: p.running || p.asked)
    }

    private func progress(_ p: PrivateHide.Progress) -> some View {
        VStack(spacing: 10) {
            Text(p.total == 0 ? String(localized: "Looking at What Is Left …")
                 : p.total == 1 ? String(localized: "Moving out of iPhone Photos")
                 : p.last ? String(localized: "\(p.total - p.done) take longer. The others are done.")
                 : String(localized: "Moving out of iPhone Photos: \(p.done) of \(p.total)")).font(.subheadline.weight(.medium)).monospacedDigit()
            ForEach(p.now) { d in
                HStack(spacing: 12) {
                    AssetThumb(id: d.id).frame(width: 36, height: 36).clipShape(.rect(cornerRadius: 7))
                    Text(verbatim: d.text).font(.footnote).frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                    if let part = d.part { Text(part, format: .percent.precision(.fractionLength(0))).font(.footnote.weight(.semibold)).monospacedDigit() }
                    else { ProgressView().controlSize(.small) }
                }
            }
            ProgressView(value: p.fraction).animation(.linear(duration: 1), value: p.fraction)
            Text(p.last || p.total < PrivateHide.large ? String(localized: "Large videos and originals in iCloud can take several minutes. You can use the app meanwhile. iOS asks at the end: tap Delete.")
                 : String(localized: "Keep the app open. iOS asks before photos are removed: tap Delete. They stay here and in Drime."))
                .font(.caption).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 18).padding(.vertical, 14)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .padding(.horizontal, 20).padding(.bottom, 8)
        .accessibilityElement(children: .combine).accessibilityIdentifier("hidden.progress")
    }

    /// On this page, not in a sheet: the page is behind Face ID.
    private func reasons(_ last: PrivateHide.Report?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(String(localized: "Still in iPhone Photos")).font(.headline)
                Spacer()
                Button(String(localized: "Close"), systemImage: "xmark.circle.fill") { withAnimation(.snappy) { open = false } }
                    .labelStyle(.iconOnly).foregroundStyle(.secondary)
            }
            if let last, let text = Self.ending(last) {
                Text(verbatim: text).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("hidden.result")
            }
            ForEach(PrivateHide.leftovers().prefix(4), id: \.reason) { g in
                HStack(spacing: 12) {
                    AssetThumb(id: g.ids[0]).frame(width: 40, height: 40).clipShape(.rect(cornerRadius: 7))
                    Text(verbatim: g.reason).font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
                    Text(g.ids.count.formatted()).font(.subheadline.weight(.semibold)).monospacedDigit().foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            // (stays open below the progress: how it ended is shown here)
            Button { Task { await PrivateHide.finishPending() } } label: { Text(String(localized: "Try Again")).frame(maxWidth: .infinity) }
                .buttonStyle(.glassProminent)
                .accessibilityIdentifier("hidden.again")
        }
        .padding(18)
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
        .padding(.horizontal, 16).padding(.bottom, 8)
    }

    private static func ending(_ r: PrivateHide.Report) -> String? {
        if r.declined { return String(localized: "You tapped Don’t Allow, so nothing was removed.") }
        if r.stopped { return String(localized: "Drime can’t be reached. It goes on by itself later.") }
        if r.postponed { return String(localized: "Ready. iOS asks when you tap Try Again.") }
        guard r.waiting > 0 else { return nil }
        return r.removed > 0 ? String(localized: "\(r.removed) left iPhone Photos just now. These couldn’t yet:") : String(localized: "Tried just now. These couldn’t leave yet:")
    }
}

/// PhotoKit doesn't expose Recently Deleted. Keep the personal Drime trash outside the library index.
struct RecentlyDeletedAlbum: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var phase
    @State private var filter: TrashFilter = .all
    @State private var info = false
    @State private var store = TrashStore.shared
    @State private var preview: DrimeEntry?
    @State private var selecting = false
    @State private var selected = Set<Int64>()
    @State private var busy = false

    private var entries: [DrimeEntry]? { store.visible }

    var body: some View {
        Group {
            if store.failed {
                ContentUnavailableView {
                    Label(String(localized: "Couldn’t Load Drime Trash"), systemImage: "icloud.slash")
                } description: { EmptyView() } actions: {
                    Button(String(localized: "Try Again")) { Task { await store.refresh() } }
                        .buttonStyle(.glass)
                }
            } else if let entries {
                if entries.isEmpty {
                    status(String(localized: "No Recently Deleted Items"))
                } else {
                    grid(filter.apply(entries))
                }
            } else if !DrimeAPI.shared.isConnected && !TrashSample.enabled {
                status(String(localized: "Connect Drime"))
            } else {
                LoadingIndicator()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.appBackground)
        .modifier(PrivateAlbumHeader(title: Category.trash.title, busy: busy || selecting))
        .toolbar { actions }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                Text(selectionTitle)
                    .font(.body.weight(.medium))
                    .padding(.horizontal, 16).frame(minHeight: 44)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, 8)
            }
        }
        .onChange(of: selecting) { _, active in app.hideTabBar = active }
        .onAppear { if selecting { app.hideTabBar = true } }
        .onDisappear {
            if selecting {
                app.hideTabBar = false
                selecting = false
                selected.removeAll()
            }
        }
        .fullScreenCover(item: $preview) { entry in
            if app.privateUnlocked {
                TrashPreview(close: { withoutAnimation { preview = nil } }) { leave in
                    NavigationStack {
                        TrashMedia(entry: entry, preview: true)
                            .safeAreaInset(edge: .bottom) { actionButton([entry]).padding(.vertical) }
                            .overlay { if phase != .active { Color.black.ignoresSafeArea() } }
                            .toolbar {
                                ToolbarItem(placement: .topBarTrailing) {
                                    Button(role: .close, action: leave).disabled(busy)
                                }
                            }
                    }
                }
                .interactiveDismissDisabled(busy)
                .preferredColorScheme(.dark)
                .presentationBackground(.clear)
            }
        }
        .task(id: app.showSettings) {
            if app.showSettings {
                selecting = false
                selected.removeAll()
            } else {
                // what is known shows at once; asking again waits until the page has slid in
                if store.visible != nil { try? await Task.sleep(for: .seconds(0.8)) }
                if !Task.isCancelled { await store.refresh() }
            }
        }
        .onChange(of: entries) { _, now in
            selected.formIntersection((now ?? []).map(\.id))
            if selecting, (now ?? []).isEmpty { selecting = false }
            if !store.loading, filter.apply(now ?? []).isEmpty { filter = .all }
        }
    }

    @ToolbarContentBuilder private var actions: some ToolbarContent {
        if let entries, !entries.isEmpty {
            if selecting {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    actionButton(entries.filter { selected.contains($0.id) }, menu: true)
                    Button(role: .close) {
                        selecting = false
                        selected.removeAll()
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("trash.cancel")
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker(String(localized: "Filter"), selection: $filter) {
                            Text(String(localized: "Alle")).tag(TrashFilter.all)
                            Text(String(localized: "Fotos")).tag(TrashFilter.photos)
                            Text(String(localized: "Videos")).tag(TrashFilter.videos)
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease")
                            .foregroundStyle(filter == .all ? Color.primary : Color.accentColor)
                    }
                    .accessibilityLabel(String(localized: "Filter"))
                    .accessibilityIdentifier("trash.filter")
                }
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Auswählen")) { selecting = true }
                        .disabled(filter.apply(entries).isEmpty)
                        .accessibilityIdentifier("trash.select")
                }
            }
        }
    }

    private var selectionTitle: String {
        let n = selected.count
        guard n > 0 else { return String(localized: "Objekte auswählen") }
        let videos = (entries ?? []).filter { selected.contains($0.id) && $0.trashVideo }.count
        if videos == 0 { return n == 1 ? String(localized: "1 Foto ausgewählt") : String(localized: "\(n) Fotos ausgewählt") }
        if videos == n { return n == 1 ? String(localized: "1 Video ausgewählt") : String(localized: "\(n) Videos ausgewählt") }
        return String(localized: "\(n) Objekte ausgewählt")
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
            HStack(spacing: 5) {
                Image(systemName: "trash")
                Text(items.count == 1 ? String(localized: "1 Objekt") : String(localized: "\(items.count) Objekte"))
                Button(String(localized: "Info"), systemImage: "info.circle") { info = true }
                    .labelStyle(.iconOnly)
                    .popover(isPresented: $info) {
                        Text(String(localized: "Recovered items return to their original folders in Drime."))
                            .font(.callout).padding().frame(maxWidth: 280)
                            .presentationCompactAdaptation(.popover)
                    }
                if store.loading { LoadingIndicator(diameter: 16) }   // more pages on their way
            }
            .font(.system(size: 13, weight: .medium))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.top, 2).padding(.bottom, 10)
            .disabled(busy)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 1), count: UIDevice.current.userInterfaceIdiom == .pad ? 6 : 3), spacing: 1) {
                ForEach(items, id: \.id) { entry in
                    TrashTile(entry: entry, checked: selected.contains(entry.id)) { tap(entry) }.equatable()
                }
            }
            .disabled(busy)
            if store.incomplete && !store.loading {
                Text(String(localized: "Not all items could be loaded. Pull down to try again."))
                    .font(.footnote).foregroundStyle(.secondary).padding()
            }
            Color.clear.frame(height: selecting ? 0 : 74)
        }
        .scrollDisabled(busy)
        .refreshable { await store.refresh() }
    }

    private func tap(_ entry: DrimeEntry) {
        if selecting {
            if selected.remove(entry.id) == nil { selected.insert(entry.id) }
        } else {
            // the page fades in by itself (`TrashPreview`), no sheet sliding up
            withoutAnimation { preview = entry }
        }
    }

    private func withoutAnimation(_ change: () -> Void) {
        var t = Transaction(animation: nil)
        t.disablesAnimations = true
        withTransaction(t, change)
    }

    private func actionButton(_ items: [DrimeEntry], menu: Bool = false) -> some View {
        TrashActions(items: items, menu: menu, busy: busy) { confirmed, permanent in
            try await perform(confirmed, permanent: permanent)
        } dismissFailure: {
            selecting = false
            selected.removeAll()
        }
        .disabled(items.isEmpty || busy)
    }

    private func perform(_ items: [DrimeEntry], permanent: Bool) async throws {
        guard app.privateUnlocked, !busy, !items.isEmpty,
              Set(items).isSubset(of: Set(entries ?? [])) else { return }
        busy = true
        defer { busy = false }
        if !TrashSample.enabled {
            let api = DrimeAPI.shared
            guard let account = store.account, account == api.accountSession else { throw DrimeError.notConnected }
            if permanent {
                try await api.permanentlyDeleteFromTrash(items, account: account) {
                    app.privateUnlocked && phase == .active && selecting && preview == nil &&
                        selected == Set(items.map(\.id))
                }
            } else {
                try await api.restoreFromTrash(items)
            }
            BackupEngine.shared.invalidateListing()
        }
        let ids = Set(items.map(\.id))
        withAnimation(.snappy) { store.remove(ids) }
        guard app.privateUnlocked else { return }
        Haptics.success()
        if filter.apply(entries ?? []).isEmpty { filter = .all }
        withoutAnimation { preview = nil }
        selecting = false
        selected.removeAll()
        if !permanent { app.toast(String(localized: "Restored to Drime")) }
    }
}

/// Fades in and out over the grid.
private struct TrashPreview<Content: View>: View {
    let close: () -> Void
    @ViewBuilder let content: (_ leave: @escaping () -> Void) -> Content
    @State private var shown = false

    var body: some View {
        content {
            withAnimation(.easeOut(duration: 0.18)) { shown = false } completion: { close() }
        }
        .scaleEffect(shown ? 1 : 0.96)
        // up to the edges: the bars of the page behind (its buttons, the tab bar) showed through
        .background { Color.black.ignoresSafeArea() }
        .opacity(shown ? 1 : 0)
        .onAppear { withAnimation(.easeOut(duration: 0.2)) { shown = true } }
    }
}

/// One tile; drawn again only when it changes, not with every tap of a selection.
private struct TrashTile: View, Equatable {
    let entry: DrimeEntry
    let checked: Bool
    let tap: () -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool { a.entry.id == b.entry.id && a.checked == b.checked }

    var body: some View {
        Button(action: tap) {
            Color.clear.aspectRatio(1, contentMode: .fit)
                .overlay { TrashMedia(entry: entry, preview: false, checked: checked) }
                .clipped()
                .overlay(alignment: .bottomTrailing) {
                    if checked {
                        Image(systemName: "checkmark.circle.fill")
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.accentColor)
                            .font(.system(size: 18)).background(.white, in: .circle)
                            .shadow(radius: 2).padding(5)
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

private struct TrashActions: View {
    let items: [DrimeEntry]
    let menu: Bool
    let busy: Bool
    let perform: ([DrimeEntry], Bool) async throws -> Void
    let dismissFailure: () -> Void
    @State private var confirming = false
    @State private var deleting: [DrimeEntry]?
    @State private var deleteFailed = false
    @State private var failed = false

    var body: some View {
        Group {
            if menu {
                Menu {
                    Button(String(localized: "Löschen"), systemImage: "trash", role: .destructive) { deleting = items }
                        .accessibilityIdentifier("trash.delete")
                    Button(String(localized: "Recover"), systemImage: "arrow.uturn.backward") { confirming = true }
                        .accessibilityIdentifier("trash.restore")
                } label: {
                    if busy { LoadingIndicator(diameter: 22) }
                    else { Image(systemName: "ellipsis") }
                }
                .accessibilityLabel(String(localized: "More"))
                .accessibilityIdentifier("trash.more")
            } else {
                Button { confirming = true } label: {
                    if busy { LoadingIndicator(diameter: 22) }
                    else { Text(String(localized: "Recover")) }
                }
                .buttonStyle(.glass)
                .controlSize(.large)
                .accessibilityIdentifier("trash.restore")
            }
        }
        .confirmationDialog(String(localized: "Recover to Drime?"), isPresented: $confirming, titleVisibility: .visible) {
            Button(String(localized: "Recover to Drime")) {
                Task {
                    do { try await perform(items, false) }
                    catch { Haptics.error(); failed = true }
                }
            }
            .accessibilityIdentifier("trash.confirm")
        }
        .confirmationDialog(String(localized: "Delete Permanently from Drime?"),
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { confirmed in
            Button(String(localized: "Delete Permanently from Drime"), role: .destructive) {
                Task {
                    do { try await perform(confirmed, true) }
                    catch { Haptics.error(); deleteFailed = true }
                }
            }
            .accessibilityIdentifier("trash.delete.confirm")
        } message: { _ in
            Text(String(localized: "These items can’t be recovered."))
        }
        .alert(String(localized: "Couldn’t confirm deletion. Refresh Drime Trash and try again."), isPresented: $deleteFailed) {
            Button("OK", action: dismissFailure)
        }
        .alert(String(localized: "Couldn’t confirm the restore. Refresh Drime Trash and try again."), isPresented: $failed) {
            Button("OK", action: dismissFailure)
        }
    }
}

private enum TrashFilter: Hashable {
    case all, photos, videos
    func apply(_ entries: [DrimeEntry]) -> [DrimeEntry] {
        switch self {
        case .all: entries
        case .photos: entries.filter { !$0.trashVideo }
        case .videos: entries.filter(\.trashVideo)
        }
    }
}

private extension DrimeEntry {
    var trashVideo: Bool { type == "video" || mime?.hasPrefix("video/") == true }
}

/// Keep decoded pixels and players scoped to the unlocked view. Never populate OfflineStore or the originals cache.
private struct TrashMedia: View {
    let entry: DrimeEntry
    let preview: Bool
    var checked = false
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
                        .overlay { if preview && !finished { LoadingIndicator(diameter: 22) } }
                } else if !finished {
                    if preview { LoadingIndicator(diameter: 22) }   // a grid full of them made scrolling stutter
                } else if preview {
                    ContentUnavailableView(String(localized: "Preview Unavailable"), systemImage: "icloud.slash")
                } else {
                    Image(systemName: entry.trashVideo ? "video" : "photo").foregroundStyle(.secondary)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !preview && !checked && entry.trashVideo {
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
        let store = TrashStore.shared
        // opened: the small picture at once, the large one when it is there
        if preview { image = store.images.object(forKey: NSNumber(value: entry.id)) } else {
            duration = store.durations[entry.id]
            if let known = store.images.object(forKey: NSNumber(value: entry.id)) {
                image = known
                if !entry.trashVideo || duration != nil { return }
            }
        }
        defer {
            if !preview {
                if let image { TrashStore.shared.images.setObject(image, forKey: NSNumber(value: entry.id)) }
                if let duration { TrashStore.shared.durations[entry.id] = duration }
            }
        }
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
            if !preview {
                if image == nil { image = await thumbnail() }
                // the length needs a stream of its own: only for tiles that stay on screen, after the pictures
                do {
                    try await Task.sleep(for: .milliseconds(500))
                    while store.measuring { try await Task.sleep(for: .milliseconds(300)) }   // one after the other
                } catch { return }
                store.measuring = true
            }
            defer { if !preview { store.measuring = false } }
            guard !Task.isCancelled, let asset = await MediaSource.shared.stream(entry.hash, filename: entry.name) else { return }
            if preview {
                guard (try? await asset.load(.isPlayable)) == true, !Task.isCancelled else {
                    if image == nil { image = await thumbnail() }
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
            if preview, let large = await TrashPhoto.load(entry, preview: true) { image = large }
            else if image == nil { image = await TrashPhoto.load(entry, preview: false) }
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

enum TrashSample {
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
