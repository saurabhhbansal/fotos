import SwiftUI

struct RootView: View {
    @State private var backupConsent = false
    @State private var index = PhotoIndex.shared
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @Namespace private var zoom
    @Environment(\.scenePhase) private var phase

    @State private var optimize = OptimizeStorage.shared

    var body: some View {
        @Bindable var app = app
        @Bindable var optimize = optimize
        // The system tab bar (iOS 26), like Photos: Library | Collections, Search as its own tab. Away from the newest
        // photos the bar minimizes to the Library circle and Years/Months/All sits inline next to it (bottom
        // accessory); at the newest end of "All" and in Collections the full bar shows.
        TabView(selection: $app.tab) {
            SwiftUI.Tab(String(localized: "Mediathek"), systemImage: "photo.on.rectangle.angled", value: Tab.library) {
                LibraryView()
                    .environment(\.zoomNamespace, zoom)
                    .overlay(alignment: .bottom) {
                        // Free Up Space, prepared in the background, offered above the bar (Settings → Optimize Automatically)
                        if optimize.showsCard, !app.selecting {
                            OptimizeCard().frame(maxWidth: 600).padding(.bottom, 8)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .animation(.snappy, value: optimize.showsCard)
                    .modifier(TabBarHidden(hidden: app.selecting))
            }
            SwiftUI.Tab(String(localized: "Sammlungen"), systemImage: "square.stack.fill", value: Tab.collections) {
                CollectionsView()
                    .environment(\.zoomNamespace, zoom)
                    .modifier(TabBarHidden(hidden: app.selecting || app.hideTabBar))   // Reorder hides the bar, like Photos
            }
            SwiftUI.Tab(value: Tab.search, role: .search) {
                SearchView()
            }
        }
        .tabBarMinimizeBehavior(app.tab == .library ? .onScrollUp : .never)
        .modifier(ScaleAccessory(shown: app.tab == .library && !app.selecting && !(app.scale == .all && app.libraryAtBottom)))
        .springLoadingBehavior(.enabled)   // hold a dragged photo over a tab to switch to it (UITabBar's own)
        .overlay(alignment: .bottom) {
            // selection replaces the tab bar (the bar itself hides through TabBarHidden)
            if app.selecting, app.tab != .search {
                SelectionBar().padding(.horizontal, 22).frame(maxWidth: 600)
                    .padding(.bottom, 38)
                    .ignoresSafeArea(.container, edges: .bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background(Color.appBackground.ignoresSafeArea())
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
                    let all = timeline.allLoaded
                    #if DEBUG
                    if id == "latest", !all.isEmpty { app.open(all, at: all.count - 1); return }   // simulator smoke test
                    #endif
                    if let i = all.firstIndex(where: { $0.id == id }) { app.open(all, at: i) }
                    else if let dto = try? await ImmichClient.shared.asset(id) { app.open([dto.asset], at: 0) }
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

/// Hides the system tab bar while selecting (the selection bar takes its place) or reordering Collections.
private struct TabBarHidden: ViewModifier {
    let hidden: Bool
    func body(content: Content) -> some View {
        content.toolbarVisibility(hidden ? .hidden : .visible, for: .tabBar)
    }
}

/// Years / Months / All as the tab view's bottom accessory: inline next to the minimized Library circle, above
/// the bar when it is expanded – the system places and morphs it, no hand-made second bar.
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
    @Namespace private var sel
    var body: some View {
        HStack(spacing: 0) {
            ForEach(LibraryScale.allCases) { s in
                Button {
                    // wie Apple: „Alle“ erneut antippen springt zum Neuesten ganz unten
                    if s == .all && app.scale == .all { NotificationCenter.default.post(name: .scrollToNewest, object: nil) }
                    withAnimation(.snappy(duration: 0.25)) { app.scale = s }
                } label: {
                    Text(L(s.rawValue))
                        .font(.system(size: 17, weight: .regular))   // Photos does not bold the selected one
                        .foregroundStyle(.primary)
                        .lineLimit(1).minimumScaleFactor(0.7)
                        // Text mit Innenabstand IN der Zelle: so passt das fette „Months“ immer in die Markierung
                        // (vorher füllte der Text die ganze Zelle, die Markierung war 4 pt schmaler – GitHub #44)
                        .padding(.horizontal, 10)
                        // minWidth 0: alle drei gleich breit (GitHub #37)
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 42)
                        .background {
                            if app.scale == s {
                                Capsule().fill(Color.selectionFill)
                                    .matchedGeometryEffect(id: "sel", in: sel)
                                    .padding(.vertical, 4).padding(.horizontal, 2)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 3)
        .frame(height: 48)
    }
}

extension Color {
    /// Selected tab / scale: a darker capsule inside the glass in dark mode (as in Photos), a light one in light mode.
    static let selectionFill = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor.black.withAlphaComponent(0.32)
                                                                               : UIColor.black.withAlphaComponent(0.08) })
}

/// Kleine Glas-Kapsel oben, solange etwas vorbereitet wird (Teilen, Sichern …).
struct BusyBadge: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        if let text = app.busy {
            HStack(spacing: 10) {
                ProgressView().tint(.white)
                Text(text).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
            }
            .padding(.horizontal, 18).frame(height: 44)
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
