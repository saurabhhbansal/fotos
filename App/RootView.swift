import SwiftUI

struct RootView: View {
    @State private var backupConsent = false
    @State private var index = PhotoIndex.shared
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @Namespace private var zoom
    @Environment(\.scenePhase) private var phase

    @State private var optimize = OptimizeStorage.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var compactLibrary: Bool {
        app.tab == .library && !app.showSearch && (app.scale != .all || !app.libraryShowsTabs)
    }

    /// The tab bar's selection: Search is a tab of its own, Library/Collections are the app's `tab`.
    private var rootTab: Binding<RootTab> {
        Binding(get: { app.showSearch ? .search : (app.tab == .library ? .library : .collections) },
                set: { v in
                    switch v {
                    case .search: app.showSearch = true
                    case .library:
                        if app.tab == .library && !app.showSearch { app.goToNewest() }
                        app.showSearch = false
                        app.tab = .library
                    case .collections: app.showSearch = false; app.tab = .collections
                    }
                })
    }

    var body: some View {
        @Bindable var app = app
        @Bindable var optimize = optimize
        // The system tab bar (iOS 26), like Photos: Library | Collections, Search as its own tab. Away from the newest
        // photos the bar minimizes to the Library circle and Years/Months/All sits inline next to it (bottom
        // accessory); at the newest end of "All" and in Collections the full bar shows. One bar, placed and morphed
        // by the system – no second hand-made bar over a hidden one.
        TabView(selection: rootTab) {
            SwiftUI.Tab(String(localized: "Mediathek"), systemImage: "photo.on.rectangle.angled", value: RootTab.library) {
                LibraryView()
                    .environment(\.zoomNamespace, zoom)
                    .overlay(alignment: .bottom) {
                        // Free Up Space, prepared in the background, offered above the bar (Settings → Optimize Automatically)
                        if optimize.showsCard, !app.selecting {
                            OptimizeCard().frame(maxWidth: 600).padding(.bottom, 8)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .animation(reduceMotion ? nil : .snappy, value: optimize.showsCard)
                    .modifier(TabBarHidden(hidden: app.selecting))
            }
            SwiftUI.Tab(String(localized: "Sammlungen"), systemImage: "square.stack.fill", value: RootTab.collections) {
                CollectionsView()
                    .environment(\.zoomNamespace, zoom)
                    .modifier(TabBarHidden(hidden: app.selecting || app.hideTabBar))   // Reorder hides the bar, like Photos
            }
            SwiftUI.Tab(value: RootTab.search, role: .search) {
                SearchView()
            }
        }
        .tabViewSearchActivation(.searchTabSelection)
        .tabBarMinimizeBehavior(app.tab == .library && !app.showSearch ? .onScrollUp : .never)
        .modifier(ScaleAccessory(shown: compactLibrary && !app.selecting))
        .springLoadingBehavior(.enabled)   // hold a dragged photo over a tab to switch to it (UITabBar's own)
        .overlay(alignment: .bottom) {
            // selection replaces the tab bar (the bar itself hides through TabBarHidden)
            if app.selecting, !app.showSearch, !app.hideTabBar {
                SelectionBar().frame(maxWidth: 600)
                    .padding(.horizontal, 22).padding(.bottom, 38)
                    .ignoresSafeArea(.container, edges: .bottom)
                    .transition(.blurReplace)
            }
        }
        .sheet(isPresented: $optimize.reviewing) { OptimizeReview() }
        .overlay(alignment: .top) { VStack { BusyBadge(); ToastBadge() } }
        .actionSheets($app.sheet)
        .sheet(isPresented: $app.showSettings) { SettingsView() }
        .sheet(isPresented: Binding(get: { backupConsent }, set: { if !$0 { backupConsent = false } })) { BackupConsentView() }
        .task {
            PhotoIndex.shared.start()
            if timeline.buckets.isEmpty { await timeline.showCached() }
            Task { await ImmichClient.shared.prepareVideo() }
            Task { await LockedFolder.lock() }   // falls die App mit offenem gesperrten Ordner beendet wurde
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
            #endif
            #if DEBUG
            if ProcessInfo.processInfo.environment["FOTOS_BACKUP_NOW"] != nil, BackupEngine.shared.needsConsent { BackupEngine.shared.consent(true) }
            #endif
            if BackupEngine.shared.needsConsent { backupConsent = true }
            LocalPending.shared.timeline = timeline
            LibraryWatcher.shared.start()
            LocalPending.shared.refresh()
            BackupEngine.shared.runIfDue()
            WidgetFeeder.syncAccess()
            OfflineSync.shared.timeline = timeline
            // Widgets füllen, wenn die Zeitleiste steht (leise im Hintergrund)
            Task { try? await Task.sleep(for: .seconds(12)); await WidgetFeeder.update(timeline: timeline) }
            OfflineSync.shared.kick()
            VisionIndexer.shared.kick()
            #if DEBUG
            if ProcessInfo.processInfo.environment["FOTOS_BACKUP_NOW"] != nil { BackupEngine.shared.start() }
            if let d = ProcessInfo.processInfo.environment["FOTOS_BACKUP_DEMO"] { BackupEngine.shared.demo(d) }
            #endif
        }
        // Photos or Drime changed (new photo, edit, backup, freed items) → the timeline picks up what differs
        .onChange(of: index.version) {
            VisionIndexer.shared.kick()   // also without a Drime account
            guard !app.userID.isEmpty else { return }
            Task { await timeline.reload(); LocalPending.shared.refresh() }
        }
        .onChange(of: app.tab) { app.endSelection() }
        .onChange(of: perfScreen, initial: true) { _, s in PerfLog.setScreen(s) }
        .onChange(of: phase) { _, p in
            // erst nachladen, wenn das Konto feststeht (beim Start erledigt das .task)
            if p == .active { PhotoIndex.shared.start(); VisionIndexer.shared.kick() }
            if p == .active, !app.userID.isEmpty {
                LibraryWatcher.shared.start(); LocalPending.shared.refresh()
                BackupEngine.shared.runIfDue(); Task { await timeline.reload(); OfflineSync.shared.kick() }
            }
            // wie Fotos: geschützte Alben sperren sich wieder, sobald die App in den Hintergrund geht
            guard p == .background else { return }
            BackupEngine.shared.schedule()
            VisionIndexer.shared.schedule()
            CLIPEncoder.shared?.unloadText()
            OfflineSync.shared.stop()
            Task { await MemoryNotifications.schedule(timeline: timeline); await WidgetFeeder.update(timeline: timeline) }
            app.privateUnlocked = false
            Task { await LockedFolder.lock() }   // Immich-Sitzung wieder sperren (GitHub #68)
            if app.viewer?.assets.contains(where: { $0.isHidden || $0.isLocked || $0.trashedAt != nil }) == true { app.viewer = nil }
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
        .fullScreenCover(item: $app.memory) { MemoryPlayer(memory: $0).preferredColorScheme(.dark) }
    }

    private func open(_ url: URL) {
            guard url.scheme == "homeroll", let id = url.pathComponents.dropFirst().first else { return }
            app.viewer = nil; app.showSearch = false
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
        if app.viewer != nil { return "Einzelansicht" }
        if app.showSearch { return "Suche" }
        if app.memory != nil { return "Rückblick" }
        if app.tab == .collections { return "Sammlungen" }
        return app.scale == .all ? "Mediathek \(app.columns) Spalten" : "Mediathek \(app.scale.rawValue)"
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
    static let openFotosURL = Notification.Name("openFotosURL")
    static let personThumbChanged = Notification.Name("personThumbChanged")
}


enum RootTab: Hashable { case library, collections, search }

/// Hides the system tab bar while selecting (the selection bar takes its place) or reordering Collections.
private struct TabBarHidden: ViewModifier {
    let hidden: Bool
    func body(content: Content) -> some View {
        content.toolbarVisibility(hidden ? .hidden : .visible, for: .tabBar)
    }
}

/// Years / Months / All as the tab view's bottom accessory: inline next to the minimized Library circle, above
/// the bar when it is expanded – the system places and morphs it.
private struct ScaleAccessory: ViewModifier {
    let shown: Bool
    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: shown) { ScaleSwitcher() }
        } else {
            content.tabViewBottomAccessory { if shown { ScaleSwitcher() } }
        }
    }
}

private struct ScaleSwitcher: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var sel
    /// Selected scale: a darker capsule inside the glass in dark mode (as in Photos), a light one in light mode.
    private static let fill = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor.black.withAlphaComponent(0.32)
                                                                             : UIColor.black.withAlphaComponent(0.08) })
    var body: some View {
        HStack(spacing: 0) {
            ForEach(LibraryScale.allCases) { s in
                Button {
                    // like Photos: tapping "All" again jumps to the newest photos
                    if s == .all && app.scale == .all { app.goToNewest() }
                    else { withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { app.scale = s } }
                } label: {
                    Text(L(s.rawValue))
                        .font(.system(size: 17, weight: .regular))   // Photos does not bold the selected one
                        .foregroundStyle(.primary)
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .padding(.horizontal, 10)
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 42)
                        .background {
                            if app.scale == s {
                                Capsule().fill(Self.fill)
                                    .matchedGeometryEffect(id: "sel", in: sel)
                                    .padding(.vertical, 4).padding(.horizontal, 2)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(app.scale == s ? .isSelected : [])
                .accessibilityIdentifier("library.scale.\(s)")
            }
        }
        .padding(.horizontal, 3)
        .frame(height: 48)
    }
}
