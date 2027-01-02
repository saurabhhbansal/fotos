import SwiftUI
import AVKit
import MapKit

struct ViewerView: View {
    @State var assets: [Asset]
    let start: Int
    /// Tile the photo flies out of (nil: fade in)
    private let opensFrom: CGRect?
    @State private var selection: String = ""
    @State private var chrome = true
    /// Pages, flight, info and pull to close (UIKit, see ViewerStage)
    @State private var stage = ViewerStage()
    /// The photo that has come to rest: only its page loads the original, plays or is analysed
    @State private var settledID = ""
    /// The bars are built one turn after the flight has started, so building them can't hold it up
    @State private var barsReady = false
    @State private var confirmTrash = false
    @State private var editing: Asset?
    /// The photo flies back from the editor: the bars come already
    @State private var editorLeaves = false
    @State private var captions = VideoCaptions()
    /// Edits keep the item's ID (saved into Photos) – a new revision rebuilds its page with the new pixels
    @State private var revisions: [String: Int] = [:]
    @State private var sheet: ActionSheet?
    @State private var video = VideoState()
    @State private var analysis = PhotoAnalysis()
    /// Spatial scene on/off; stays on while one swipes on, like Photos
    @State private var spatial = SpatialState()
    /// Live-Photo-Effekt je Foto (gemerkt, siehe LiveMode)
    @State private var liveModes: [String: LiveMode] = [:]
    /// Wischen durch die Vorschau-Leiste: Fotos wechseln im Takt, Video und Analyse erst beim Loslassen
    @State private var stripScrubbing = false
    @State private var screen: CGSize = .zero
    @State private var safe = EdgeInsets()
    /// Top edge of the top bar = the safe area's top (measured; the proxy's insets are only the fallback)
    @State private var barTop: CGFloat = 0
    @State private var barHeight: CGFloat = 44
    @State private var toolbarHeight: CGFloat = 42
    private var safeTop: CGFloat { barTop > 0 ? barTop : safe.top }
    /// Albums for "Add To" in the "…" menu (most recently changed first)
    @Environment(\.dismiss) private var dismiss
    @Environment(TimelineStore.self) private var timeline
    @Environment(AppModel.self) private var app

    @State private var commenting: CommentsPlace?

    init(assets: [Asset], start: Int, tile: CGRect? = nil) {
        _assets = State(initialValue: assets)
        self.start = start
        opensFrom = tile
        _selection = State(initialValue: assets.indices.contains(start) ? assets[start].id : "")
    }

    private var current: Asset? { assets.first { $0.id == selection } }
    /// Info exists for items in the library (not for unsaved or deleted ones)
    private func hasInfo(_ a: Asset) -> Bool { a.trashedAt == nil }

    /// Nothing but the photo, at rest: the only time an iPhone may be turned on its side
    private var alone: Bool { stage.landed && !stage.infoOpen && editing == nil && sheet == nil && commenting == nil }

    private var showsBars: Bool {
        barsReady && (chrome || stage.infoVisible) && !stage.dragging && !stage.closing && (editing == nil || editorLeaves)
    }

    var body: some View {
        ZStack {
            ViewerStageView(stage: stage, config: config)
                .ignoresSafeArea()
            // Photos: the bars cross-fade in while the photo is still flying out of its tile
            if captions.on, let a = current, a.isVideo, editing == nil { captionLayer(a) }
            if showsBars, let a = current {
                chromeLayer(a)
            }
            // Edit in place like Photos: the photo shrinks from here into the editor (no slide-up cover)
            if let a = editing {
                editorLayer(a)
            }
        }
        .background {
            Color.clear.onGeometryChange(for: CGSize.self) { $0.size } action: { screen = $0 }
                .ignoresSafeArea()  // the same full canvas as the pages, including the safe areas
        }
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { safe = $0 }
        .statusBarHidden(!chrome || video.scrubbing || editing != nil && !editorLeaves)     // only the outermost one counts, not the editor's own
        .onChange(of: selection) { _, id in
            if stripScrubbing { video.stop(); return }
            // a page turn reports when it has come to rest
            if !stage.paging { settled(id) }
        }
        .onDisappear { spatial.on = false; SpatialScenes.shared.clear(); video.stop(); Orientation.turns = false; ViewerZoom.zoomed = false; ViewerZoom.holding = false }
        .onAppear { ViewerZoom.zoomed = false }
        // deleted in Apple's Photos or on another device (an open editor still holds its photo)
        .onChange(of: PhotoIndex.shared.version) { if editing == nil { dropGone() } }
        .onChange(of: editing == nil) { _, closed in if closed { dropGone() } }
        .onChange(of: alone) { _, alone in
            Orientation.turns = alone
            spatial.covered = !alone
        }
        // Text/Objekte im Foto erkennen, sobald es gezeigt wird (VisionKit, auf dem iPhone)
        .task(id: settledID) {
            analysis.lookUp = false
            guard !settledID.isEmpty, let a = current, a.id == settledID else { return }
            // not while someone leafs through, and not in the same moment as the original is decoded
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { await analysis.analyze(a) }
        }
        .overlay(alignment: .top) { VStack { BusyBadge(); ToastBadge() } }
        .actionSheets($sheet)
        .sheet(item: $commenting) { CommentsSheet(place: $0).preferredColorScheme(.dark) }
    }

    // MARK: Stage

    private var config: StageConfig {
        StageConfig(assets: assets, selection: selection, revisions: revisions, geometry: geometry,
                    place: { geometry(of: $0) }, turns: Orientation.free(nil),
                    hasInfo: current.map(hasInfo) ?? false, locked: editing != nil, scrubbing: stripScrubbing, opening: opensFrom,
                    page: { page($0) }, info: { infoPanel }, tile: { tile },
                    onOpening: { opened() },
                    onSelect: { id in if selection != id { selection = id } },
                    onSettle: { settled($0) },
                    // the grid behind shows (and leaves empty) the tile of the photo that is pulled away
                    onPull: { if app.viewer != nil, app.zoomID != selection { app.zoomID = selection } },
                    // taking the player apart costs a few frames: that comes after the flight (onDisappear)
                    onClosing: { video.pause() },
                    onClosed: { finish() })
    }

    private var geometry: InfoGeometry {
        guard let a = current else {
            return InfoGeometry(screen: screen, safeTop: safeTop, rest: CGRect(origin: .zero, size: screen), ratio: 1)
        }
        return geometry(of: a)
    }
    private func geometry(of a: Asset) -> InfoGeometry {
        let r = ratio(a)
        return InfoGeometry(screen: screen, safeTop: safeTop, rest: fit(a).frame(ratio: r), ratio: r, beside: beside ? safe.trailing : nil, card: infoCard)
    }
    /// A wide window (iPad, open iPhone Duo): the info stands beside the photo, and the bars stay
    private var beside: Bool { infoCard == nil && InfoGeometry.fitsBeside(screen) }
    /// iPad, as in Photos: every button in the bar at the top, the info as a card under its button, the photo across the window
    private var infoCard: CGRect? {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return nil }
        return InfoGeometry.card(in: screen, top: safe.top, bottom: safe.bottom, trailing: safe.trailing)
    }
    private func allOnTop(_ a: Asset) -> Bool {
        infoCard != nil && a.trashedAt == nil && !PhotoIndex.shared.isShared(a.id)
    }

    /// Frame of the tile to fly back to: only the grid that opened this viewer knows it
    private var tile: CGRect? { app.viewer != nil && app.zoomID == selection ? app.tileFrame : nil }

    private func page(_ a: Asset) -> AnyView {
        AnyView(Page(asset: a, isCurrent: a.id == settledID, chrome: $chrome, video: video, fit: fit(a),
                     live: liveModes[a.id] ?? LiveMode.get(a.id), analysis: analysis, spatial: spatial, stage: stage, onPinchClose: { stage.close() })
            .environment(app).environment(timeline).environment(\.colorScheme, .dark))
    }

    @ViewBuilder private var infoContent: some View {
        if let a = current {
            InfoPanel(asset: a, active: stage.infoOpen,
                      lookUp: analysis.hasLookUp(a.id) ? { stage.setInfo(false); analysis.lookUp = true } : nil,
                      edges: beside ? EdgeInsets(top: safe.top, leading: 0, bottom: safe.bottom, trailing: safe.trailing) : infoCard == nil ? nil : EdgeInsets(),
                      close: infoCard == nil ? nil : { stage.setInfo(false) })
                .id(a.id)
        }
    }
    private var infoPanel: AnyView {
        AnyView(infoContent.environment(app).environment(timeline).environment(\.colorScheme, .dark))
    }

    /// The flight has started
    private func opened() {
        if let a = current, a.isVideo, !Connectivity.shared.serverOffline { video.attach(a) }   // ready on landing
        DispatchQueue.main.async { withAnimation(.easeOut(duration: 0.2)) { barsReady = true } }
    }

    private func finish() {
        // opened by RootView, or by a memory in a cover of its own
        withTransaction(\.disablesAnimations, true) { if app.viewer != nil { app.viewer = nil } else { dismiss() } }
    }

    // MARK: Layers

    /// Top bar, filmstrip and toolbar; Photos cross-fades them in while the photo is still flying out of its tile
    private func chromeLayer(_ a: Asset) -> some View {
        let open = stage.infoVisible && !beside && infoCard == nil
        return VStack(spacing: 0) {
            VStack(spacing: 8) {
                Group { if allOnTop(a) { wideBar(a) } else { topBar(a) } }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { barTop = $0.minY; barHeight = $0.height }
                pills(a)
            }
            .opacity(chrome && !video.scrubbing && !open ? 1 : 0)
            .allowsHitTesting(chrome && !open && !video.scrubbing)
            Spacer(minLength: 0)
            if a.isVideo, !(video.id == a.id && video.unplayable) {
                VideoControls(video: video, captions: captions).id(a.id).padding(.bottom, 20)
                    .opacity(open ? 0 : 1).allowsHitTesting(!open)
            }
            VStack(spacing: 0) {
                if assets.count > 1 || a.isVideo {
                    // Photos: 30 pt high, 19 pt above the toolbar; without one 28 pt above the edge of the screen
                    ScrubberStrip(assets: assets, selection: $selection) { on in
                        stripScrubbing = on
                        if !on { settled(selection) }
                    }
                    .frame(height: 30).padding(.bottom, allOnTop(a) ? BarSize.below : 19)
                    .opacity(open ? 0 : 1).allowsHitTesting(!open)
                }
                Group { if allOnTop(a) { Color.clear.frame(height: 0) } else { bottomBar(a) } }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { toolbarHeight = $0 }
            }
            .opacity(video.scrubbing ? 0 : 1)
            .allowsHitTesting(!video.scrubbing)
        }
        .animation(.easeInOut(duration: 0.18), value: video.scrubbing)
        // one short fade when the info starts to move – glass that changes with every point of the finger stutters
        .animation(.easeOut(duration: 0.18), value: open)
        .padding(.trailing, beside && stage.infoOpen ? InfoGeometry.column(screen) : 0)   // over the photo, not over its info
        .animation(.smooth(duration: 0.32), value: stage.infoOpen)
        .ignoresSafeArea(.keyboard)   // the caption field in the info must not lift the toolbar
        .transition(.opacity)
    }

    /// What is being said, above the playback bar; it stays when the bars are gone.
    private func captionLayer(_ a: Asset) -> some View {
        let bars = showsBars && !stage.infoVisible
        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            if let s = captions.text(at: video.slowMo.map { $0.source(video.time) } ?? video.time, of: a.id) {
                Text(verbatim: s).font(.system(size: 18, weight: .medium)).foregroundStyle(.white).multilineTextAlignment(.center)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.black.opacity(0.65), in: .rect(cornerRadius: 8))
                    .accessibilityIdentifier("video.caption")
            }
        }
        .padding(.horizontal, 28)
        .padding(.bottom, bars ? max(76, safe.bottom + toolbarHeight) + 49 + VideoControls.height + 32 - safe.bottom : 28)
        .frame(maxWidth: .infinity)
        .opacity(stage.infoVisible || stage.dragging || stage.closing ? 0 : 1)
        .animation(.easeInOut(duration: 0.18), value: bars)
        .allowsHitTesting(false)
    }

    /// Second row of the top bar: LIVE on the left, spatial scene on the right
    @ViewBuilder private func pills(_ a: Asset) -> some View {
        let live = a.isLivePhoto && a.isImage, offered = spatial.offeredID == a.id
        if live || offered {
            HStack(spacing: 0) {
                if live { liveMenu(a).padding(.leading, 18) }
                Spacer(minLength: 0)
                if offered { SpatialPill(state: spatial) { toggleSpatial() }.padding(.trailing, 16).transition(.opacity) }
            }
        }
    }
    private func toggleSpatial() {
        Haptics.soft()
        spatial.on.toggle()
    }

    @ViewBuilder private func editorLayer(_ a: Asset) -> some View {
        Group {
            if a.isVideo { VideoTrimView(asset: a) { result in replace(a, with: result) } }
            else { EditorView(asset: a) { result in replace(a, with: result) } }
        }
        .environment(\.editorHome, EditorHome(rect: { [screen] in screen.width > 0 ? fit(a).frame(ratio: $0) : nil },
                                              leaving: { withAnimation(.easeInOut(duration: 0.25)) { editorLeaves = true } },
                                              left: { editing = nil; editorLeaves = false }))
        .transition(.identity)
        .zIndex(3)
    }

    // MARK: Geometry

    private func ratio(_ a: Asset) -> CGFloat {
        if video.id == a.id, let r = video.presentationRatio { return r }
        return ViewerRatio.of(a)
    }

    private func fit(_ a: Asset) -> ViewerFit {
        guard chrome, screen.height > screen.width, !allOnTop(a) else {
            return ViewerFit(screen: screen, top: 0, bottom: screen.height)
        }
        // Reserve the extra rows per page, so the next video is already fitted during a swipe.
        let live: CGFloat = a.isLivePhoto && a.isImage ? 42 : 0  // 8 spacing + 34 Live menu
        let playback: CGFloat = a.isVideo && !(video.id == a.id && video.unplayable) ? VideoControls.height + 20 : 0
        // The bars lay out in the safe area. Use their heights, not a window position
        // captured during presentation, to reserve space inside the full page.
        let top = max(safe.top, safeTop) + barHeight
        let actions = max(76, safe.bottom + toolbarHeight)
        let strip: CGFloat = assets.count > 1 || a.isVideo ? 49 : 0
        return ViewerFit(screen: screen, top: top + live, bottom: screen.height - actions - strip - playback,
                         videoToolbarInset: a.isVideo ? actions : nil)
    }

    /// Foto steht (nicht nur vorbeigewischt): merken, Video starten (wie Apple sofort), sonst anhalten.
    private func settled(_ id: String) {
        guard !id.isEmpty, stage.landed, !stage.closing else { return }
        let first = settledID != id || video.id != id   // not again after a pull or a page turn that went back
        if settledID != id { settledID = id }
        // the grid behind scrolls to this tile; once per rested photo, not for every one that passes by
        if app.viewer != nil, app.zoomID != id { app.zoomID = id }
        RecentStore.add(id, to: .recentlyViewed)
        withAnimation(.easeOut(duration: 0.2)) { spatial.offer(assets.first { $0.id == id }) }
        if let a = assets.first(where: { $0.id == id }), a.isVideo, !Connectivity.shared.serverOffline {
            if first { video.attach(a); if app.autoplay { video.play() }; captions.follow(id) }
        } else { video.stop() }
    }

    /// Photos edits in place: the bars fade out and the photo moves into the editor.
    private func openEditor(_ a: Asset) {
        // shared-album photos can't be edited in place (Save to Library first)
        guard !PhotoIndex.shared.isShared(a.id) else { app.toast(String(localized: "Save to Library to edit this photo")); return }
        if a.isVideo { video.pause() }
        if stage.infoVisible { stage.setInfo(false) }
        editorLeaves = false
        withAnimation(.easeInOut(duration: 0.2)) { editing = a }
    }

    // MARK: Bars

    private func topBar(_ a: Asset) -> some View {
        HStack(spacing: 6) {
            Button { stage.close() } label: {
                Image(systemName: "chevron.left").font(BarSize.topSymbol)
                    .foregroundStyle(.white).frame(width: BarSize.inTop, height: BarSize.inTop).contentShape(.rect)
            }
            .buttonStyle(.glass).buttonBorderShape(.circle)   // the system glass button
            .accessibilityLabel(String(localized: "Back")).accessibilityIdentifier("viewer.back")
            Spacer(minLength: 0)
            title(a)
            Spacer(minLength: 0)
            if a.isVideo, video.routesAvailable {
                AirPlayButton().frame(width: 44, height: 44).glassEffect(.regular.interactive(), in: .circle)
            }
            moreMenu(a, CGSize(width: BarSize.inTop, height: BarSize.inTop))
                .buttonStyle(.glass).buttonBorderShape(.circle)
        }
        .padding(.horizontal, 16 - BarSize.slack)
    }

    private func moreMenu(_ a: Asset, _ size: CGSize) -> some View {
        Menu {
            AssetMenu(assets: [a], style: .viewer, present: { sheet = $0 }, onDelete: { removeLocal(a) }, extra: AnyView(moreFor(a)))
        } label: {
            Image(systemName: "ellipsis").font(BarSize.symbol)
                .foregroundStyle(.white).frame(width: size.width, height: size.height).contentShape(.rect)
        }
        .accessibilityLabel(String(localized: "More"))
        .accessibilityIdentifier("viewer.more")
    }

    /// Place or day, and the time
    private func title(_ a: Asset) -> some View {
        VStack(spacing: 1) {
            if let city = a.city, !city.isEmpty {
                Text(city).font(.system(size: 17, weight: .semibold))
                    .minimumScaleFactor(0.8)
                Text(Fmt.relativeDay(a.date, fallback: Fmt.dayMonthYear) + "  " + Fmt.time.string(from: a.date))
                    .font(.system(size: 13)).minimumScaleFactor(0.8)
            } else {
                ViewThatFits(in: .horizontal) {
                    Text(Fmt.relativeDay(a.date))
                    Text(Fmt.relativeDay(a.date, fallback: Fmt.dayMonthYear)).minimumScaleFactor(0.8)
                }
                .font(.system(size: 17, weight: .semibold))
                Text(Fmt.time.string(from: a.date)).font(.system(size: 13))
            }
        }
        .lineLimit(1)
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(minWidth: a.isVideo && video.routesAvailable ? nil : 160, minHeight: 44)
        .glassEffect(.regular, in: .capsule)
    }

    /// Photos on iPad: Back, Share and Favorite at the left, Edit, Info, Delete and More at the right
    private func wideBar(_ a: Asset) -> some View {
        let size = CGSize(width: 54, height: BarSize.top)
        return ZStack {
            title(a)
            HStack(spacing: 12) {
                HStack(spacing: 0) {
                    Button { stage.close() } label: { Image(systemName: "chevron.left").frame(width: size.width, height: size.height).contentShape(.rect) }
                        .accessibilityLabel(String(localized: "Back")).accessibilityIdentifier("viewer.back")
                    ShareButton(ids: [a.id], options: { sheet = .shareOptions([a.id]) }) {
                        Image(systemName: "square.and.arrow.up").frame(width: size.width, height: size.height).contentShape(.rect)
                    }
                    .accessibilityLabel(String(localized: "Teilen")).accessibilityIdentifier("viewer.share")
                    favoriteButton(a, size)
                }
                .glassEffect(.regular.interactive(), in: .capsule)
                Spacer(minLength: 0)
                if a.isVideo, video.routesAvailable {
                    AirPlayButton().frame(width: BarSize.top, height: BarSize.top).glassEffect(.regular.interactive(), in: .circle)
                }
                HStack(spacing: 0) {
                    editButton(a, size)
                    infoButton(a, size)
                    trashButton(a, size)
                    moreMenu(a, size)
                }
                .glassEffect(.regular.interactive(), in: .capsule)
            }
        }
        .font(BarSize.topSymbol)
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
    }

    @ViewBuilder private func moreFor(_ a: Asset) -> some View {
        if a.isVideo {
            Button("Save Frame as Photo", systemImage: "photo.badge.plus") {
                let seconds = video.time      // where it stands as the button is tapped
                Task { await AssetActions.saveFrame(of: a, at: seconds, app: app, timeline: timeline) }
            }
            // for problem reports: what was asked for, answers, codec, times
            Button("Copy Video Diagnostics", systemImage: "stethoscope") {
                Task {
                    UIPasteboard.general.string = await video.diagnostics(a)
                    app.toast(String(localized: "Diagnose kopiert"))
                }
            }
        }
        if a.isLivePhoto && a.isImage {
            Button("Save as Video", systemImage: "video.badge.plus") {
                Task { await AssetActions.saveMotion(of: a, app: app, timeline: timeline) }
            }
        }
    }

    /// „LIVE ⌄“ oben links wie bei Apple: Effekt wählen.
    private func liveMenu(_ a: Asset) -> some View {
        let mode = liveModes[a.id] ?? LiveMode.get(a.id)
        return Menu {
            Picker(String(localized: "Effekt"), selection: Binding(get: { mode }, set: { m in liveModes[a.id] = m; LiveMode.set(m, for: a.id) })) {
                ForEach(LiveMode.allCases) { m in Label(m.title, systemImage: m.icon).tag(m) }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: mode.icon).font(.system(size: 13, weight: .semibold))
                Text(mode == .live ? "LIVE" : mode.title.uppercased()).font(.system(size: 12, weight: .bold))
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
            }
            .foregroundStyle(.white)
            .lineLimit(1)
        }
        .buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.small)
        .padding(.top, 4)
    }

    @ViewBuilder private func bottomBar(_ a: Asset) -> some View {
        if a.trashedAt != nil { trashBar(a) }
        else if PhotoIndex.shared.isShared(a.id) {
            if let p = SharedAlbums.shared.place(of: a.id) { talkBar(a, p.album, p.entry) } else { sharedBar(a) }
        } else { normalBar(a) }
    }

    private func shareButton(_ a: Asset) -> some View {
        ShareButton(ids: [a.id], options: { sheet = .shareOptions([a.id]) }) {
            Image(systemName: "square.and.arrow.up").frame(width: BarSize.inBottom, height: BarSize.inBottom).contentShape(.rect)
        }
        .buttonStyle(.glass).buttonBorderShape(.circle)
        .accessibilityLabel(String(localized: "Teilen"))
        .accessibilityIdentifier("viewer.share")
    }

    /// An album shared through Drime, as in Photos: Share, thumb and comments, Info. (Save to Library is in the menu.)
    private func talkBar(_ a: Asset, _ album: SharedAlbums.Album, _ entry: Int64) -> some View {
        GlassEffectContainer {
            HStack(spacing: 12) {
                shareButton(a)
                Spacer()
                HStack(spacing: 0) {
                    LikeButton(entries: [entry], folder: album.folderID, size: CGSize(width: 54, height: BarSize.bottom))
                    CommentsButton(entry: entry, folder: album.folderID, size: CGSize(width: 54, height: BarSize.bottom)) {
                        commenting = CommentsPlace(entry: entry, folder: album.folderID)
                    }
                }
                .glassEffect(.regular.interactive(), in: .capsule)
                Spacer()
                Button { stage.setInfo(!stage.infoOpen) } label: {
                    Image(systemName: stage.infoOpen ? "info.circle.fill" : "info.circle").frame(width: BarSize.inBottom, height: BarSize.inBottom).contentShape(.rect)
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)
                .accessibilityLabel(String(localized: "Info"))
            }
            .font(BarSize.symbol)
            .foregroundStyle(.white)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, BarSize.side - BarSize.slack)
        .padding(.bottom, BarSize.below)
        .task(id: album.id) { await AlbumTalk.shared.refresh(album.id) }
    }

    /// iCloud Shared Album: view only – share, info and "Save to Library" (no favorite, edit or delete:
    /// PhotoKit can't change other people's shared photos).
    private func sharedBar(_ a: Asset) -> some View {
        GlassEffectContainer {
            HStack(spacing: 12) {
                shareButton(a)
                Spacer()
                Button { stage.setInfo(!stage.infoOpen) } label: {
                    Image(systemName: stage.infoOpen ? "info.circle.fill" : "info.circle").frame(width: BarSize.inBottom, height: BarSize.inBottom)
                }
                .buttonStyle(.glass).buttonBorderShape(.capsule)
                .accessibilityLabel(String(localized: "Info"))
                Spacer()
                Button { Task { await SharedItems.save([a.id], app: app) } } label: {
                    Image(systemName: "square.and.arrow.down").frame(width: BarSize.inBottom, height: BarSize.inBottom).contentShape(.rect)
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)
                .accessibilityLabel(String(localized: "Save to Library"))
            }
            .font(BarSize.symbol)
            .foregroundStyle(.white)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, BarSize.side - BarSize.slack)
        .padding(.bottom, BarSize.below)
    }

    /// In „Zuletzt gelöscht“ wie bei Apple: Löschen · verbleibende Tage · Wiederherstellen.
    private func trashBar(_ a: Asset) -> some View {
        let delete = Button(String(localized: "Löschen")) { AssetActions.deleteForever(app: app) }
            .foregroundStyle(.red)
        let restore = Button(String(localized: "Wiederherstellen")) {
            AssetActions.restore(app: app)
        }
        let days = Text(TrashDays.text(a)).font(.footnote).foregroundStyle(.secondary)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                delete
                Spacer(minLength: 0)
                days
                Spacer(minLength: 0)
                restore
            }
            VStack(spacing: 8) {
                days
                HStack { delete; Spacer(minLength: 0); restore }
            }
            VStack(spacing: 8) { days; restore; delete }
        }
        .font(.body.weight(.semibold))
        .foregroundStyle(.white)
        .lineLimit(1)
        .buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.large)
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
    }

    private func normalBar(_ a: Asset) -> some View {
        GlassEffectContainer {
            HStack(spacing: 12) {
                shareButton(a)
                Spacer()
                // 54 pt from symbol to symbol, as in Photos
                HStack(spacing: 0) {
                    favoriteButton(a, CGSize(width: 54, height: BarSize.bottom))
                    infoButton(a, CGSize(width: 54, height: BarSize.bottom))
                    editButton(a, CGSize(width: 54, height: BarSize.bottom))
                }
                .glassEffect(.regular.interactive(), in: .capsule)
                Spacer()
                trashButton(a, CGSize(width: BarSize.inBottom, height: BarSize.inBottom))
                    .buttonStyle(.glass).buttonBorderShape(.circle)   // the system glass button
            }
            .font(BarSize.symbol)
            .foregroundStyle(.white)
            .buttonStyle(.plain)
        }
        // Photos: 48 pt controls 28 pt from the sides and from the screen's bottom edge
        .padding(.horizontal, BarSize.side - BarSize.slack)
        .padding(.bottom, BarSize.below)
    }

    private func favoriteButton(_ a: Asset, _ size: CGSize) -> some View {
        Button { toggleFavorite(a) } label: {
            Image(systemName: a.isFavorite ? "heart.fill" : "heart").frame(width: size.width, height: size.height).contentShape(.rect)
        }
    }

    private func infoButton(_ a: Asset, _ size: CGSize) -> some View {
        Button { stage.setInfo(!stage.infoOpen) } label: {
            // wie Apple: Sterne am „i“, wenn sich etwas im Foto nachschlagen lässt; gefüllt, solange die Info offen ist
            Image(systemName: stage.infoOpen ? "info.circle.fill" : "info.circle")
                .overlay(alignment: .topTrailing) {
                    if analysis.hasLookUp(a.id) {
                        Image(systemName: "sparkle").font(.system(size: 9, weight: .bold)).offset(x: 5, y: -4)
                    }
                }
                .frame(width: size.width, height: size.height).contentShape(.rect)
        }
        .accessibilityLabel(analysis.hasLookUp(a.id) ? String(localized: "Info, Nachschlagen verfügbar") : String(localized: "Info"))
    }

    private func editButton(_ a: Asset, _ size: CGSize) -> some View {
        Button { openEditor(a) } label: {
            Image(systemName: "slider.horizontal.3").frame(width: size.width, height: size.height).contentShape(.rect)
        }
        .accessibilityLabel(String(localized: "Bearbeiten"))
        .accessibilityIdentifier("viewer.edit")
    }

    private func trashButton(_ a: Asset, _ size: CGSize) -> some View {
        // on the iPhone iOS asks itself before deleting; items only in Drime get the popover from the button
        Button(role: .destructive) {
            if MediaSource.shared.item(a.id)?.isLocal == true { trash(a) } else { confirmTrash = true }
        } label: {
            Image(systemName: "trash").foregroundStyle(.white).frame(width: size.width, height: size.height).contentShape(.rect)
        }
        .confirmationDialog("", isPresented: $confirmTrash, titleVisibility: .hidden) {
            Button(a.isVideo ? String(localized: "Delete Video") : String(localized: "Delete Photo"), role: .destructive) { Haptics.medium(); trash(a) }
        } message: {
            Text(a.isVideo ? String(localized: "This video will be moved to the Drime trash.")
                           : String(localized: "This photo will be moved to the Drime trash."))
        }
    }

    private func toggleFavorite(_ a: Asset) {
        guard !PhotoIndex.shared.isShared(a.id) else { return }
        guard let i = assets.firstIndex(of: a) else { return }
        Haptics.light()
        var b = a; b.isFavorite.toggle()
        assets[i] = b; timeline.update(b)
        Task { try? await ImmichClient.shared.setFavorite(a.id, b.isFavorite) }
    }

    /// Nach dem Bearbeiten: gleiche ID (Server-Zuschnitt) oder neue bearbeitete Fassung.
    private func replace(_ old: Asset, with new: Asset) {
        guard let i = assets.firstIndex(where: { $0.id == old.id }) else { return }
        OriginalImages.shared.forget(new.id)
        revisions[new.id, default: 0] += 1
        assets[i] = new
        selection = new.id
        // what was found in the picture as it was, and the player with the video as it was
        analysis.forget(new.id); captions.forget(new.id)
        if new.isVideo, video.id == new.id { video.stop(); video.attach(new); captions.follow(new.id) }
        Task { await timeline.reload() }
    }

    /// Removed from the screen only once it is really deleted ("Don't Allow" in iOS' prompt keeps it).
    private func trash(_ a: Asset) {
        AssetActions.delete([a.id], app: app, timeline: timeline) { removeLocal(a) }
    }

    /// Nach Löschen/Ausblenden zum nächsten Objekt springen.
    private func removeLocal(_ a: Asset) { remove { $0.id == a.id } }
    private func dropGone() {
        let index = PhotoIndex.shared
        guard index.ready else { return }
        remove { $0.trashedAt == nil && index.anyItem($0.id) == nil }
    }
    private func remove(_ gone: (Asset) -> Bool) {
        let left = assets.filter { !gone($0) }
        guard left.count < assets.count else { return }
        // the next one that is still there, else the one before
        let at = assets.firstIndex { $0.id == selection } ?? 0
        let next = (assets[at...].first { !gone($0) } ?? left.last)?.id
        assets = left
        guard let next else { stage.fadeOut(); return }
        if selection != next { selection = next }
    }
}

private struct Page: View {
    let asset: Asset
    let isCurrent: Bool
    @Binding var chrome: Bool
    let video: VideoState
    let fit: ViewerFit
    let live: LiveMode
    let analysis: PhotoAnalysis
    let spatial: SpatialState
    let stage: ViewerStage
    var onPinchClose: () -> Void = {}

    var body: some View {
        Group {
            if asset.isVideo {
                VideoPage(asset: asset, video: video, chrome: $chrome, fit: fit, isCurrent: isCurrent, onPinchClose: onPinchClose)
            } else {
                ZoomableImage(asset: asset, chrome: $chrome, fit: fit, live: isCurrent ? live : .live,
                              analysis: isCurrent ? analysis : nil, spatial: spatial, stage: stage, onPinchClose: onPinchClose)
            }
        }
        // the bars come and go: the photo glides between its two places
        .animation(.easeInOut(duration: 0.2), value: chrome)
    }
}

/// The photo's real aspect ratio (width / height): the loaded picture's own when there is one – a Drime item's
/// catalog ratio can be a placeholder (1) until its preview was made, and a squished or cropped photo follows from
/// a wrong ratio. Previews and originals are read with their orientation applied, so the ratio is the displayed one.
@MainActor
enum ViewerRatio {
    static func of(_ a: Asset) -> CGFloat {
        if let img = OriginalImages.shared.cached(a.id) ?? ImageCache.shared.get("\(a.id)-preview"),
           let r = of(img) { return r }
        // a placeholder ratio: the tile's picture knows better
        if a.ratio == 1, let r = of(ImageCache.shared.get("\(a.id)-thumbnail")) { return r }
        return max(0.05, CGFloat(a.ratio))
    }
    static func of(_ img: UIImage?) -> CGFloat? {
        guard let img, img.size.width > 0, img.size.height > 0 else { return nil }
        return max(0.05, img.size.width / img.size.height)
    }
}

/// The viewer's picture below the original: the preview (≤ 1600 px; for items only in Drime the stored or
/// derived preview – never the original, see `OriginalImages`), shown whole (aspect fit, never squished).
/// Until it is there the small thumbnail or the blurred placeholder fills in. Reports the preview to the page,
/// which takes its aspect ratio.
private struct ViewerStill: View {
    let id: String
    @Binding var image: UIImage?
    @State private var low: UIImage?
    @State private var reload = 0

    var body: some View {
        let shown = image ?? ImageCache.shared.get("\(id)-preview")
        ZStack {
            if let shown {
                Image(uiImage: shown).resizable().scaledToFit()
                    .transition(.opacity)
            // at once from memory, so there is something to see in the very first frame
            } else if let low = low ?? ImageCache.shared.get("\(id)-thumbnail") {
                Image(uiImage: low).resizable().interpolation(.medium).scaledToFill()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .onReceive(NotificationCenter.default.publisher(for: .thumbChanged)) { n in
            if n.object as? String == id { image = nil; reload += 1 }
        }
        .task(id: "\(id)#\(reload)") {
            let cache = ImageCache.shared
            if let hit = cache.get("\(id)-preview") { image = hit; return }
            if low == nil {
                if let t = cache.get("\(id)-thumbnail") { low = t }
                else if let t = await cache.loadStored(id, .thumbnail) { low = t } else { low = cache.placeholder(id) }
            }
            // no preview yet (Drime is still making it) → `.thumbChanged` reports when it is there
            if !cache.canLoad(id) { return }
            for attempt in 0..<2 {
                if let img = await cache.load(id, .preview) {
                    withAnimation(.easeOut(duration: 0.15)) { image = img }
                    return
                }
                if attempt == 0 { try? await Task.sleep(for: .seconds(3)) }
                if Task.isCancelled { return }
            }
        }
    }
}

/// Originale der zuletzt angesehenen Fotos (HDR, bis 4096 px) – wenige im Speicher, sie sind groß.
/// Only for photos on this iPhone (read from Photos): viewing and zooming never download an original from Drime –
/// items only in Drime show their preview. Originals are downloaded only to share, edit, export, copy or play.
@MainActor
final class OriginalImages {
    static let shared = OriginalImages()
    /// May the viewer show this photo's original? Only when it is in the iPhone's library.
    static func canLoad(_ id: String) -> Bool { MediaSource.shared.item(id)?.isLocal == true }
    /// After an edit (same ID, new pixels): forget the cached original so the viewer shows the new version
    func forget(_ id: String) {
        cache.removeAll { $0.0 == id }; depthData.removeAll { $0.0 == id }; running[id]?.cancel(); running[id] = nil
        SpatialScenes.shared.forget(id)
    }
    private var cache: [(String, UIImage)] = []
    /// The original, if it is here already
    func cached(_ id: String) -> UIImage? {
        for (known, image) in cache where known == id { return image }
        return nil
    }
    private var running: [String: Task<UIImage?, Never>] = [:]
    /// Originaldaten von Fotos mit Tiefenkarte (für die räumliche Szene)
    private var depthData: [(String, Data)] = []
    func portraitData(_ id: String) -> Data? { depthData.first { $0.0 == id }?.1 }

    /// Up to 4096 px, ready to draw. `hdr`: with the photo's gain map, so its bright parts shine as in Photos.
    nonisolated static func decode(_ data: Data, hdr: Bool) -> UIImage? {
        if hdr, let bright = HDRPhoto.decode(data, maxPixels: 4096) { return UIImage(cgImage: bright) }
        var c = UIImageReader.Configuration()
        c.prefersHighDynamicRange = hdr
        c.preparesImagesForDisplay = true
        c.preferredThumbnailSize = CGSize(width: 4096, height: 4096)
        return UIImageReader(configuration: c).image(data: data)
    }

    func load(_ id: String) async -> UIImage? {
        if let hit = cache.first(where: { $0.0 == id })?.1 { return hit }
        guard Self.canLoad(id) else { return nil }
        let t = running[id] ?? Task {
            guard let url = ImmichClient.shared.originalURL(id), let data = try? await ImmichClient.shared.data(url) else { return nil }
            if await Task.detached(priority: .utility, operation: { DepthMaps(data: data) != nil }).value {
                depthData.removeAll { $0.0 == id }; depthData.append((id, data)); if depthData.count > 2 { depthData.removeFirst() }
            }
            return await Task.detached(priority: .userInitiated) { () -> UIImage? in
                #if targetEnvironment(simulator)
                Self.decode(data, hdr: false)               // der Simulator zeichnet HDR-Bilder schwarz
                #else
                Self.decode(data, hdr: true)
                #endif
            }.value
        }
        running[id] = t
        let img = await t.value
        running[id] = nil
        // two decoded originals at most (up to 4096 px with HDR: tens of MB each)
        if let img { cache.removeAll { $0.0 == id }; cache.append((id, img)); if cache.count > 2 { cache.removeFirst() } }
        return img
    }
}

/// Bild mit Pinch-Zoom, Doppeltipp und Verschieben.
private struct ZoomableImage: View {
    let asset: Asset
    @Binding var chrome: Bool
    let fit: ViewerFit
    var live: LiveMode = .live
    var analysis: PhotoAnalysis? = nil
    let spatial: SpatialState
    let stage: ViewerStage
    var onPinchClose: () -> Void = {}
    @State private var exposure: UIImage?
    @State private var scale: CGFloat = 1
    @State private var playLive = false
    /// the preview below (loaded by ViewerStill) and the original above it (photos on this iPhone only)
    @State private var preview: UIImage?
    @State private var full: UIImage?
    /// Shown in place of the photo while spatial scenes are on
    @State private var scene: SpatialScene?
    @State private var finger = SpatialFinger()
    @Environment(AppModel.self) private var app
    /// Apples „Vitality“: beim Hinwischen bewegt sich ein Live Photo einmal kurz (stumm), dann steht das Foto
    /// Der Clip wird vorher geladen (sonst ist das feste Zeitfenster beim Streamen oft vorbei, bevor ein Bild kommt).
    @State private var vitality: URL?
    @State private var vitalityShown = false

    var body: some View {
        let ratio = shownRatio
        let actions = ZoomArea.Actions(tap: { withAnimation(.easeInOut(duration: 0.2)) { chrome.toggle() } },
                                       hold: holds ? { held($0) } : nil, close: onPinchClose)
        PhotoZoom(ratio: ratio, pixels: full.map { $0.size.width * $0.scale } ?? 0, active: analysis != nil, scale: $scale, actions: actions) {
            layers.environment(app)
        }
        .restingFit(fit.transform(ratio: ratio), zoomed: scale > 1.01, chrome: $chrome)
        .overlay(alignment: .bottom) {
            // ohne Server: gespeicherte Vorschau statt Original (wie Apple bei „Speicher optimieren“)
            if Connectivity.shared.serverOffline && chrome && !stage.infoVisible && scale <= 1.01 && !OriginalImages.canLoad(asset.id) {
                OfflineBadge(text: String(localized: "Offline – Vorschau, Original nicht verfügbar")).padding(.bottom, 170)
            }
        }
        .task(id: live) {
            guard live == .longExposure, exposure == nil, let v = asset.livePhotoVideoId else { return }
            exposure = await LiveClip.longExposure(v)
        }
        .task(id: analysis != nil) {
            guard app.autoplay, analysis != nil, asset.isLivePhoto, live == .live, !vitalityShown, let v = asset.livePhotoVideoId else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let f = await LiveClip.file(v), !Task.isCancelled else { return }
            vitalityShown = true
            withAnimation(.easeIn(duration: 0.15)) { vitality = f }
            // falls das Ende-Signal ausbleibt
            try? await Task.sleep(for: .seconds(3))
            if vitality != nil { withAnimation(.easeOut(duration: 0.3)) { vitality = nil } }
        }
        .task(id: wantsOriginal) {
            // only photos on this iPhone: an item only in Drime keeps its preview (no download for viewing)
            guard wantsOriginal, full == nil, OriginalImages.canLoad(asset.id) else { return }
            // whoever zooms in waits for it; else it is time enough once nobody swipes on
            if scale <= ViewerZoom.slack { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled, let img = await OriginalImages.shared.load(asset.id) else { return }
            withAnimation(.easeOut(duration: 0.2)) { full = img }
        }
        .task(id: wantsScene) { await showScene() }
    }

    /// The photo on screen: always, or, as chosen in the settings, only once somebody zooms in
    private var wantsOriginal: Bool { analysis != nil && (scale > ViewerZoom.slack || app.alwaysOriginal) }

    private var wantsScene: Bool { spatial.on && analysis != nil && spatial.offeredID == asset.id }

    private func showScene() async {
        guard wantsScene else {
            if scene != nil { withAnimation(.easeOut(duration: 0.35)) { scene = nil } }
            return
        }
        spatial.began(asset.id)
        let made = await SpatialScenes.shared.scene(asset.id)
        spatial.ended(asset.id)
        guard !Task.isCancelled, wantsScene else { return }
        if let made { Haptics.light(); scene = made } else {
            withAnimation { spatial.on = false }
            app.toast(String(localized: "Räumliche Szene nicht möglich"))
        }
    }

    /// Aspect ratio the page fits: the loaded picture's own, else the catalog's
    private var shownRatio: CGFloat {
        ViewerRatio.of(full) ?? ViewerRatio.of(preview ?? ImageCache.shared.get("\(asset.id)-preview")) ?? max(0.05, CGFloat(asset.ratio))
    }

    /// Everything that lies over each other in the frame of the fitted photo
    private var layers: some View {
        ZStack {
            ViewerStill(id: asset.id, image: $preview)
            // sharp when zoomed, and as bright as Photos shows it
            if let original = full {
                Image(uiImage: original).resizable().scaledToFit().allowedDynamicRange(.high).transition(.opacity)
            }
            // (its view is only built once there is something to select in the photo)
            if let analysis, let found = analysis.analysis(asset.id), scene == nil, !playLive, live != .loop, live != .bounce {
                AnalysisOverlay(analysis: found, chrome: chrome, lookUp: analysis.lookUp)
            }
            if let movie = asset.livePhotoVideoId { motion(movie) }
            // its first frame is the photo itself, then the light runs over it and it gains depth; zoomed in, the
            // original takes over (the scene is only as sharp as the screen)
            if let scene {
                SpatialPhotoView(scene: scene, finger: finger, paused: scale > 1.01 || spatial.covered)
                    .id(ObjectIdentifier(scene))
                    .opacity(scale > 1.01 ? 0 : 1)
                    .animation(.easeInOut(duration: 0.2), value: scale > 1.01)
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            } else if wantsScene {
                SpatialShimmer().transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .contentShape(.rect)
    }

    /// What moves of a Live Photo, by the effect chosen for it
    @ViewBuilder private func motion(_ movie: String) -> some View {
        if live == .loop || live == .bounce {
            LiveEffectPlayer(videoID: movie, bounce: live == .bounce).id(movie + live.rawValue)
        } else if live == .longExposure {
            if let exposure { Image(uiImage: exposure).resizable().scaledToFit() } else { LoadingIndicator().tint(.white) }
        } else if live == .live, playLive {
            LoopingVideo(id: movie)
        } else if live == .live, let clip = vitality {
            VitalityVideo(url: clip) { withAnimation(.easeOut(duration: 0.3)) { vitality = nil } }.transition(.opacity)
        }
    }

    private var holds: Bool { scene != nil || asset.isLivePhoto && live == .live }

    /// Live Photo plays while it is held. (It used to start with the first touch – every swipe and tap on a Live Photo
    /// built a player and loaded its movie.)
    /// With a spatial scene on, the finger moves the scene instead.
    private func held(_ h: ZoomHold) {
        switch h {
        case .began where scene != nil: Haptics.soft(); finger.way = .zero
        case .began: if holds { Haptics.medium(); playLive = true }
        case .moved(let way): if finger.way != nil { finger.way = way }
        case .ended: finger.way = nil; playLive = false
        }
    }
}

private struct VideoPage: View {
    let asset: Asset
    let video: VideoState
    @Binding var chrome: Bool
    let fit: ViewerFit
    let isCurrent: Bool
    var onPinchClose: () -> Void = {}
    @Environment(AppModel.self) private var app
    @State private var scale: CGFloat = 1
    @State private var preview: UIImage?

    var body: some View {
        let shown = video.id == asset.id      // the player is this page's
        let ratio = (shown ? video.presentationRatio : nil) ?? ViewerRatio.of(preview) ?? ViewerRatio.of(asset)
        // the notes lie over it and keep their size
        PhotoZoom(ratio: ratio, active: isCurrent, scale: $scale,
                  actions: .init(tap: { withAnimation(.easeInOut(duration: 0.2)) { chrome.toggle() } }, close: onPinchClose)) {
            ZStack {
                ViewerStill(id: asset.id, image: $preview)
                if shown, !video.unplayable, let player = video.player { PlayerSurface(player: player) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .restingFit(fit.transform(ratio: ratio), zoomed: scale > 1.01, chrome: $chrome)
        .overlay {
            if shown, video.unplayable { UnplayableVideoNote() }
            else if shown, video.buffering { LoadingIndicator().tint(.white).allowsHitTesting(false).accessibilityIdentifier("video.buffering") }
            else if !shown, Connectivity.shared.serverOffline {
                VStack(spacing: 10) {
                    Image(systemName: "play.slash.fill").font(.system(size: 40))
                    Text(String(localized: "Video braucht Verbindung zum Server")).font(.headline)
                }
                .foregroundStyle(.white).shadow(radius: 6)
            }
        }
        .onChange(of: Connectivity.shared.serverOffline) { _, off in
            if isCurrent, !off, video.id.isEmpty || video.id == asset.id { video.attach(asset); if app.autoplay { video.play() } }
        }
    }
}

private extension View {
    /// Keep the zoomed image full-size even when the user brings the controls back.
    /// Taps in the margins beside a fitted image still toggle the controls.
    func restingFit(_ fit: PageFit, zoomed: Bool, chrome: Binding<Bool>) -> some View {
        scaleEffect(zoomed ? 1 : fit.scale)
            .offset(zoomed ? .zero : fit.offset)
            .ignoresSafeArea()
            .animation(.easeInOut(duration: 0.2), value: zoomed)
            .background {
                Color.clear.contentShape(.rect).ignoresSafeArea().onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) { chrome.wrappedValue.toggle() }
                }
            }
            .onChange(of: zoomed) { _, zoomed in
                if zoomed, chrome.wrappedValue { withAnimation(.easeInOut(duration: 0.2)) { chrome.wrappedValue = false } }
            }
    }
}

struct OfflineBadge: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "wifi.slash")
            .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
    }
}

/// Statt schwarzem Bild: Video ist auf dem iPhone nicht abspielbar – und wie der Server-Admin es lösen kann.
private struct UnplayableVideoNote: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "play.slash.fill").font(.system(size: 40))
            Text(String(localized: "Dieses Video kann das iPhone nicht abspielen")).font(.headline)
            Text(String(localized: "iOS doesn’t support this file format (e.g. HEVC tagged “hev1”, VP9 or AV1). The original is safe in Drime: share it to an app that can play it, or convert it to H.264."))
                .font(.footnote).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.85))
        }
        .foregroundStyle(.white).shadow(radius: 6)
        .padding(24)
        .frame(maxWidth: 420)
        .background(.black.opacity(0.55), in: .rect(cornerRadius: 22))
        .padding(20)
    }
}

/// Live-Photo-Video stumm in Schleife (beim Gedrückthalten).
private struct LoopingVideo: UIViewRepresentable {
    let id: String
    var muted = false
    func makeUIView(context: Context) -> PlayerView {
        let v = PlayerView()
        let c = context.coordinator, muted = muted, id = id
        c.task = Task { @MainActor [weak v] in
            guard let av = await MediaSource.shared.playable(id), let v, !Task.isCancelled else { return }
            let p = AVQueuePlayer(); p.isMuted = muted
            c.looper = AVPlayerLooper(player: p, templateItem: AVPlayerItem(asset: av))
            v.layer0.player = p; v.layer0.videoGravity = .resizeAspect
            p.play()
        }
        return v
    }
    func updateUIView(_ uiView: PlayerView, context: Context) {}
    func makeCoordinator() -> Coord { Coord() }
    final class Coord { var looper: AVPlayerLooper?; var task: Task<Void, Never>?; deinit { task?.cancel() } }
    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var layer0: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

/// Apples „Vitality“: einmal die Bewegung bis zum Foto-Zeitpunkt (Mitte des Live-Clips), stumm, dann `done`.
private struct VitalityVideo: UIViewRepresentable {
    let url: URL
    // @MainActor: der Beobachter läuft auf der Hauptwarteschlange; so gilt der Abschluss als sicher weitergebbar (Swift 6 / neues SDK)
    let done: @MainActor () -> Void
    func makeUIView(context: Context) -> LoopingVideo.PlayerView {
        let v = LoopingVideo.PlayerView()
        let item = AVPlayerItem(url: url)
        let p = AVPlayer(playerItem: item); p.isMuted = true
        v.layer0.player = p; v.layer0.videoGravity = .resizeAspect
        let c = context.coordinator, done = done
        c.player = p
        c.end = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { _ in
            MainActor.assumeIsolated { done() }
        }
        c.task = Task { @MainActor in
            let d = (try? await item.asset.load(.duration).seconds) ?? 0
            guard !Task.isCancelled else { return }
            let mid = d > 0.5 ? d / 2 : max(d, 0.1)
            item.forwardPlaybackEndTime = CMTime(seconds: mid, preferredTimescale: 600)
            await p.seek(to: CMTime(seconds: max(0, mid - 1.3), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled else { return }
            p.play()
        }
        return v
    }
    func updateUIView(_ uiView: LoopingVideo.PlayerView, context: Context) {}
    static func dismantleUIView(_ uiView: LoopingVideo.PlayerView, coordinator: Coord) {
        coordinator.task?.cancel()
        coordinator.task = nil
        coordinator.player?.pause()
        coordinator.player?.replaceCurrentItem(with: nil)
        if let e = coordinator.end { NotificationCenter.default.removeObserver(e) }
    }
    func makeCoordinator() -> Coord { Coord() }
    final class Coord { var player: AVPlayer?; var end: NSObjectProtocol?; var task: Task<Void, Never>? }
}

/// Info wie in Fotos, inline unter dem Foto: Nachschlagen, Untertitel, eine Karte mit Datum, Dateiname, Kamera
/// und Größe, dann der Ort; danach Personen, Alben und Kommentare.
private struct InfoPanel: View {
    let asset: Asset
    /// The info is open or opening. Before that the panel is only laid out (date, caption), so the first swipe finds
    /// it ready; map, people, albums and sizes are loaded once it is up.
    let active: Bool
    /// nil = nichts zum Nachschlagen im Foto
    var lookUp: (() -> Void)? = nil
    /// Beside the photo: what the edges of the screen take of it (nil: below the photo)
    var edges: EdgeInsets? = nil
    /// On an iPad the info is a card with a title of its own
    var close: (() -> Void)? = nil
    /// The spring has come to rest: now the expensive cards
    @State private var full = false
    @Environment(AppModel.self) private var app
    @State private var dto: AssetDTO?
    @State private var nearby = NearbyPhotos()
    /// Something was taken out of it with Clean Up
    @State private var cleanedUp = false
    @State private var albums: [AlbumDTO] = []
    @State private var naming: PersonDTO?
    @State private var newName = ""
    @State private var caption = ""
    @State private var sheet: ActionSheet?
    /// album, person or a list of photos opened from the info (in a sheet – the info itself is only half a screen)
    @State private var route: CollectionRoute?
    @FocusState private var editingCaption: Bool
    /// Typed in, not saved yet
    @State private var captionOpen = false
    @State private var savedCaption: String?

    /// Photos of shared albums can't be changed here
    private var viewOnly: Bool { PhotoIndex.shared.isShared(asset.id) }

    /// Photos' cards: #1C1C1E
    fileprivate static let card = Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let close {
                    HStack {
                        Text("Info").font(.system(size: 22, weight: .bold))
                        Spacer()
                        Button(role: .close, action: close) {
                            Image(systemName: "xmark").font(.system(size: 19, weight: .medium)).frame(width: 44, height: 36, alignment: .trailing).contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("info.close")
                    }
                }
                if let lookUp {
                    Button(action: lookUp) {
                        HStack(spacing: 12) {
                            Image(systemName: "sparkle.magnifyingglass").font(.system(size: 20)).foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(String(localized: "Nachschlagen")).font(.system(size: 16, weight: .semibold))
                                Text(String(localized: "Pflanze, Tier, Sehenswürdigkeit oder Kunstwerk im Foto")).font(.system(size: 13)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        }
                        .padding(14)
                        .background(Self.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                TextField(String(localized: "Untertitel hinzufügen"), text: $caption, axis: .vertical)
                    .font(.system(size: 17))
                    .focused($editingCaption)
                    .submitLabel(.done)
                    .disabled(viewOnly)
                    .onChange(of: editingCaption) { _, f in if f { captionOpen = true } else { saveCaption() } }
                    .onDisappear { if captionOpen { saveCaption() } }
                    // the app is left while typing: iOS may end it there
                    .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                        if captionOpen { saveCaption(); captionOpen = true }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 13)
                    .background(Self.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                metaCard
                if full {
                    StorageCard(asset: asset)
                    mapCard
                    peopleRow
                    albumsRow
                }
            }
            .padding(.horizontal, 16).padding(.top, 16 + (edges?.top ?? 0)).padding(.trailing, edges?.trailing ?? 0)
            .padding(.bottom, edges.map { $0.bottom + 16 } ?? 120)   // room for the toolbar that stays over the info
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .task(id: active) {
            guard active else { return }
            // the text can come while the panel is still moving; everything that lays out anew waits for its rest
            if dto == nil {
                let d = try? await ImmichClient.shared.asset(asset.id)
                dto = d
                if caption.isEmpty { caption = d?.exifInfo?.description ?? "" }
            }
            if !full {
                try? await Task.sleep(for: .milliseconds(380))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.2)) { full = true }
            }
            cleanedUp = await EditState.saved(for: asset.id)?.cleanup.isEmpty == false
            albums = (try? await ImmichClient.shared.albums(containing: asset.id)) ?? []
        }
        .actionSheets($sheet)
        .sheet(isPresented: Binding(get: { route != nil }, set: { if !$0 { route = nil } })) {
            if let route {
                NavigationStack {
                    CollectionDetail(route: route, model: CollectionsModel())
                        .toolbar { ToolbarItem(placement: .topBarLeading) { Button(role: .close) { self.route = nil } } }
                        .navigationDestination(for: CollectionRoute.self) { r in CollectionDetail(route: r, model: CollectionsModel()) }
                }
                .preferredColorScheme(.dark)
            }
        }
        // naming with contact suggestions (the same prompt as on the person's page)
        .sheet(item: $naming) { p in
            PersonNamePrompt(title: String(localized: "Name hinzufügen"), text: "") { n, contact in
                if let contact { ContactLinks.set(contact.id, for: p.id) }
                var f: [String: String] = [:]
                if !n.isEmpty { f["name"] = n }
                if let b = contact?.birthDate { f["birthDate"] = b }
                let id = p.id, fields = f
                Task {
                    if !fields.isEmpty { try? await ImmichClient.shared.updatePerson(id, fields) }
                    dto = try? await ImmichClient.shared.asset(asset.id)
                }
            }
        }
    }

    /// Photos: weekday • date • time
    private var dateLine: String {
        [Fmt.weekday.string(from: asset.date), Fmt.dayMonthYear.string(from: asset.date), Fmt.time.string(from: asset.date)]
            .joined(separator: " • ")
    }

    /// One card like Photos: date with "Adjust" and file name, then camera (or "Screenshot") with the format,
    /// lens, megapixels • pixels • size, and the exposure values when there are any.
    private var metaCard: some View {
        let e = dto?.exifInfo
        let ext = ((dto?.originalFileName ?? "") as NSString).pathExtension.uppercased()
        let format = ["HEIC": "HEIF", "JPG": "JPEG", "JPEG": "JPEG", "PNG": "PNG", "MOV": "MOV", "MP4": "MP4", "DNG": "RAW"][ext] ?? ext
        let w = e?.exifImageWidth ?? 0, h = e?.exifImageHeight ?? 0
        let mp = Int((w * h / 1_000_000).rounded())
        let size = e?.fileSizeInByte.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? ""
        // its size stands in the storage card, which a photo of a shared album has not got
        let line = [mp > 0 ? "\(mp) MP" : nil, w > 0 ? "\(Int(w)) × \(Int(h))" : nil, PhotoIndex.shared.isShared(asset.id) ? size.nonEmpty : nil].compactMap { $0 }.joined(separator: " • ")
        let source = Provenance.source(dto?.originalFileName, make: e?.make)
        let screen = source.map(Provenance.isScreen) ?? false
        let camera = [e?.make, e?.model].compactMap { $0 }.joined(separator: " ").nonEmpty
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(dateLine).font(.system(size: 15, weight: .semibold))
                    if !fileName.isEmpty { Text(fileName).font(.system(size: 15)).foregroundStyle(.secondary) }
                }
                Spacer()
                if !viewOnly { Button(String(localized: "Anpassen")) { sheet = .dateTime([asset]) }.font(.system(size: 15)) }
            }
            .padding(14)
            Divider().padding(.leading, 14)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(screen ? (source ?? "") : (camera ?? String(localized: "Unbekannte Kamera")))
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    // "HDR": the original is shown right now, with its full brightness
                    ForEach([OriginalImages.shared.cached(asset.id)?.isHighDynamicRange == true ? "HDR" : "", format].filter { !$0.isEmpty }, id: \.self) { f in
                        Text(verbatim: f).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color(white: 0.24)))
                    }
                    if screen { Image(systemName: "camera.viewfinder").font(.system(size: 15)).foregroundStyle(.secondary) }
                }
                .padding(.bottom, 4)
                Text(e?.lensModel ?? String(localized: "Keine Objektivinformationen")).font(.system(size: 15))
                    .foregroundStyle(e?.lensModel == nil ? .secondary : .primary)
                if !line.isEmpty { Text(line).font(.system(size: 15)).foregroundStyle(.secondary) }
                if let source, !screen {
                    Label(source, systemImage: "square.and.arrow.down").font(.system(size: 15)).foregroundStyle(.secondary)
                }
                if cleanedUp {
                    let title = "Edited with Clean Up"
                    Button(title, systemImage: "eraser") { route = .assets(title: title, ids: [asset.id]) }
                        .font(.system(size: 15)).foregroundStyle(.secondary).buttonStyle(.plain)
                }
            }
            .padding(14)
            let values: [String] = ([e?.iso.map { "ISO \(Int($0))" }, e?.focalLength.map { "\(Int($0)) mm" },
                          e?.fNumber.map { String(format: "ƒ%.1f", $0) }, e?.exposureTime.map { "\($0) s" }] as [String?]).compactMap { $0 }
            if !values.isEmpty {
                Divider().padding(.leading, 14)
                HStack(spacing: 0) {
                    ForEach(Array(values.enumerated()), id: \.offset) { i, v in exif(v, last: i == values.count - 1) }
                }
                .padding(.vertical, 12)
            }
        }
        .background(Self.card)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// Personen auf dem Foto (wie Apple: Gesichter mit Namen, unbenannte mit „Name hinzufügen“).
    @ViewBuilder private var peopleRow: some View {
        let people = (dto?.people ?? []).filter { $0.isHidden != true }
        if !people.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "Personen")).font(.system(size: 15, weight: .semibold)).foregroundStyle(.secondary)
                ScrollView(.horizontal) {
                    HStack(spacing: 16) {
                        ForEach(people) { p in
                            if p.name.isEmpty {
                                Button { newName = ""; naming = p } label: { face(p, String(localized: "Name hinzufügen")) }.buttonStyle(.plain)
                            } else {
                                Button { route = .person(PersonRef(id: p.id, name: p.name)) } label: { face(p, p.name) }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        // wie Fotos (REA: PXPhotoKitPersonMakeKeyPhotoActionPerformer)
                                        Button("Als Titelbild für \(p.name)", systemImage: "person.crop.square") {
                                            Task {
                                                do {
                                                    let api = ImmichClient.shared
                                                    func fetch() async -> Data? {
                                                        guard let base = api.personThumbURL(p.id) else { return nil }
                                                        // eigene Adresse je Abfrage, sonst antwortet der URL-Cache mit dem alten Bild
                                                        return try? await api.data(base.appending(queryItems: [URLQueryItem(name: "t", value: UUID().uuidString)]))
                                                    }
                                                    let before = await fetch()
                                                    try await api.updatePerson(p.id, ["featureFaceAssetId": asset.id])
                                                    app.toast(String(localized: "Titelbild festgelegt"))
                                                    // Server rechnet das Personenbild im Hintergrund neu – erst neu zeigen, wenn es da ist
                                                    for _ in 0..<20 {
                                                        try? await Task.sleep(for: .milliseconds(600))
                                                        if let now = await fetch(), now != before { break }
                                                    }
                                                    ImageCache.shared.bumpPerson(p.id)
                                                } catch { app.toast(String(localized: "Hat nicht geklappt")) }
                                            }
                                        }
                                        Button("Das ist nicht \(p.name)", systemImage: "person.crop.circle.badge.xmark") {
                                            Task {
                                                do {
                                                    try await ImmichClient.shared.notThisPerson(asset: asset.id, person: p.id)
                                                    app.toast(String(localized: "Aus „\(p.name)“ entfernt"))
                                                } catch { app.toast(String(localized: "Hat nicht geklappt")) }
                                                dto = try? await ImmichClient.shared.asset(asset.id)
                                            }
                                        }
                                    }
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    private func face(_ p: PersonDTO, _ title: String) -> some View {
        VStack(spacing: 6) {
            PersonThumb(id: p.id).frame(width: 60, height: 60).clipShape(Circle())
            Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1).frame(width: 76)
                .foregroundStyle(p.name.isEmpty ? Color.blue : .primary)
        }
    }

    /// In welchen Alben das Foto liegt (Apple: „In Alben“).
    @ViewBuilder private var albumsRow: some View {
        if !albums.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(albums.count == 1 ? String(localized: "In Album") : String(localized: "In \(albums.count) Alben")).font(.system(size: 15, weight: .semibold)).foregroundStyle(.secondary)
                ScrollView(.horizontal) {
                    HStack(spacing: 12) {
                        ForEach(albums) { al in
                            Button { route = .album(AlbumRef(id: al.id, name: al.albumName)) } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Group { if let t = al.albumThumbnailAssetId { AssetThumb(id: t) } else { Color(white: 0.16) } }
                                        .frame(width: 86, height: 86).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    Text(al.albumName).font(.system(size: 12, weight: .medium)).lineLimit(1).frame(width: 86, alignment: .leading)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    private var fileName: String { ((dto?.originalFileName ?? "") as NSString).deletingPathExtension }

    private func exif(_ v: String, last: Bool) -> some View {
        Text(v).font(.system(size: 13)).foregroundStyle(.secondary).frame(maxWidth: .infinity)
            .overlay(alignment: .trailing) { if !last { Rectangle().fill(Color(white: 0.3)).frame(width: 1, height: 16) } }
    }

    @ViewBuilder private var mapCard: some View {
        if let lat = dto?.exifInfo?.latitude, let lon = dto?.exifInfo?.longitude, !(lat == 0 && lon == 0) {
            VStack(spacing: 0) {
                Map(initialPosition: .region(MKCoordinateRegion(center: .init(latitude: lat, longitude: lon),
                                                                latitudinalMeters: 1500, longitudinalMeters: 1500)),
                    interactionModes: []) {
                    nearby.pins
                    Annotation("", coordinate: .init(latitude: lat, longitude: lon), anchor: .bottom) {
                        AssetThumb(id: asset.id).frame(width: 48, height: 48)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white, lineWidth: 3))
                    }
                }
                .frame(height: 170)
                HStack {
                    Text([dto?.exifInfo?.city, dto?.exifInfo?.country].compactMap { $0 }.joined(separator: ", "))
                        .font(.system(size: 15)).foregroundStyle(.secondary)
                    Spacer()
                    if !viewOnly { Button(String(localized: "Anpassen")) { sheet = .location([asset]) } }
                }
                .padding(14)
                NearbyRow(nearby: nearby, of: asset.id, at: CLLocation(latitude: lat, longitude: lon)) { route = .assets(title: String(localized: "Nearby"), ids: $0) }
            }
            .background(Self.card)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        } else if !viewOnly {
            // Photos: a plain blue "Add a location…" under the card
            Button { sheet = .location([asset]) } label: {
                Label(String(localized: "Ort hinzufügen"), systemImage: "mappin.and.ellipse")
                    .font(.system(size: 15)).frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }
            .background(Self.card)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func saveCaption() {
        captionOpen = false
        let text = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        // against what was saved last, not what was there when the info opened: else going back to the first text is lost
        guard text != savedCaption ?? dto?.exifInfo?.description ?? "" else { return }
        savedCaption = text
        Task { try? await ImmichClient.shared.raw("assets/\(asset.id)", method: "PUT", body: ImmichClient.shared.json(["description": text])) }
    }
}

extension String { var nonEmpty: String? { isEmpty ? nil : self } }

/// Woher ein Foto stammt – aus dem Dateinamen, wie ihn Apps beim Speichern vergeben (Apple: „Gespeichert aus …“).
enum Provenance {
    /// Bildschirmfoto/-aufnahme statt gespeicherter Datei (Symbol)
    static func isScreen(_ s: String) -> Bool { s == String(localized: "Bildschirmfoto") || s == String(localized: "Bildschirmaufnahme") }
    static func source(_ fileName: String?, make: String?) -> String? {
        guard let n = fileName?.lowercased(), !n.isEmpty else { return nil }
        let app: String?
        if n.contains("-wa") || n.hasPrefix("whatsapp") { app = "WhatsApp" }
        else if n.hasPrefix("screenshot") || n.hasPrefix("bildschirmfoto") || n.hasPrefix("simulator screenshot") { return String(localized: "Bildschirmfoto") }
        else if CatalogRules.isScreenRecording(n) { return String(localized: "Bildschirmaufnahme") }
        else if n.hasPrefix("fb_img") || n.hasPrefix("fb_vid") { app = "Facebook" }
        else if n.hasPrefix("received_") { app = "Messenger" }
        else if n.hasPrefix("snapchat-") { app = "Snapchat" }
        else if n.hasPrefix("signal-") { app = "Signal" }
        else if n.hasPrefix("telegram") || (n.hasPrefix("photo_") && n.contains("_20")) { app = "Telegram" }
        else if n.contains("instagram") { app = "Instagram" }
        else if n.contains("tiktok") || n.hasPrefix("snaptik") || n.hasPrefix("ssstik") { app = "TikTok" }
        else if n.hasPrefix("threema") { app = "Threema" }
        else if make == nil, n.hasSuffix(".png"), n.hasPrefix("img_") { return String(localized: "Bildschirmfoto") }
        else { app = nil }
        return app.map { String(localized: "Gespeichert aus \($0)") }
    }
}

