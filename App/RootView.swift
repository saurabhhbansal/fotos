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

    /// The system tab bar stays hidden behind our glass bar, except while Search opens and is open: its field lives in
    /// that bar, and hiding it from a tab that is no longer selected would hide the field and leave a lone keyboard.
    private var systemTabBar: Visibility { app.searchHandoff || app.showSearch ? .visible : .hidden }

    /// The tab bar's selection: Search is a tab of its own, Library/Collections are the app's `tab`.
    private var rootTab: Binding<RootTab> {
        Binding(get: { app.showSearch ? .search : (app.tab == .library ? .library : .collections) },
                set: { v in
                    switch v {
                    case .search: openSearch()
                    case .library:
                        if app.tab == .library && !app.showSearch { app.goToNewest() }
                        selectBrowserTab(.library)
                    case .collections: selectBrowserTab(.collections)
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
        // Keep the native Search tab and its token field. The two browsing tabs
        // share one glass bar outside TabView so scrolling never swaps toolbars.
        TabView(selection: rootTab) {
            SwiftUI.Tab(String(localized: "Mediathek"), systemImage: "photo.on.rectangle.angled", value: RootTab.library) {
                LibraryView()
                    .environment(\.zoomNamespace, zoom)
                    .toolbar(systemTabBar, for: .tabBar)
            }
            SwiftUI.Tab(String(localized: "Sammlungen"), systemImage: "square.stack.fill", value: RootTab.collections) {
                CollectionsView()
                    .environment(\.zoomNamespace, zoom)
                    .toolbar(systemTabBar, for: .tabBar)
            }
            SwiftUI.Tab(value: RootTab.search, role: .search) {
                SearchView()
            }
        }
        .tabViewSearchActivation(.searchTabSelection)
        .tabBarMinimizeBehavior(.never)
        .overlay(alignment: .bottom) {
            if !app.showSearch && !app.searchHandoff && !app.hideTabBar {
                if app.selecting {
                    SelectionBar().frame(maxWidth: 600)
                        .padding(.horizontal, 22).padding(.bottom, 4)
                        .transition(.blurReplace)
                } else {
                    VStack(spacing: 10) {
                        if app.tab == .library && optimize.showsCard {
                            OptimizeCard().transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                        LibraryScaleBar(selection: rootTab)
                    }
                    // Both layouts share a centerline 52 pt above the screen edge.
                    .padding(.bottom, 21)
                    .frame(maxWidth: 600, maxHeight: .infinity, alignment: .bottom)
                    .ignoresSafeArea(.container, edges: .bottom)
                    .animation(reduceMotion ? nil : .snappy, value: optimize.showsCard)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 12)))
                }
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
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)) { _ in
            let engine = BackupEngine.shared
            if engine.chargingOnly, !engine.waitingForPower, phase == .active, engine.enabled, !engine.needsConsent {
                engine.start()
            }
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

    /// From our glass bar: show the system tab bar in place of ours, wait until it stands still, then select the
    /// Search tab – iOS then expands its field and brings up the keyboard itself.
    private func openSearch() {
        guard !app.showSearch, !app.searchHandoff else { return }
        app.searchHandoff = true
        Task { @MainActor in
            await SearchFieldProbe.waitForSettledTabBar(minimum: .milliseconds(120))
            app.showSearch = true
            app.searchHandoff = false
        }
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

/// Collect both tab frames before publishing the drag destinations to UIKit.
private struct SpringLoad: ViewModifier {
    @Binding var hovering: Tab?
    @Environment(AppModel.self) private var app
    func body(content: Content) -> some View {
        content
            .onPreferenceChange(SpringFrames.self) { frames in SpringLoadWindow.shared.frames = frames }
            .background { SpringLoadWindow.Attach() }
            .onAppear {
                SpringLoadWindow.shared.onHover = { t in
                    hovering = t
                    guard let t else { return }
                    Task {
                        try? await Task.sleep(for: .milliseconds(600))
                        guard hovering == t, app.tab != t else { return }
                        UISelectionFeedbackGenerator().selectionChanged()
                        app.tab = t
                    }
                }
            }
    }
}

private struct SpringFrames: PreferenceKey {
    static let defaultValue: [Tab: CGRect] = [:]
    static func reduce(value: inout [Tab: CGRect], nextValue: () -> [Tab: CGRect]) { value.merge(nextValue()) { $1 } }
}

/// Ablegeziel am Fenster: UIKit nimmt es nur, wenn unter dem Finger kein anderes Ziel annimmt (Alben bleiben
/// Ziele). Liegt der Finger über einem Tab-Knopf, meldet es den Tab – abgelegt wird hier nie.
@MainActor
final class SpringLoadWindow: NSObject, UIDropInteractionDelegate {
    static let shared = SpringLoadWindow()
    var frames: [Tab: CGRect] = [:]
    var onHover: (Tab?) -> Void = { _ in }
    private weak var window: UIWindow?
    private var current: Tab?

    func attach(to w: UIWindow) {
        guard window !== w else { return }
        window = w
        w.addInteraction(UIDropInteraction(delegate: self))
    }
    private func report(_ t: Tab?) { guard t != current else { return }; current = t; onHover(t) }

    nonisolated func dropInteraction(_ i: UIDropInteraction, canHandle s: UIDropSession) -> Bool {
        MainActor.assumeIsolated { s.localDragSession != nil }
    }
    nonisolated func dropInteraction(_ i: UIDropInteraction, sessionDidUpdate s: UIDropSession) -> UIDropProposal {
        // UIDropProposal.init ist im neuen SDK auf den Main Actor beschränkt → hier drinnen erzeugen
        MainActor.assumeIsolated {
            if let w = window {
                let p = s.location(in: w)
                report(frames.first { $0.value.insetBy(dx: -8, dy: -8).contains(p) }?.key)
            }
            return UIDropProposal(operation: .cancel)
        }
    }
    nonisolated func dropInteraction(_ i: UIDropInteraction, sessionDidExit s: UIDropSession) { MainActor.assumeIsolated { report(nil) } }
    nonisolated func dropInteraction(_ i: UIDropInteraction, sessionDidEnd s: UIDropSession) { MainActor.assumeIsolated { report(nil) } }

    struct Attach: UIViewRepresentable {
        func makeUIView(context: Context) -> V { V() }
        func updateUIView(_ v: V, context: Context) {}
        final class V: UIView {
            override func didMoveToWindow() { super.didMoveToWindow(); if let window { SpringLoadWindow.shared.attach(to: window) } }
        }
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

/// The two leading surfaces form a single capsule at the newest row.
/// As the gap opens, Library contracts and the Collections surface widens
/// to hold the time scale. Only the labels change inside the glass.
private struct LibraryScaleBar: View {
    @Binding var selection: RootTab
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var glass
    @Namespace private var lens
    @Environment(\.layoutDirection) private var direction
    @State private var scaleWidth: CGFloat = 0
    @GestureState private var slidingScale: LibraryScale?
    @GestureState private var slidingTab: Tab?
    @GestureState private var tabTravel: CGFloat = 0
    @State private var swallowTapUntil = Date.distantPast
    @State private var hovering: Tab?

    /// Read here, not in RootView: the grid flips `libraryShowsTabs` while scrolling, and only this bar
    /// should re-render then – not the whole TabView with Library, Collections and Search.
    private var compact: Bool {
        app.tab == .library && !app.showSearch && (app.scale != .all || !app.libraryShowsTabs)
    }
    private var height: CGFloat { compact ? 48 : 62 }
    private let tabWidth: CGFloat = 95

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 0) {
                tabButton(.library, title: String(localized: "Mediathek"), symbol: "photo.on.rectangle.angled")
                    .contextMenu {
                        if compact {
                            Button(String(localized: "Sammlungen"), systemImage: "square.stack.fill") {
                                selection = .collections
                            }
                        }
                    }
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .glassEffectID("library", in: glass)
                    .glassEffectUnion(id: compact ? nil : "tabs", namespace: glass)

                ZStack {
                    if compact {
                        scaleButtons
                    } else {
                        tabButton(.collections, title: String(localized: "Sammlungen"), symbol: "square.stack.fill")
                    }
                }
                .frame(width: compact ? nil : tabWidth)
                .frame(height: height)
                .glassEffect(.regular.interactive(), in: .capsule)
                .glassEffectID("collections-scale", in: glass)
                .glassEffectUnion(id: compact ? nil : "tabs", namespace: glass)
                .padding(.leading, compact ? 14 : 0)

                Spacer(minLength: 14).frame(maxWidth: compact ? 14 : .infinity)

                Button { selection = .search } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 23, weight: .medium))
                        .frame(width: height, height: height)
                        .contentShape(.circle)
                }
                .accessibilityLabel(String(localized: "Suchen"))
                .accessibilityIdentifier("tabs.search")
                .glassEffect(.regular.interactive(), in: .circle)
                .glassEffectID("search", in: glass)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, compact ? 28 : 21)
            .frame(height: 62)
        }
        .animation(reduceMotion ? nil : .smooth(duration: compact ? 0.24 : 0.18), value: compact)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: slidingTab ?? app.tab)
        .modifier(SpringLoad(hovering: $hovering))
        .onDisappear {
            SpringLoadWindow.shared.frames.removeAll()
            SpringLoadWindow.shared.onHover = { _ in }
            hovering = nil
        }
    }

    private func tabButton(_ tab: Tab, title: String, symbol: String) -> some View {
        let selected = (slidingTab ?? app.tab) == tab
        func displacement(_ drag: DragGesture.Value, predict: Bool = false) -> CGFloat {
            let translation = predict ? drag.predictedEndTranslation.width : drag.translation.width
            let dx = direction == .leftToRight ? translation : -translation
            return min(tabWidth, max(0, (tab == .library ? 0 : tabWidth) + dx))
        }
        return Button {
            guard Date() >= swallowTapUntil else { return }
            selection = tab == .library ? .library : .collections
        } label: {
            VStack(spacing: 2) {
                Image(systemName: symbol).font(.system(size: 22, weight: .medium))
                if !compact {
                    Text(title).font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.7)
                }
            }
            .foregroundStyle(selected ? Color.accentColor : Color.primary)
            .frame(width: compact ? height : tabWidth, height: height)
            .background {
                if selected && !compact {
                    let dx = tabTravel - (tab == .library ? 0 : tabWidth)
                    selectionLens("tab").padding(4)
                        .scaleEffect(slidingTab != nil && !reduceMotion ? 1.11 : 1)
                        .offset(x: slidingTab == nil || reduceMotion ? 0 : (direction == .leftToRight ? dx : -dx))
                        .animation(reduceMotion ? nil : .spring(duration: 0.2, bounce: 0.22), value: slidingTab != nil)
                }
            }
            .contentShape(.rect)
        }
        .simultaneousGesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($tabTravel) { drag, travel, _ in
                if !compact { travel = displacement(drag) }
            }
            .updating($slidingTab) { drag, target, _ in
                if !compact { target = displacement(drag) < tabWidth / 2 ? .library : .collections }
            }
            .onEnded { drag in
                guard !compact, abs(drag.translation.width) >= 10 else { return }
                swallowTapUntil = Date().addingTimeInterval(0.1)
                let target: Tab = displacement(drag, predict: true) < tabWidth / 2 ? .library : .collections
                guard target != app.tab else { return }
                selection = target == .library ? .library : .collections
            })
        .accessibilityLabel(title)
        .accessibilityIdentifier(compact ? "library.newest" : "tabs.\(tab)")
        .accessibilityAddTraits(selected && !compact ? .isSelected : [])
        .accessibilityShowsLargeContentViewer()
        .background {
            GeometryReader { g in
                Color.clear.preference(key: SpringFrames.self, value: [(compact ? .collections : tab): g.frame(in: .global)])
            }
        }
    }

    // Give the selection its own container so it never joins the outer capsule.
    private func selectionLens(_ id: String) -> some View {
        GlassEffectContainer {
            Color.clear.glassEffect(.clear, in: .capsule)
        }
        .matchedGeometryEffect(id: id, in: lens)
        .allowsHitTesting(false)
    }

    private var scaleButtons: some View {
        HStack(spacing: 0) {
            ForEach(LibraryScale.allCases) { scale in
                Button {
                    if scale == .all && app.scale == .all { app.goToNewest() }
                    else { app.scale = scale }
                } label: {
                    Text(L(scale.rawValue))
                        .font(.callout)
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 44)
                        .background {
                            if (slidingScale ?? app.scale) == scale {
                                selectionLens("scale").padding(.horizontal, 4).padding(.vertical, 2)
                            }
                        }
                        .contentShape(.rect)
                }
                .accessibilityAddTraits(app.scale == scale ? .isSelected : [])
                .accessibilityIdentifier("library.scale.\(scale)")
                .accessibilityShowsLargeContentViewer()
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { scaleWidth = $0 }
        .simultaneousGesture(DragGesture(minimumDistance: 10)
            .updating($slidingScale) { drag, target, _ in target = scale(at: drag.location.x) }
            .onEnded { drag in app.scale = scale(at: drag.location.x) })
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: slidingScale ?? app.scale)
    }

    private func scale(at position: CGFloat) -> LibraryScale {
        guard scaleWidth > 0 else { return app.scale }
        let scales = LibraryScale.allCases
        let x = direction == .leftToRight ? position : scaleWidth - position
        let index = Int(x / scaleWidth * CGFloat(scales.count))
        return scales[min(max(index, 0), scales.count - 1)]
    }
}
