import SwiftUI

struct RootView: View {
    #if DEBUG && targetEnvironment(simulator)
    @State private var sampleAlbum = false
    @State private var sampleClips = false
    #endif
    @State private var backupConsent = false
    @State private var index = PhotoIndex.shared
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @Namespace private var zoom
    @Environment(\.scenePhase) private var phase

    @State private var optimize = OptimizeStorage.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var systemTabBar: Visibility {
        app.selecting || app.hideTabBar ? .hidden : .visible
    }

    private var browsingLibrary: Bool { !app.outsideLibrary && !app.selecting && !app.hideTabBar }
    private var showScale: Bool {
        browsingLibrary && (app.scale != .all || !app.libraryShowsTabs)
    }

    @State private var compact = false
    /// Search asked for from our bar: the system tab bar shows first, then its Search tab is selected – iOS only
    /// expands its search field for a selection made while that bar is on screen.
    @State private var searchHandoff = false

    /// Our bar is only on screen while folded (Years/Months/All); at rest the Library shows the system tab bar.
    private var ownBar: Bool { browsingLibrary && compact && !searchHandoff }

    private func openSearch() {
        guard browsingLibrary && compact else { app.showSearch = true; return }
        guard !searchHandoff else { return }
        searchHandoff = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            app.showSearch = true
            try? await Task.sleep(for: .milliseconds(100))
            searchHandoff = false
        }
    }

    /// Fold while the scroll is still moving (the morph follows `showScale` at once, not when scrolling stops).
    private func updateLibraryBar() {
        let target = showScale
        guard target != compact else { return }
        guard browsingLibrary, !reduceMotion else { compact = target; return }
        withAnimation(.smooth(duration: target ? 0.24 : 0.18)) { compact = target }
    }

    /// The tab bar's selection: Search is a tab of its own, Library/Collections are the app's `tab`.
    private var rootTab: Binding<RootTab> {
        Binding(get: { app.showSearch ? .search : (app.tab == .library ? .library : .collections) },
                set: { v in
                    switch v {
                    case .search: openSearch()
                    case .library:
                        if app.tab == .library && !app.showSearch { app.goToNewest() }
                        selectBrowserTab(.library)
                    case .collections:
                        if app.tab == .collections && !app.showSearch {
                            NotificationCenter.default.post(name: .collectionsReselected, object: nil)
                        }
                        selectBrowserTab(.collections)
                    }
                })
    }

    private func selectBrowserTab(_ tab: Tab) {
        guard app.showSearch else { app.tab = tab; return }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.26)) {
            app.showSearch = false
            app.tab = tab
        }
    }

    var body: some View {
        @Bindable var app = app
        @Bindable var optimize = optimize
        TabView(selection: rootTab) {
            SwiftUI.Tab(String(localized: "Mediathek"), systemImage: "photo.on.rectangle.angled", value: RootTab.library) {
                LibraryView()
                    .environment(\.zoomNamespace, zoom)
                    .toolbar(ownBar ? .hidden : systemTabBar, for: .tabBar)
            }
            .accessibilityIdentifier("tabs.library")
            SwiftUI.Tab(String(localized: "Sammlungen"), systemImage: "square.stack.fill", value: RootTab.collections) {
                CollectionsView()
                    .environment(\.zoomNamespace, zoom)
                    .toolbar(systemTabBar, for: .tabBar)
            }
            .accessibilityIdentifier("tabs.collections")
            SwiftUI.Tab(value: RootTab.search, role: .search) {
                SearchView()
            }
            .accessibilityIdentifier("tabs.search")
        }
        .tabViewSearchActivation(.searchTabSelection)
        .tabBarMinimizeBehavior(.never)
        .overlay(alignment: .bottom) {
            // At rest the Library shows the system tab bar, exactly as Collections does. Scrolling into older photos
            // folds it into Library · Years/Months/All · Search, which the system has no bar for; back at the newest
            // photos the system bar returns.
            LibraryScaleBar(compact: compact, selection: rootTab)
                .padding(.bottom, 21)
                .frame(maxWidth: 600, maxHeight: .infinity, alignment: .bottom)
                .ignoresSafeArea(.container, edges: .bottom)
                .opacity(ownBar ? 1 : 0)
                .allowsHitTesting(ownBar)
                .accessibilityHidden(!ownBar)
        }
        .onChange(of: showScale, initial: true) { updateLibraryBar() }
        .overlay(alignment: .bottom) {
            if !app.showSearch && !app.hideTabBar {
                if app.selecting {
                    SelectionBar().frame(maxWidth: 600)
                        .padding(.horizontal, 22).padding(.bottom, 4)
                        .transition(.blurReplace)
                } else if app.tab == .library && optimize.showsCard && !showScale {
                    OptimizeCard().frame(maxWidth: 600)
                        .padding(.bottom, 92)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .sheet(isPresented: $optimize.reviewing) { OptimizeReview() }
        .overlay(alignment: .top) { VStack { BusyBadge(); ToastBadge() } }
        .actionSheets($app.sheet)
        .sheet(isPresented: $app.showSettings) { SettingsView() }
        #if DEBUG && targetEnvironment(simulator)
        .sheet(isPresented: $sampleAlbum) { NewSharedAlbumSheet() }
        .sheet(isPresented: $sampleClips) { NavigationStack { ClipsPage() } }
        #endif
        .sheet(isPresented: Binding(get: { backupConsent }, set: { if !$0 { backupConsent = false } })) { BackupConsentView() }
        .task {
            PhotoIndex.shared.start()
            await timeline.showCached()
            Task { await ImmichClient.shared.prepareVideo() }
            var reloaded = false
            if let me = try? await ImmichClient.shared.me() {
                app.userID = me.id; app.userName = me.name; reloaded = await timeline.setUser(me.id)
            }
            if !reloaded { await timeline.reload() }
            #if DEBUG && targetEnvironment(simulator)
            if let sample = ProcessInfo.processInfo.environment["HR_VIEWER_SAMPLE"] {
                await index.settled()
                let item = sample == "cloud" ? index.item(PhotoIndex.cloudID(-1))
                    : index.items.values.first { $0.asset.isVideo && $0.asset.ratio < 0.6 }
                if let item, !item.asset.isHidden { app.open([item.asset], at: 0) }
            }
            // the pages of album sharing, with a made-up Drime behind them
            if let page = ProcessInfo.processInfo.environment["HR_ALBUM_SHARE"] {
                await index.settled()
                SharedAlbums.shared.sample(linked: page == "linked")
                if page == "new" { sampleAlbum = true }
                else if page == "clips" {
                    // a video first; found to be a clip it leaves the library for its own page
                    let id = PhotoIndex.cloudID(-2)
                    Ledger.shared.updateExtra(id) { $0.motion = nil }
                    index.rebuild(); await index.settled()
                    let before = index.item(id) != nil && index.clips[id] == nil
                    Ledger.shared.updateExtra(id) { $0.motion = true }
                    index.rebuild(); await index.settled()
                    if before, index.item(id) == nil { sampleClips = true }
                }
                else { app.sheet = .shareAlbum(AlbumRef(id: "sample-album", name: "Summer"), Array(index.items.keys.prefix(6))) }
            }
            #endif
            #if DEBUG
            if ProcessInfo.processInfo.environment["FOTOS_BACKUP_NOW"] != nil, BackupEngine.shared.needsConsent { BackupEngine.shared.consent(true) }
            #endif
            if BackupEngine.shared.needsConsent { backupConsent = true }
            LongWork.shared.returned()
            LocalPending.shared.timeline = timeline
            LibraryWatcher.shared.start()
            LocalPending.shared.refresh()
            BackupEngine.shared.runIfDue()
            Task { await resumeHiding() }
            DrimeConnection.shared.refresh()   // tells the share extension too
            Task { await ShareInboxSender.shared.send() }
            OfflineSync.shared.timeline = timeline
            // Widgets füllen, wenn die Zeitleiste steht (leise im Hintergrund)
            Task {
                try? await Task.sleep(for: .seconds(12))
                await timeline.saveLaunchSnapshot(columns: app.columns)   // also when iOS ends the app without notice
                await WidgetFeeder.update(timeline: timeline)
                TrashStore.shared.prefetch()   // there when Recently Deleted opens
            }
            OfflineSync.shared.kick()
            fillSmallPictures()
            VisionIndexer.shared.kick()
            AgentCenter.appeared { app.toast($0) }
            #if DEBUG
            if ProcessInfo.processInfo.environment["FOTOS_BACKUP_NOW"] != nil { BackupEngine.shared.start() }
            if let d = ProcessInfo.processInfo.environment["FOTOS_BACKUP_DEMO"] { BackupEngine.shared.demo(d) }
            #endif
        }
        // Photos or Drime changed (new photo, edit, backup, freed items) → the timeline picks up what differs
        .onChange(of: index.version) {
            AgentCenter.libraryChanged()
            VisionIndexer.shared.kick()   // also without a Drime account
            fillSmallPictures()
            guard !app.userID.isEmpty else { return }
            Task {
                await timeline.reload(); LocalPending.shared.refresh()
                // what was deleted or hidden must not be in the first frame of the next start
                await timeline.saveLaunchSnapshot(columns: app.columns)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)) { _ in
            let engine = BackupEngine.shared
            if engine.chargingOnly, !engine.waitingForPower, phase == .active, engine.enabled, !engine.needsConsent {
                engine.start()
            }
        }
        .onChange(of: app.tab) { app.endSelection() }
        .onChange(of: perfScreen, initial: true) { _, s in PerfLog.setScreen(s) }
        .onChange(of: phase) { _, p in
            // before iOS takes the picture for the app switcher; stays until the app is in front again
            if p == .active { PrivacyShield.hide() } else if app.privateUnlocked { PrivacyShield.show() }
            // erst nachladen, wenn das Konto feststeht (beim Start erledigt das .task)
            if p == .active { PhotoIndex.shared.start(); VisionIndexer.shared.kick(); fillSmallPictures(); AgentCenter.appeared { app.toast($0) } }
            if p == .active { LongWork.shared.returned() }
            if p == .active { DrimeConnection.shared.refresh(); Task { await ShareInboxSender.shared.send() } }
            if p == .active, !app.userID.isEmpty {
                LibraryWatcher.shared.start(); LocalPending.shared.refresh()
                HiddenSync.refresh(); Task { await PrivateHide.retryEdits(); await PhotoParts.tidy(); await resumeHiding() }
                BackupEngine.shared.runIfDue(); Task { await timeline.reload(); OfflineSync.shared.kick() }
            }
            // wie Fotos: geschützte Alben sperren sich wieder, sobald die App in den Hintergrund geht
            guard p == .background else { return }
            BackupEngine.shared.schedule()
            VisionIndexer.shared.schedule()
            Notices.remind()
            WorkStatus.publish()
            AgentCenter.left()
            CLIPEncoder.shared?.unloadText()
            if !(LongWork.shared.granted && OfflineSync.shared.fetchingLarge) { OfflineSync.shared.stop() }
            Task { await timeline.saveLaunchSnapshot(columns: app.columns) }
            Task { await MemoryNotifications.schedule(timeline: timeline); await WidgetFeeder.update(timeline: timeline) }
            // Locked again: whatever was opened from a protected album goes too (slideshow, sheets, a memory made of it)
            if app.privateUnlocked { app.sheet = nil; app.memory = nil; app.endSelection() }
            app.privateUnlocked = false
            if app.viewer?.assets.contains(where: { $0.isHidden || $0.trashedAt != nil }) == true { app.viewer = nil }
        }
        .fullScreenCover(item: $app.viewer) { req in
            // ohne Apples Zoom-Übergang: der verkleinerte das Raster dahinter (weiße Ränder, GitHub #63);
            // das Foto fliegt selbst aus seiner Kachel bzw. die Ansicht blendet ein
            ViewerView(assets: req.assets, start: req.index, from: req.from)
                .preferredColorScheme(.dark)   // Fotos-Ansicht und Editor bleiben auch im hellen Modus dunkel
                // durchsichtig: beim Wischen nach unten scheint das Raster durch, wie in Fotos (GitHub #63);
                // den schwarzen Grund zeichnet der Viewer selbst und blendet ihn beim Ziehen aus
                .presentationBackground(.clear)
        }

        // Tippen aufs Widget: homeroll://memory/<id> bzw. homeroll://asset/<id>
        .onOpenURL { open($0) }
        .onReceive(NotificationCenter.default.publisher(for: .openFotosURL)) { n in if let u = n.object as? URL { open(u) } }
        .fullScreenCover(item: $app.memory) { m in
            // grows out of the card that was tapped
            MemoryPlayer(memory: m).preferredColorScheme(.dark).grown(from: MemoryZoom.source(m), in: zoom)
        }
    }

    /// Hidden photos that are still in Apple's Photos go on leaving it.
    private func resumeHiding() async {
        await PrivateHide.resume { app.toast(String(localized: "\($0) hidden photos are leaving iPhone Photos. iOS will ask you: tap Delete.")) }
    }

    /// The tiny pictures the grid shows in the first frame of a tile: draw those still missing, newest first.
    private func fillSmallPictures() {
        guard index.ready else { return }
        let months = index.months, items = index.items, shared = index.sharedItems, clips = index.clips
        MicroThumbs.shared.fill {
            var ids: [String] = []
            for m in months.keys.sorted(by: >) { ids += (months[m] ?? []).reversed() }
            return (ids, Set(items.keys).union(shared.keys).union(clips.keys))
        }
    }

    private func open(_ url: URL) {
            guard url.scheme == "homeroll", let id = url.pathComponents.dropFirst().first else { return }
            app.viewer = nil; app.showSearch = false
            // status widget and Live Activity
            if url.host == "backup" { app.tab = .library; app.showBackup = true; return }
            if url.host == "album" || url.host == "person" {
                let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "name" }?.value ?? ""
                app.tab = .collections
                Task {
                    var title = name
                    if url.host == "album", title.isEmpty { title = (try? await ImmichClient.shared.albums())?.first { $0.id == id }?.albumName ?? "" }
                    app.pendingRoute = url.host == "album" ? .album(AlbumRef(id: id, name: title)) : .person(PersonRef(id: id, name: title))
                }
                return
            }
            if url.host == "memory", let m = MemoryCenter.shared.items.first(where: { $0.id == id }) { app.memory = m }
            else if url.host == "asset" {
                // wie Apple: Foto direkt öffnen (mit den Nachbarn aus der Mediathek zum Weiterwischen)
                Task {
                    await timeline.loadAll()
                    // war schon ein Foto offen: erst schließen lassen, sonst bleibt die alte Einzelansicht stehen
                    try? await Task.sleep(for: .milliseconds(450))
                    guard index.item(id)?.asset.isHidden != true else { return }
                    let all = timeline.allLoaded.filter { !$0.isHidden && index.item($0.id)?.asset.isHidden != true }
                    #if DEBUG
                    if id == "latest", !all.isEmpty { app.open(all, at: all.count - 1); return }   // simulator smoke test
                    #endif
                    if let i = all.firstIndex(where: { $0.id == id }) { app.open(all, at: i) }
                    else if let dto = try? await ImmichClient.shared.asset(id), !dto.asset.isHidden { app.open([dto.asset], at: 0) }
                }
            }
    }
}

extension RootView {
    /// Für das Leistungsprotokoll: wo man gerade ist.
    private var perfScreen: String {
        if app.viewer != nil { return "Viewer" }
        if app.showSearch { return "Search" }
        if app.memory != nil { return "Memory" }
        if app.tab == .collections { return "Collections" }
        return app.scale == .all ? "Library, \(app.columns) columns" : "Library \(L(app.scale.rawValue))"
    }
}

/// Kleine Glas-Kapsel oben, solange etwas vorbereitet wird (Teilen, Sichern …).
struct BusyBadge: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        if let text = app.busy {
            VStack(spacing: 6) {
                Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    .lineLimit(1).minimumScaleFactor(0.75)
                LoadingIndicator().tint(.white)
            }
            .padding(.horizontal, 24).padding(.vertical, 12)
            .glassEffect(.regular.tint(.black.opacity(0.45)), in: .capsule)   // auf hellen Fotos lesbar
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}


extension Notification.Name {
    static let notFeaturedChanged = Notification.Name("notFeaturedChanged")
    static let scrollToNewest = Notification.Name("scrollToNewest")
    /// The selected scale (object: LibraryScale) was tapped again
    static let scaleReselected = Notification.Name("scaleReselected")
    /// The Collections tab was tapped while it was selected
    static let collectionsReselected = Notification.Name("collectionsReselected")
    static let openFotosURL = Notification.Name("openFotosURL")
    static let personThumbChanged = Notification.Name("personThumbChanged")
}


enum RootTab: Hashable { case library, collections, search }

/// The resting tabs belong to TabView. During the fold the Library half
/// contracts to its icon and the Collections half widens into the native picker.
private struct LibraryScaleBar: View {
    let compact: Bool
    @Binding var selection: RootTab
    @Environment(AppModel.self) private var app
    @Namespace private var glass
    @Namespace private var pillSpace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The tab under the selection pill: like Photos, the pill slides to Collections before the screen changes.
    @State private var highlighted: RootTab = .library
    private var height: CGFloat { compact ? 48 : 62 }
    private let tabWidth: CGFloat = 95

    var body: some View {
        @Bindable var app = app
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 0) {
                ZStack {
                    if compact {
                        Button { app.goToNewest() } label: {
                            tabLabel("photo.on.rectangle.angled", title: nil)
                                .frame(width: height, height: height).contentShape(.circle)
                        }
                        .accessibilityLabel(String(localized: "Mediathek"))
                        .accessibilityIdentifier("library.newest")
                        .contextMenu {
                            Button(String(localized: "Sammlungen"), systemImage: "square.stack.fill") {
                                selection = .collections
                            }
                        }
                    } else {
                        Button { selection = .library } label: {
                            tabLabel("photo.on.rectangle.angled", title: String(localized: "Mediathek"))
                                .frame(width: tabWidth, height: height).contentShape(.capsule)
                                .background { pill(.library) }
                        }
                        .accessibilityLabel(String(localized: "Mediathek"))
                        .accessibilityIdentifier("tabs.library")
                        .accessibilityAddTraits(.isSelected)
                    }
                }
                .foregroundStyle(compact || highlighted == .library ? Color.accentColor : Color.primary)
                .frame(width: compact ? height : tabWidth, height: height)
                .glassEffect(.regular.interactive(), in: .capsule)
                .glassEffectID("library", in: glass)
                .glassEffectUnion(id: compact ? nil : "tabs", namespace: glass)

                ZStack {
                    if compact {
                        // only the place: the control lies above the bar's glass (glass cannot show other glass
                        // of the same container through, and its lens must be able to leave the bar)
                        Color.clear
                            .anchorPreference(key: ScaleFrame.self, value: .bounds) { $0 }
                    } else {
                        Button { slide(to: .collections) } label: {
                            tabLabel("square.stack.fill", title: String(localized: "Sammlungen"))
                                .frame(width: tabWidth, height: height).contentShape(.capsule)
                                .background { pill(.collections) }
                        }
                        .foregroundStyle(highlighted == .collections ? Color.accentColor : Color.primary)
                        .accessibilityLabel(String(localized: "Sammlungen"))
                        .accessibilityIdentifier("tabs.collections")
                        .transition(.opacity)
                    }
                }
                .frame(width: compact ? nil : tabWidth, height: height)
                .glassEffect(.regular, in: .capsule)
                .glassEffectID("collections-scale", in: glass)
                .glassEffectUnion(id: compact ? nil : "tabs", namespace: glass)
                .padding(.leading, compact ? 14 : 0)

                Spacer(minLength: 14).frame(maxWidth: compact ? 14 : .infinity)
                ZStack {
                    if compact {
                        Button { selection = .search } label: {
                            Image(systemName: "magnifyingglass")
                                .frame(width: height, height: height).contentShape(.circle)
                        }
                        .accessibilityLabel(String(localized: "Suchen"))
                        .accessibilityIdentifier("library.search")
                    } else {
                        Button { selection = .search } label: {
                            Image(systemName: "magnifyingglass")
                                .frame(width: height, height: height).contentShape(.circle)
                        }
                        .accessibilityLabel(String(localized: "Suchen"))
                        .accessibilityIdentifier("tabs.search")
                    }
                }
                .font(.system(size: 23, weight: .medium))
                .frame(width: height, height: height)
                .glassEffect(.regular.interactive(), in: .circle)
                .glassEffectID("search", in: glass)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, compact ? 28 : 21)
            .frame(height: 62)
        }
        .overlayPreferenceValue(ScaleFrame.self) { anchor in
            GeometryReader { g in
                if compact, let anchor {
                    let r = g[anchor]
                    ScaleSegments(scale: $app.scale)
                        .frame(width: r.width, height: r.height)
                        .offset(x: r.minX, y: r.minY)
                        .transition(.opacity)
                }
            }
        }
        .onChange(of: selection) { _, tab in
            if tab == .library { highlighted = .library }   // back in the Library: the pill rests on it again
        }
    }

    @ViewBuilder private func pill(_ tab: RootTab) -> some View {
        if highlighted == tab {
            Capsule().fill(.primary.opacity(0.12)).padding(4)
                .matchedGeometryEffect(id: "pill", in: pillSpace)
        }
    }

    /// The pill travels first, then the tab changes underneath – the same bar, not a swap to another one.
    private func slide(to tab: RootTab) {
        Haptics.selection()
        guard !reduceMotion else { selection = tab; return }
        withAnimation(.snappy(duration: 0.2)) { highlighted = tab }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(160))
            selection = tab
        }
    }

    private func tabLabel(_ symbol: String, title: String?) -> some View {
        VStack(spacing: 2) {
            Image(systemName: symbol).font(.system(size: 22, weight: .medium))
            if let title { Text(title).font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.7) }
        }
    }
}

/// Where the bar leaves room for Years · Months · All
private struct ScaleFrame: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

/// Years · Months · All, behaving like the system tab bar's pill: at rest a flat pill in the bar; touched, it lifts off
/// as a glass lens larger than the bar, follows the finger and enlarges the word below it; let go, it settles there.
/// (The system's segmented control has this lens too, but always draws its own grey track, which cannot be removed
/// without losing the lens – inside the glass bar that looked like a bar in a bar.)
private struct ScaleSegments: View {
    @Binding var scale: LibraryScale
    @Environment(AppModel.self) private var app
    @GestureState private var finger: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let cases = LibraryScale.allCases

    var body: some View {
        GeometryReader { g in
            let size = g.size
            let held = finger != nil
            let x = center(size.width)
            ZStack {
                Capsule().fill(Color.primary.opacity(0.14))
                    .frame(width: segment(size.width) - 6, height: size.height - 6)
                    .position(x: x, y: size.height / 2)
                    .opacity(held ? 0 : 1)
                labels(size, buttons: true)
                    .mask { outside(size, x: x, held: held) }
                if held {
                    lens(size, x: x)
                        .transition(.scale(scale: 0.85, anchor: UnitPoint(x: x / max(size.width, 1), y: 0.5)).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.3), value: held)
            .animation(reduceMotion ? nil : .spring(duration: held ? 0.18 : 0.35, bounce: 0.2), value: x)
            .contentShape(Rectangle())
            .gesture(drag(size.width))
        }
        .onChange(of: under) { if finger != nil { Haptics.selection() } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.scale")
    }

    // MARK: Geometry

    private func segment(_ width: CGFloat) -> CGFloat { width / CGFloat(cases.count) }
    /// The scale below the finger, else the selected one. (`finger`: 0 … 1 across the control)
    private var under: LibraryScale { finger.map { at($0) } ?? scale }
    private func at(_ f: CGFloat) -> LibraryScale {
        cases[min(max(Int(f * CGFloat(cases.count)), 0), cases.count - 1)]
    }
    /// Middle of the pill: under the finger, but never past the ends
    private func center(_ width: CGFloat) -> CGFloat {
        let w = segment(width)
        if let finger { return min(max(finger * width, w / 2), width - w / 2) }
        return (CGFloat(cases.firstIndex(of: scale) ?? 0) + 0.5) * w
    }
    private func lensSize(_ size: CGSize) -> CGSize {
        reduceMotion ? CGSize(width: segment(size.width) - 6, height: size.height - 6)
            : CGSize(width: segment(size.width) + 16, height: size.height + 14)
    }

    // MARK: Parts

    private func labels(_ size: CGSize, buttons: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(cases) { s in
                Text(L(s.rawValue))
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .frame(width: segment(size.width), height: size.height)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L(s.rawValue))
                    .accessibilityAddTraits(s == scale ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { choose(s) }
                    .accessibilityHidden(!buttons)
            }
        }
    }

    /// Everything but the lens (it shows its own, larger words).
    private func outside(_ size: CGSize, x: CGFloat, held: Bool) -> some View {
        let l = lensSize(size)
        return Rectangle()
            .overlay {
                Capsule().frame(width: l.width, height: l.height)
                    .position(x: x, y: size.height / 2)
                    .opacity(held ? 1 : 0)
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
    }

    private func lens(_ size: CGSize, x: CGFloat) -> some View {
        let l = lensSize(size)
        return ZStack {
            Color.clear
                .frame(width: l.width, height: l.height)
                .glassEffect(.clear.interactive(), in: .capsule)
                .overlay { Capsule().strokeBorder(.white.opacity(0.25), lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                .position(x: x, y: size.height / 2)
            labels(size, buttons: false)
                .scaleEffect(reduceMotion ? 1 : 1.16, anchor: UnitPoint(x: x / max(size.width, 1), y: 0.5))
                .mask { Capsule().frame(width: l.width, height: l.height).position(x: x, y: size.height / 2) }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: Touch

    private func drag(_ width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($finger) { v, f, _ in f = v.location.x / max(width, 1) }
            .onEnded { v in
                let s = at(v.location.x / max(width, 1))
                // back where it started after a detour is no tap on the selected one
                if s != scale || abs(v.translation.width) < 12 { choose(s) }
            }
    }

    private func choose(_ s: LibraryScale) {
        if s == scale { app.reselect(s) } else { scale = s }
    }
}
