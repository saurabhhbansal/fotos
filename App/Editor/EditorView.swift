import SwiftUI

/// Bearbeiten wie in Fotos (iOS 26), for photos, Live Photos and videos: Anpassen · Filter · Zuschneiden and the tabs
/// the item itself brings along. The picture is `EditorStage`, the settings and the rendering `EditSession`.
struct EditorView: View {
    let asset: Asset
    let onDone: (Asset) -> Void
    @State private var session: EditSession
    @State private var mode: Mode
    /// Everything but the dial steps back while a value is set
    @State private var scrubbing = false
    @State private var confirmDiscard = false
    @State private var confirmRestore = false
    @State private var saveError: String?
    @State private var geo: Geo = .straighten
    @State private var aspect: AspectChoice = .free
    @State private var aspectWide = false
    /// Crop shows the aspect ratios instead of the ruler
    @State private var aspects = false
    @State private var levelNote: String?
    @State private var styleTool: StyleTool = .palette
    @State private var portraitPane: PortraitPane = .aperture
    @State private var markup: MarkupSheet?
    /// shown in place by the viewer (fades in and out like Photos), see EditorDismissAction
    @Environment(\.editorDismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var height
    @Environment(AppModel.self) private var app
    @AppStorage(EditorLook.key) private var look: EditorLook = .system

    enum Mode: String, CaseIterable { case video = "Video", live = "Live", portrait = "Porträt", adjust = "Anpassen", filter = "Filter", styles = "Stile", crop = "Zuschneiden", clean = "Clean Up" }
    enum Geo: String, CaseIterable { case straighten = "Begradigen", vertical = "Vertikal", horizontal = "Horizontal" }
    enum StyleTool: String, CaseIterable { case palette, texture, grain }
    struct MarkupSheet: Identifiable { let id = UUID(); let image: UIImage; let drawing: Data?; let canvas: CGSize? }

    init(asset: Asset, onDone: @escaping (Asset) -> Void) {
        self.asset = asset; self.onDone = onDone
        _session = State(initialValue: EditSession(asset: asset))
        _mode = State(initialValue: asset.isVideo ? .video : .adjust)
    }

    /// iPhone on its side: the tools stand next to the photo instead of below it.
    private var sideways: Bool { height == .compact }

    var body: some View {
        let layout = sideways ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        VStack(spacing: 0) {
            topBar
            if session.savesCopy && session.ready {
                Text("Edits will be saved as a new photo.").font(.footnote).foregroundStyle(.secondary).padding(.bottom, 8)
                    .opacity(scrubbing ? 0 : 1)
            }
            if mode == .crop { cropNote }
            layout {
                EditorStage(session: session, playing: mode == .video, focusing: mode == .portrait && portraitActive, marking: mode == .clean && AIEditor.shared.hasKey,
                            ratio: fixedRatio, dialing: mode == .crop && scrubbing)
                VStack(spacing: 0) {
                    controls.transition(.opacity)
                    modeBar.opacity(scrubbing ? 0 : 1).disabled(session.cleaning)
                }
                .frame(maxWidth: sideways ? 380 : .infinity)
                .disabled(!session.ready)
            }
        }
        .allowsHitTesting(!session.saving)
        .animation(.easeInOut(duration: 0.2), value: scrubbing)
        .background { (mode == .crop ? Self.cropBack : Color(uiColor: .systemBackground)).ignoresSafeArea() }
        .ignoresSafeArea(.container, edges: .bottom)        // Photos' mode bar stands 16 pt above the screen's edge
        .dynamicTypeSize(...DynamicTypeSize.xLarge)     // like the system's own bars
        .preferredColorScheme(look.scheme)
        .onAppear { app.editorScheme = look.scheme }
        .onChange(of: look) { _, l in app.editorScheme = l.scheme }
        .onDisappear { app.editorScheme = nil }
        .task { await session.load() }
        .onDisappear { if markup == nil { session.close() } }     // not when Markup covers it
        .onChange(of: mode) { old, new in modeChanged(new) }
        .onChange(of: scrubbing) { _, on in session.interacting = on }
        .alert("Couldn’t Save Changes", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(saveError ?? "") }
        .fullScreenCover(item: $markup) { m in
            MarkupEditor(image: m.image, drawing: m.drawing, canvas: m.canvas) { data, size in
                var s = session.state
                s.markup = data; s.markupCanvas = data == nil ? nil : size
                s.markupFrame = data == nil ? nil : s.currentMarkupFrame
                session.state = s
            }
        }
        .confirmationDialog(String(localized: "Original wiederherstellen?"), isPresented: $confirmRestore, titleVisibility: .visible) {
            Button(String(localized: "Original wiederherstellen"), role: .destructive) { finish { try await session.restore() } }
        } message: { Text(String(localized: "Alle Änderungen an diesem Foto werden entfernt.")) }
    }

    private func modeChanged(_ m: Mode) {
        session.wantsCrop = m == .crop
        session.marking = m == .clean
        if m != .video { session.video?.pause() }
        levelNote = nil; aspects = false
    }

    /// Save or revert, then back to the viewer. A "Don't Allow" in iOS' question leaves everything as it is.
    private func finish(_ work: @escaping () async throws -> Asset) {
        Task {
            do {
                let result = try await work()
                Haptics.success()
                onDone(result); dismiss()
            } catch {
                if !PhotoEdits.declined(error) { Haptics.error(); saveError = error.localizedDescription }
            }
        }
    }

    // MARK: Kopf

    private var topBar: some View {
        HStack(spacing: 12) {
            circle("xmark") { if session.changed { confirmDiscard = true } else { dismiss() } }
                .accessibilityLabel(String(localized: "Abbrechen")).accessibilityIdentifier("editor.cancel")
                .confirmationDialog(String(localized: "Möchtest du deine Änderungen wirklich verwerfen?"), isPresented: $confirmDiscard, titleVisibility: .visible) {
                    Button(String(localized: "Änderungen verwerfen"), role: .destructive) { dismiss() }
                }
                .disabled(session.saving)
            if mode == .crop { cropTools } else { editTools }
            doneButton
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 16).padding(.bottom, 8)
        .opacity(scrubbing ? 0 : 1)
    }

    private var doneButton: some View {
        Button { finish { try await session.save() } } label: {
            Image(systemName: "checkmark").font(.system(size: 18, weight: .medium))
                .foregroundStyle(session.changed ? Color.black : .primary).opacity(session.changed ? 1 : 0.35)
                .frame(width: Self.bar, height: Self.bar).contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.tint(session.changed ? .yellow : nil).interactive(session.changed), in: .circle)
        .accessibilityLabel(String(localized: "Fertig")).accessibilityIdentifier("editor.done")
        .disabled(!session.changed || !session.ready || session.saving || session.cleaning)
    }

    /// Behind the photo while cropping, as in Photos
    private static let cropBack = Color(uiColor: CropView.back)

    /// Under the bar in Crop: Reset once something is cut or turned, before that Auto (levels the horizon)
    private var cropNote: some View {
        ZStack {
            if let levelNote {
                Text(levelNote).foregroundStyle(.secondary)
            } else if session.state.croppedOrTurned {
                Button { Haptics.light(); aspect = .free; session.resetCrop() } label: {
                    Text("RESET").foregroundStyle(.yellow).padding(.horizontal, 12).frame(minHeight: 44).contentShape(.rect)
                }
                .buttonStyle(.plain).accessibilityLabel("Reset").accessibilityIdentifier("editor.reset")
            } else {
                Button { level() } label: {
                    Text("AUTO").foregroundStyle(.yellow).padding(.horizontal, 12).frame(minHeight: 44).contentShape(.rect)
                }
                .buttonStyle(.plain).accessibilityLabel("Straighten automatically").accessibilityIdentifier("editor.level")
            }
        }
        .font(.system(size: 17)).lineLimit(1).minimumScaleFactor(0.7)
        .frame(height: 44).frame(maxWidth: .infinity)
        .opacity(scrubbing ? 0 : 1)
        .disabled(!session.ready)
    }

    /// Height of the bar's buttons
    private static let bar: CGFloat = 44

    @ViewBuilder private var editTools: some View {
        HStack(spacing: 8) {
            capsuleItem("arrow.uturn.backward", disabled: !session.canUndo || session.cleaning) { undo() }
                .accessibilityLabel(String(localized: "Widerrufen")).accessibilityIdentifier("editor.undo")
            capsuleItem("arrow.uturn.forward", disabled: !session.history.canRedo || session.cleaning) { redo() }
                .accessibilityLabel("Redo").accessibilityIdentifier("editor.redo")
        }
        .glassEffect(.regular.interactive(), in: .capsule)
        Spacer(minLength: 0)
        Menu { moreMenu } label: { capsuleLabel("ellipsis") }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .disabled(!session.ready || session.cleaning)
            .accessibilityLabel("More").accessibilityIdentifier("editor.more")
    }

    @ViewBuilder private var cropTools: some View {
        HStack(spacing: 8) {
            capsuleItem("arrow.left.and.right.righttriangle.left.righttriangle.right") { Haptics.light(); session.flip() }
                .accessibilityLabel("Flip").accessibilityIdentifier("editor.flip")
            capsuleItem("rotate.left") { 
                Haptics.light(); session.rotateLeft()
                if aspect.turns { aspectWide.toggle() }     // the frame turns with the photo
            }
                .accessibilityLabel("Rotate").accessibilityIdentifier("editor.rotate")
        }
        .glassEffect(.regular.interactive(), in: .capsule)
        Spacer(minLength: 0)
        HStack(spacing: 8) {
            capsuleItem(aspects ? "aspectratio.fill" : "aspectratio") { Haptics.light(); withAnimation(.snappy) { aspects.toggle() } }
                .accessibilityLabel("Aspect Ratio").accessibilityValue(aspect.title(wide: aspectWide))
                .accessibilityAddTraits(aspects ? .isSelected : []).accessibilityIdentifier("editor.aspect")
            Menu { moreMenu } label: { capsuleLabel("ellipsis") }
                .buttonStyle(.plain)
                .disabled(!session.ready)
                .accessibilityLabel("More").accessibilityIdentifier("editor.more")
        }
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    /// The photo as it lies now: turned photos count with their new sides
    private var cropSize: CGSize { EditState.oriented(session.photoSize, session.state.angle) }
    private var fixedRatio: Double? {
        aspect.ratio(cropSize, wide: aspectWide, screen: UIScreen.main.bounds.size).map { Double($0) }
    }
    private func choose(_ a: AspectChoice, wide: Bool? = nil) {
        // a new ratio starts the way the photo lies
        aspectWide = wide ?? (aspect.turns ? aspectWide : cropSize.width > cropSize.height)
        aspect = a
        Haptics.selection()
        if let r = fixedRatio { session.crop(ratio: r) }
    }

    /// Portrait or landscape, below it the ratios (Photos: buttons 31 pt, words 22 pt high)
    private var aspectPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) { orientation(wide: false); orientation(wide: true) }
                .frame(height: AdjustDial.size)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(AspectChoice.allCases) { a in
                            Button { withAnimation(.snappy) { choose(a); proxy.scrollTo(a.id, anchor: .center) } } label: {
                                Text(a.title(wide: a.turns && (aspect.turns ? aspectWide : cropSize.width > cropSize.height)).uppercased())
                                    .font(.system(size: 15)).kerning(0.1).fixedSize()
                                    .foregroundStyle(a == aspect ? Color.primary : .secondary)
                                    .padding(.horizontal, 8).frame(height: 22)
                                    .background(a == aspect ? Color.primary.opacity(0.22) : .clear, in: .capsule)
                                    .frame(height: 44).contentShape(.rect)
                            }
                            .buttonStyle(.plain).id(a.id)
                            .accessibilityLabel(a.title(wide: aspectWide)).accessibilityAddTraits(a == aspect ? .isSelected : [])
                            .accessibilityIdentifier("editor.aspect.\(a.rawValue)")
                        }
                    }
                }
                .contentMargins(.horizontal, 90, for: .scrollContent)
                .scrollIndicators(.hidden)
                .onAppear { proxy.scrollTo(aspect.id, anchor: .center) }
            }
            .frame(height: 44).padding(.top, 11)
        }
        .padding(.top, 8.3).padding(.bottom, 9.7)
    }
    private func orientation(wide: Bool) -> some View {
        let on = aspect.turns && aspectWide == wide
        return Button { if !on { withAnimation(.snappy) { choose(aspect, wide: wide) } } } label: {
            RoundedRectangle(cornerRadius: 3).fill(Color.dialFill)
                .overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(on ? Color.primary : .secondary, lineWidth: 2) }
                .overlay { if on { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)) } }
                .frame(width: wide ? 31 : 21, height: wide ? 21 : 31)
                .frame(width: 44, height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!aspect.turns).opacity(aspect.turns ? 1 : 0.5)
        .accessibilityLabel(wide ? "Horizontal" : "Vertical").accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Photos' menu, row by row. Not here: Extensions (iOS lets only Photos open them). Revert stands at the end.
    @ViewBuilder private var moreMenu: some View {
        Section {
            Button("Copy Edits", systemImage: "slider.horizontal.2.square.on.square") {
                app.toast(EditClipboard.copy(session.state) ? String(localized: "Bearbeitungen kopiert") : String(localized: "Nur Licht, Farbe, Filter und Stil lassen sich kopieren"))
            }
            .disabled(!(session.state.hasColor || session.state.auto))
            Button("Paste Edits", systemImage: "slider.horizontal.2.square.badge.arrow.down") {
                if let clip = EditClipboard.current { session.paste(clip) }
            }
            .disabled(EditClipboard.current == nil)
        }
        Section {
            Button("Save as Duplicate", systemImage: "plus.square.on.square") { saveDuplicate() }.disabled(!session.changed)
        }
        Section {
            Menu("Appearance", systemImage: "circle.lefthalf.filled") {
                Picker("Appearance", selection: $look) { ForEach(EditorLook.allCases) { Text($0.title).tag($0) } }.pickerStyle(.inline).labelsHidden()
            }
        }
        if !asset.isVideo {
            Section {
                Button("Markup", systemImage: "pencil.tip.crop.circle") { openMarkup() }
                if session.state.markup != nil {
                    Button("Remove Markup", systemImage: "pencil.slash") {
                        var s = session.state
                        s.markup = nil; s.markupCanvas = nil; s.markupFrame = nil
                        session.state = s
                    }
                }
            }
        }
        Section {
            Button("Undo", systemImage: "arrow.uturn.backward") { undo() }.disabled(!session.canUndo)
            Button("Redo", systemImage: "arrow.uturn.forward") { redo() }.disabled(!session.history.canRedo)
        }
        if !asset.isVideo {
            Section {
                Toggle(isOn: Binding(get: { session.state.redEye == true }, set: { setRedEye($0) })) { Label("Red Eye", systemImage: "eye.slash") }
            }
        }
        if session.canRestore {
            Section {
                Button("Revert to Original", systemImage: "arrow.uturn.backward.circle", role: .destructive) { confirmRestore = true }
            }
        }
    }

    private func saveDuplicate() {
        Task {
            do {
                _ = try await session.saveAsDuplicate()
                app.toast(String(localized: "Als Duplikat gesichert"))
                dismiss()
            } catch { if !PhotoEdits.declined(error) { saveError = error.localizedDescription } }
        }
    }
    private func setRedEye(_ on: Bool) {
        Task { if await !session.setRedEye(on) { app.toast("No red eyes found in this photo") } else { Haptics.light() } }
    }

    private func undo() { Haptics.light(); withAnimation(.snappy) { session.undo() } }
    private func redo() { Haptics.light(); withAnimation(.snappy) { session.redo() } }
    private func openMarkup() {
        Task {
            guard let img = await session.canvasForMarkup() else { return }
            let d = session.drawing()
            markup = MarkupSheet(image: img, drawing: d?.data, canvas: d?.canvas)
        }
    }

    private func circle(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 18, weight: .medium)).frame(width: Self.bar, height: Self.bar).contentShape(.circle)
        }
        .buttonStyle(.plain).glassEffect(.regular.interactive(), in: .circle)
    }
    private func capsuleItem(_ icon: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { capsuleLabel(icon) }.buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.35 : 1)
    }
    private func capsuleLabel(_ icon: String) -> some View {
        Image(systemName: icon).font(.system(size: 18, weight: .medium)).frame(width: Self.bar, height: Self.bar).contentShape(.rect)
    }

    // MARK: Werkzeuge

    @ViewBuilder private var controls: some View {
        switch mode {
        case .video: if let v = session.video { VideoControlsPane(session: session, video: v) }
        case .live: LivePane(session: session)
        case .portrait: portraitControls
        case .adjust: AdjustPane(session: session, scrubbing: $scrubbing)
        case .filter: FilterPane(session: session, scrubbing: $scrubbing)
        case .styles: styleControls
        case .crop: cropControls
        case .clean: CleanUpPane(session: session)
        }
    }

    private var modes: [Mode] {
        Mode.allCases.filter {
            switch $0 {
            case .video: asset.isVideo
            case .live: asset.isLivePhoto
            case .portrait: session.hasDepth
            case .clean: !asset.isVideo
            default: true
            }
        }
    }

    /// Schmale Kapsel in der Mitte, gewählter Modus mit gelbem Punkt darüber (wie iOS 26).
    private var modeBar: some View {
        ViewThatFits(in: .horizontal) {
            modeButtons
            ScrollView(.horizontal) { modeButtons }
                .scrollIndicators(.hidden)
                .fixedSize(horizontal: false, vertical: true)
                .clipShape(.capsule)
        }
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 8).padding(.bottom, 16)
    }

    private var modeButtons: some View {
        HStack(spacing: 0) {
            ForEach(modes, id: \.self) { m in
                Button {
                    guard mode != m else { return }
                    Haptics.selection()
                    withAnimation(.snappy(duration: 0.25)) { mode = m }
                } label: { modeLabel(m).contentShape(.rect) }
                .buttonStyle(.plain)
                .accessibilityIdentifier("editor.mode.\(m)")
                .accessibilityAddTraits(mode == m ? .isSelected : [])
            }
        }
        .padding(.horizontal, 13.5)
    }

    /// Measured in Photos (iOS 26): 62 pt high, 46.7 pt apart, centres of mark, symbol and name at 6.5, 23.6 and 44.6 pt
    private func modeLabel(_ m: Mode) -> some View {
        ZStack {
            Image(systemName: "triangle.fill").font(.system(size: 5)).rotationEffect(.degrees(180)).foregroundStyle(.yellow)
                .opacity(mode == m ? 1 : 0).offset(y: -24.5)
            Image(systemName: Self.symbol(m)).font(.system(size: 19)).symbolRenderingMode(.hierarchical).offset(y: -7.4)
            Text(L(m.rawValue)).font(.system(size: 10, weight: .medium)).kerning(0.2).lineLimit(1).fixedSize().offset(y: 13.6)
        }
        .foregroundStyle(mode == m ? Color.primary : .secondary)
        .frame(width: 46.7, height: 62)
    }
    private static func symbol(_ m: Mode) -> String {
        switch m {
        case .video: "video.fill"
        case .live: "livephoto"
        case .portrait: "f.cursive"
        case .adjust: "dial.low.fill"
        case .filter: "camera.filters"
        case .styles: "square.grid.2x2.fill"
        case .crop: "crop.rotate"
        case .clean: "eraser.fill"
        }
    }

    // MARK: Stile

    /// Fotografische Stile wie Apple: Vorlagen, Steuerfeld (Ton ↕, Farbe ↔), daneben Palette, Textur, Körnung.
    private var styleControls: some View {
        VStack(spacing: 12) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) { ForEach(PhotoStyle.allCases) { styleTile($0) } }.padding(.horizontal, 16)
            }
            .scrollIndicators(.hidden)
            HStack(spacing: 16) {
                StylePad(tone: $session.state.styleTone, color: $session.state.styleColor) { scrubbing = $0 }.frame(width: 92, height: 92)
                VStack(spacing: 6) {
                    Picker("", selection: $styleTool) {
                        ForEach(StyleTool.allCases, id: \.self) { Text(Self.title($0)).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    Text("\(Int((styleValue.wrappedValue * 100).rounded()))").font(.system(size: 13, weight: .semibold).monospacedDigit()).foregroundStyle(.secondary)
                    TickDial(value: styleValue, scale: DialScale(range: styleTool == .texture ? -1...1 : 0...1), home: styleTool == .palette ? 1 : 0,
                             label: Self.title(styleTool)) { scrubbing = $0 }
                        .id(styleTool).frame(height: 36)
                }
            }
            .padding(.horizontal, 20)
        }
        .padding(.vertical, 10)
        .task { await session.renderStyleThumbs() }
    }
    private static func title(_ t: StyleTool) -> String {
        switch t { case .palette: "Palette"; case .texture: "Texture"; case .grain: "Grain" }
    }
    private var styleValue: Binding<Double> {
        switch styleTool {
        case .palette: $session.state.stylePalette
        case .texture: $session.state.styleTexture
        case .grain: $session.state.styleGrain
        }
    }
    private func styleTile(_ st: PhotoStyle) -> some View {
        let on = session.state.style == st
        return Button { if !on { Haptics.selection(); session.state.style = st } } label: {
            VStack(spacing: 5) {
                PhotoTile(image: session.styleThumbs[st], side: 56, selected: on)
                Text(st.title).font(.system(size: 10, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(on ? Color.yellow : .secondary)
            }
            .frame(width: 72)
        }
        .buttonStyle(.plain).accessibilityLabel(st.title).accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: Porträt

    private var portraitActive: Bool { session.state.aperture != nil && !session.state.portraitOff }

    /// Porträt wie in Fotos: Schalter „PORTRÄT“ (merkt sich alles), Blende in Drittelstufen mit „AUS“, Porträtlicht mit Stärke.
    private var portraitControls: some View {
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                Button {
                    Haptics.light()
                    if session.state.aperture == nil { session.state.aperture = 4.5; session.state.portraitOff = false }
                    else { session.state.portraitOff.toggle() }
                } label: {
                    Text(String(localized: "PORTRÄT")).font(.system(size: 13, weight: .bold))
                        .foregroundStyle(portraitActive ? Color.black : .primary)
                        .lineLimit(1).minimumScaleFactor(0.8).padding(.horizontal, 14).frame(minHeight: 34)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.tint(portraitActive ? .yellow : nil).interactive(), in: .capsule)
                .accessibilityLabel(String(localized: "Porträtsteuerungen"))
                // Unterbereiche: Licht | Blende (Licht nur mit Personen-Maske, wie Fotos)
                if session.hasMatte {
                    Picker("", selection: $portraitPane) {
                        Image(systemName: "cube.transparent").tag(PortraitPane.light)
                        Text(session.state.aperture.map { "ƒ " + FNumber.text($0) } ?? "ƒ").tag(PortraitPane.aperture)
                    }
                    .pickerStyle(.segmented).frame(width: 150)
                }
            }
            if portraitPane == .aperture || !session.hasMatte {
                Text(portraitActive ? String(localized: "Tippe ins Foto, um den Fokus zu setzen") : String(localized: "Porträt ist aus"))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                ApertureDial(value: apertureValue) { scrubbing = $0 }.frame(height: 56)
            } else {
                lightControls
            }
        }
        .padding(.vertical, 10)
    }
    private var apertureValue: Binding<Double?> {
        Binding(get: { portraitActive ? session.state.aperture : nil },
                set: { f in
                    if let f { session.state.aperture = f; session.state.portraitOff = false }
                    else { session.state.portraitOff = true }   // „AUS“ = ganzes Porträt aus
                })
    }

    @ViewBuilder private var lightControls: some View {
        let light = session.state.light
        Text(light.title).font(.system(size: 12, weight: .bold)).foregroundStyle(.yellow)
        ScrollView(.horizontal) {
            HStack(spacing: 10) { ForEach(PortraitLight.allCases) { lightButton($0) } }.padding(.horizontal, 20)
        }
        .scrollIndicators(.hidden)
        TickDial(value: Binding(get: { session.state.strength(light) }, set: { session.state.lightStrength[light] = $0 }),
                 scale: DialScale(range: 0...1), home: 0.5, enabled: portraitActive && light != .natural, label: light.title) { scrubbing = $0 }
            .id(light).frame(height: 40)
            .opacity(light == .natural ? 0 : 1).allowsHitTesting(light != .natural)
    }
    private func lightButton(_ l: PortraitLight) -> some View {
        let on = session.state.light == l && portraitActive
        return Button {
            Haptics.selection()
            var s = session.state
            s.light = l
            if s.aperture == nil { s.aperture = 4.5 }
            s.portraitOff = false   // Effekt wählen schaltet das Porträt wieder ein (wie Fotos)
            session.state = s
        } label: {
            Image(systemName: l.symbol).font(.system(size: 18)).foregroundStyle(on ? Color.black : .primary).frame(width: 48, height: 48)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.tint(on ? .yellow : nil).interactive(), in: .circle)
        .accessibilityLabel(l.title)
    }

    // MARK: Zuschneiden

    /// Straighten and the two perspectives: a dial of round buttons and the ruler, or the aspect ratios.
    @ViewBuilder private var cropControls: some View {
        if aspects {
            aspectPane
        } else {
            VStack(spacing: 0) {
                DialRow(items: Geo.allCases, shown: $geo, scrubbing: scrubbing, label: { geoDial($0) })
                TickDial(value: geoBinding, scale: geo == .straighten ? DialScale(range: -45...45, step: 1, unit: 0.1) : DialScale(),
                         label: L(geo.rawValue), onEditing: { scrubbing = $0 }, text: { geoText($0, geo) })
                    .id(geo).frame(height: 44).padding(.top, -3)
            }
            .padding(.top, 8).padding(.bottom, 18)
            .onChange(of: geo) { _, _ in levelNote = nil }
        }
    }
    private func geoDial(_ g: Geo) -> some View {
        let v = geoValue(g), full = g == .straighten ? 45.0 : 1
        return ZStack {
            ValueRing(share: v / full, tint: .yellow)
            if geo == g && v != 0 {
                Text(geoText(v, g).replacingOccurrences(of: "°", with: "")).font(.system(size: 17).monospacedDigit())
                    .foregroundStyle(.yellow).minimumScaleFactor(0.7)
            } else {
                Image(systemName: g == .straighten ? "circle.and.line.horizontal.fill"
                      : g == .vertical ? "trapezoid.and.line.vertical.fill" : "trapezoid.and.line.horizontal.fill")
                    .font(.system(size: 18))
            }
        }
        .frame(width: AdjustDial.size, height: AdjustDial.size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L(g.rawValue)).accessibilityValue(geoText(v, g)).accessibilityAddTraits(geo == g ? [.isButton, .isSelected] : .isButton)
    }
    private func geoValue(_ g: Geo) -> Double {
        switch g {
        case .straighten: session.state.straighten
        case .vertical: session.state.perspV
        case .horizontal: session.state.perspH
        }
    }
    private func geoText(_ v: Double, _ g: Geo) -> String {
        guard g == .straighten else { return String(Int((v * 100).rounded())) }
        return v == v.rounded() ? "\(Int(v))°" : String(format: "%.1f°", v)
    }
    private var geoBinding: Binding<Double> {
        let g = geo
        return Binding(get: { geoValue(g) }, set: { v in
            session.tilt { s in
                switch g {
                case .straighten: s.straighten = v
                case .vertical: s.perspV = v
                case .horizontal: s.perspH = v
                }
            }
        })
    }
    private func level() {
        Haptics.light()
        Task {
            if let a = await session.suggestedStraighten() {
                session.tilt { $0.straighten = max(-45, min(45, a)) }
            } else {
                levelNote = String(localized: "Kein schiefer Horizont gefunden")
                try? await Task.sleep(for: .seconds(2)); levelNote = nil
            }
        }
    }
}

/// Photos' "Appearance" in the editor's menu: only the editor changes, not the app.
enum EditorLook: String, CaseIterable, Identifiable {
    case system, dark, light
    static let key = "editor.appearance"
    var id: String { rawValue }
    var title: String { switch self { case .system: "System"; case .dark: "Dark"; case .light: "Light" } }
    /// Never nil: the viewer around the editor is always dark, so "System" has to be asked for
    @MainActor var scheme: ColorScheme {
        switch self {
        case .dark: .dark
        case .light: .light
        case .system: AppTheme.saved.scheme ?? (UIScreen.main.traitCollection.userInterfaceStyle == .light ? .light : .dark)
        }
    }
}

// MARK: - Anpassen

/// Wie Fotos: der Knopf in der Mitte ist der aktive Regler. Wischen wählt, Tippen auf die Mitte schaltet aus/ein,
/// beim Schieben verschwindet alles außer dem aktiven Knopf und dem Lineal.
private struct AdjustPane: View {
    let session: EditSession
    @Binding var scrubbing: Bool
    @State private var shown: DialItem = .auto

    /// Heights as in Photos: name 20.3, 29 to the buttons (50.7), the ruler's frame right below, 18 to the mode bar
    var body: some View {
        let s = session.state
        VStack(spacing: 0) {
            Text(shown.title.uppercased()).font(.system(size: 17)).foregroundStyle(.secondary).lineLimit(1)
                .contentTransition(.opacity).frame(height: 20.3)
                .opacity(shown == .auto && !s.auto ? 0 : 1)
            DialRow(items: DialItem.all, shown: $shown, scrubbing: scrubbing, press: press) { d in
                AdjustDial(item: d, state: s, centered: d == shown)
            }
            .padding(.top, 26)
            TickDial(value: binding(shown), scale: DialScale(range: shown.range), enabled: isOn(shown), label: shown.title) { scrubbing = $0 }
                .id(shown).frame(height: 44).padding(.top, -3)
        }
        .padding(.top, 15.8).padding(.bottom, 18)       // as high as Filters: the photo stays where it is
    }

    /// The button in the middle
    private func press(_ d: DialItem) {
        switch d {
        case .auto: Haptics.light(); session.toggleAuto()
        case .adjust(let a):
            // Wie Apple: nur ein Regler mit Wert lässt sich aus- und wieder einschalten
            guard session.state.storedValue(a) != 0 else { return }
            Haptics.light()
            if session.state.disabled.contains(a) { session.state.disabled.remove(a) } else { session.state.disabled.insert(a) }
        }
    }
    private func isOn(_ d: DialItem) -> Bool {
        switch d {
        case .auto: session.state.auto
        case .adjust(let a): !session.state.disabled.contains(a)
        }
    }
    private func binding(_ d: DialItem) -> Binding<Double> {
        switch d {
        case .auto:
            Binding(get: { session.state.autoStrength },
                    set: { if !session.state.auto { session.toggleAuto() }; session.state.autoStrength = $0 })
        case .adjust(let a):
            Binding(get: { session.state.storedValue(a) },
                    set: { v in
                        var s = session.state
                        s.disabled.remove(a)
                        // back at 0 with nothing from Auto: as if never touched
                        if v == 0 && s.autoValue(a) == 0 { s.values[a] = nil } else { s.values[a] = v }
                        session.state = s
                    })
        }
    }
}

// MARK: - Filter

/// Photos' filter wheel: the framed tile in the middle is the chosen one, the others stand close together and get narrower
/// towards the edges; the name above, the ruler below (not for Original).
private struct FilterPane: View {
    let session: EditSession
    @Binding var scrubbing: Bool
    @State private var current: PhotoFilter?
    @State private var placed = false
    @State private var width: CGFloat = 390
    /// Measured in Photos: tiles 50 × 52, 2 apart, the frame of the chosen one 58
    private static let tile = CGSize(width: 50, height: 52), frame: CGFloat = 58
    /// Radius of the wheel the tiles lie on
    private nonisolated static let radius: CGFloat = 225
    /// Not `.scrollView`: that one begins behind the content margin
    private nonisolated static let space = "filter wheel"

    var body: some View {
        let chosen = session.state.filter
        VStack(spacing: 0) {
            Text(chosen.title.uppercased()).font(.system(size: 17)).foregroundStyle(.secondary).lineLimit(1).frame(height: 20.3)
            Circle().fill(.primary).frame(width: 5, height: 5).opacity(chosen == .original || session.state.filterAmount != 1 ? 1 : 0)
                .padding(.top, 24.5).padding(.bottom, 4)
            ScrollView(.horizontal) {
                HStack(spacing: 2) {
                    ForEach(PhotoFilter.allCases, id: \.self) { f in       // the id has to be of `current`'s type, else a swipe chooses nothing
                        Button { withAnimation(.snappy) { current = f } } label: { tile(f, on: f == chosen) }
                            .buttonStyle(.plain)
                            .accessibilityLabel(f.title).accessibilityAddTraits(f == chosen ? .isSelected : [])
                            .opacity(scrubbing && f != chosen ? 0 : 1)
                            .visualEffect { [width] c, p in
                                let d = p.frame(in: .named(Self.space)).midX - width / 2
                                let angle = max(-CGFloat.pi / 2, min(.pi / 2, d / Self.radius))
                                return c.scaleEffect(x: max(0.05, cos(angle))).offset(x: Self.radius * sin(angle) - d)
                            }
                            .zIndex(f == chosen ? 1 : 0)
                    }
                }
                .scrollTargetLayout()
                .frame(height: Self.frame)
            }
            .contentMargins(.horizontal, max(0, (width - Self.tile.width) / 2), for: .scrollContent)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $current, anchor: .center)
            .scrollIndicators(.hidden)
            .scrollDisabled(scrubbing)
            .coordinateSpace(.named(Self.space))
            .onScrollPhaseChange { _, p in if placed { session.interacting = p != .idle } }     // one undo step per swipe
            .frame(height: Self.frame)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0.04), .init(color: .black, location: 0.1),
                                         .init(color: .black, location: 0.9), .init(color: .clear, location: 0.96)], startPoint: .leading, endPoint: .trailing))
            // always there, so the photo above does not change its size with the first filter
            TickDial(value: Binding(get: { session.state.filterAmount }, set: { session.state.filterAmount = $0 }), scale: DialScale(range: 0...1), home: 1,
                     enabled: chosen != .original, label: chosen.title) { scrubbing = $0 }
                .id(chosen).frame(height: 44).padding(.top, -4)
                .opacity(chosen == .original ? 0 : 1).allowsHitTesting(chosen != .original).accessibilityHidden(chosen == .original)
        }
        .padding(.top, 8).padding(.bottom, 18)
        .onChange(of: current) { _, f in
            guard placed, let f, f != session.state.filter else { return }
            Haptics.selection()
            var s = session.state
            s.filter = f; s.filterAmount = 1
            session.state = s
        }
        .onChange(of: chosen) { _, f in if current != f { withAnimation(.snappy) { current = f } } }      // undo
        .onAppear { let start = chosen; Task { @MainActor in current = start; try? await Task.sleep(for: .milliseconds(150)); placed = true } }
        .task { await session.renderFilterThumbs() }
    }
    private func tile(_ f: PhotoFilter, on: Bool) -> some View {
        Color.appFill2
            .overlay { if let image = session.filterThumbs[f] { Image(uiImage: image).resizable().scaledToFill() } }
            .frame(width: on ? Self.frame : Self.tile.width, height: on ? Self.frame : Self.tile.height)
            .clipShape(.rect(cornerRadius: on ? 7 : 0))
            .overlay { if on { RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary, lineWidth: 3) } }
            .frame(width: Self.tile.width, height: Self.frame)
            .contentShape(.rect)
    }
}

/// Square thumbnail with a yellow frame when chosen
private struct PhotoTile: View {
    let image: UIImage?
    let side: CGFloat
    let selected: Bool
    var body: some View {
        Color.appFill2
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .frame(width: side, height: side)
            .clipShape(.rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Color.yellow : .clear, lineWidth: 2.5))
            .contentShape(.rect)
    }
}

// MARK: - Live Photo

/// Schlüsselbild aus dem Video wählen (wie Apple), „Original“ springt zurück zum Foto.
private struct LivePane: View {
    let session: EditSession

    var body: some View {
        VStack(spacing: 12) {
            Text(session.state.keyFrame == nil ? String(localized: "SCHLÜSSELBILD: ORIGINAL") : String(localized: "NEUES SCHLÜSSELBILD"))
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            GeometryReader { g in strip(g.size.width) }.frame(height: 60).padding(.horizontal, 20)
            Button(String(localized: "Original-Schlüsselbild")) { Haptics.light(); session.setKeyFrame(nil) }
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(.yellow)
                .opacity(session.state.keyFrame == nil ? 0 : 1).disabled(session.state.keyFrame == nil)
            Text("With a new key photo the item is saved as a still photo.").font(.system(size: 12)).foregroundStyle(.secondary)
                .opacity(session.state.keyFrame == nil ? 0 : 1)
        }
        .padding(.vertical, 10)
        .task { await session.loadLive() }
    }

    private func strip(_ w: CGFloat) -> some View {
        let d = max(session.liveDuration, 0.01), n = CGFloat(max(1, session.liveFrames.count))
        return ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                ForEach(Array(session.liveFrames.enumerated()), id: \.offset) { _, f in
                    Image(uiImage: f).resizable().scaledToFill().frame(width: w / n, height: 52).clipped()
                }
            }
            .frame(width: w, height: 52, alignment: .leading).background(Color.appFill2).clipShape(.rect(cornerRadius: 6))
            if session.liveFrames.isEmpty { LoadingIndicator(diameter: 22).tint(.primary).frame(width: w) }
            if let k = session.state.keyFrame {
                RoundedRectangle(cornerRadius: 4).strokeBorder(Color.yellow, lineWidth: 3)
                    .frame(width: 34, height: 60).offset(x: CGFloat(k / d) * (w - 34))
            }
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { v in
                guard !session.liveFrames.isEmpty else { return }
                session.interacting = true
                // in steps of a frame: that is what can be told apart, and felt
                let t = (max(0, min(d, Double((v.location.x - 17) / max(1, w - 34)) * d)) * 30).rounded() / 30
                if t != session.state.keyFrame { Haptics.selection(); session.setKeyFrame(min(t, max(0, d - 0.04))) }
            }
            .onEnded { _ in session.interacting = false })
        .accessibilityElement(children: .ignore).accessibilityLabel(String(localized: "NEUES SCHLÜSSELBILD"))
    }
}
