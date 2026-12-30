import SwiftUI
import AVFoundation

// Rückblick-Player nach dem Aufbau von Apples Fotos (per REA analysiert, siehe API-NOTIZEN.md „Rückblicke“):
// Zeitleiste aus Szenen (1, 2 oder 3 Fotos, Videos), Szenenwechsel im Takt der Musik, eine Uhr für alles
// (Pause friert ein, Play läuft genau dort weiter), Tippen am Rand = Szene vor/zurück, Mitte = Steuerung,
// am Ende „Nochmal“ und „Als Nächstes“ mit Countdown.
// Laid out like the player of iOS 26: ‹ | title and song | sound and …, play in the middle, a strip of pictures to jump in,
// Customize and the grid below. What is changed is kept only when the owner says so on leaving ("Save to Memories?").

/// Eine Szene der Zeitleiste.
struct StoryScene: Identifiable {
    enum Kind { case title, one(Asset), two(Asset, Asset), three(Asset, Asset, Asset), video(Asset) }
    enum Transition { case fade, push, zoom }
    let id: Int
    let kind: Kind
    let start: Double
    let duration: Double
    let transition: Transition
    var end: Double { start + duration }
    /// Fotos dieser Szene (für Raster, Vorladen, Sprungleiste)
    var assets: [Asset] {
        switch kind {
        case .title: []
        case .one(let a), .video(let a): [a]
        case .two(let a, let b): [a, b]
        case .three(let a, let b, let c): [a, b, c]
        }
    }
}

/// Rückblick-Mix: Musik + Farbstil, wie Apples „Memory Mixes“.
struct MemoryMix: Hashable {
    let mood: MemoryMood
    let style: MemoryStyle
    static let all: [MemoryMix] = [
        .init(mood: .gentle, style: .natural), .init(mood: .happy, style: .vivid), .init(mood: .thoughtful, style: .cool),
        .init(mood: .epic, style: .contrast), .init(mood: .gentle, style: .warm), .init(mood: .thoughtful, style: .mono),
    ]
    var title: String { "\(mood.title) · \(style.title)" }
}

/// "Transition & Duration": how one scene follows another
enum MemoryTransition: Int, CaseIterable, Identifiable {
    case automatic, fade, push, zoom
    var id: Int { rawValue }
    var title: String { switch self { case .automatic: "Automatic"; case .fade: "Fade"; case .push: "Push"; case .zoom: "Zoom" } }
}

extension MemoryMood {
    /// Tempo der selbst erzeugten Musik (gleiche Werte wie der Synthesizer)
    var bpm: Double {
        switch self { case .gentle: 72; case .happy: 112; case .thoughtful: 64; case .epic: 80; case .none: 76 }
    }
}

enum StoryTimeline {
    static let fade = 0.7

    /// Szenen bauen: Hochformate oft zu zweit/dritt, Videos als Ausschnitt, Längen auf ganze Takte.
    static func build(_ assets: [Asset], mood: MemoryMood, transition: MemoryTransition = .automatic) -> [StoryScene] {
        let beat = 60 / mood.bpm
        let bar = beat * 4
        func bars(_ seconds: Double) -> Double { max(1, (seconds / bar).rounded()) * bar }
        var out: [StoryScene] = [StoryScene(id: 0, kind: .title, start: 0, duration: bars(3.2), transition: .fade)]
        var t = out[0].duration
        var i = 0, n = 1
        let portrait: (Asset) -> Bool = { $0.isImage && $0.ratio < 0.85 }
        func near(_ a: Asset, _ b: Asset) -> Bool { abs(a.date.timeIntervalSince(b.date)) < 6 * 3600 }
        while i < assets.count {
            let a = assets[i]
            let kind: StoryScene.Kind, len: Double
            if a.isVideo {
                kind = .video(a); len = bars(min(Double(a.durationMs ?? 4000) / 1000, 9)); i += 1
            } else if n % 5 == 2, i + 2 < assets.count, portrait(a), portrait(assets[i + 1]), portrait(assets[i + 2]),
                      near(a, assets[i + 2]) {
                kind = .three(a, assets[i + 1], assets[i + 2]); len = bars(4.6); i += 3
            } else if n % 3 != 0, i + 1 < assets.count, portrait(a), portrait(assets[i + 1]), near(a, assets[i + 1]) {
                kind = .two(a, assets[i + 1]); len = bars(4.0); i += 2
            } else {
                kind = .one(a); len = bars(3.2); i += 1
            }
            let tr: StoryScene.Transition = switch transition {
            case .automatic: n % 7 == 0 ? .zoom : n % 4 == 0 ? .push : .fade
            case .fade: .fade
            case .push: .push
            case .zoom: .zoom
            }
            out.append(StoryScene(id: n, kind: kind, start: t, duration: len, transition: tr))
            t += len; n += 1
        }
        return out
    }
}

/// Uhr des Players: läuft nur beim Abspielen, Sprünge setzen sie neu (Apples PXStoryPacingClock).
@MainActor @Observable
final class StoryClock {
    private(set) var playing = false
    /// counts the jumps: a picture that stands still has to be drawn anew after one
    private(set) var jumps = 0
    @ObservationIgnored private var base: Double = 0
    @ObservationIgnored private var started = Date()
    func time(_ now: Date = Date()) -> Double { playing ? base + now.timeIntervalSince(started) : base }
    func play() { guard !playing else { return }; started = Date(); playing = true }
    func pause() { guard playing else { return }; base = time(); playing = false }
    func seek(_ t: Double) { base = max(0, t); started = Date(); jumps &+= 1 }
}

/// Videos der Szenen (stumm wie bei Apple; die Musik läuft weiter).
@MainActor
final class StoryVideos {
    private var players: [String: AVPlayer] = [:]
    /// Highlights found so far (iOS 27), also those of memories played before
    private static var parts: [String: [VideoHighlights.Part]] = [:]
    /// Where the clip on screen starts in its video: decided when its scene begins, it must not jump later
    private var shown: (id: String, start: Double)?
    func player(_ a: Asset) -> AVPlayer? {
        if let p = players[a.id] { return p }
        guard a.isVideo else { return nil }
        let p = AVPlayer()
        p.isMuted = true; p.automaticallyWaitsToMinimizeStalling = false
        players[a.id] = p
        let id = a.id
        Task { @MainActor [weak p] in
            guard let av = await MediaSource.shared.playable(id), let p else { return }
            p.replaceCurrentItem(with: AVPlayerItem(asset: av))
            if Self.parts[id] == nil, let file = (av as? AVURLAsset)?.url, file.isFileURL { Self.parts[id] = await VideoHighlights.parts(file) }
        }
        return p
    }
    /// Nur das Video der aktuellen Szene läuft, im Gleichschritt mit der Uhr.
    func sync(current: Asset?, timeInScene: Double, length: Double = 0, playing: Bool) {
        for (id, p) in players where id != current?.id { p.pause() }
        guard let a = current, let p = player(a) else { return }
        if shown?.id != a.id {
            shown = (a.id, VideoHighlights.start(of: Self.parts[a.id] ?? [], video: Double(a.durationMs ?? 0) / 1000, clip: length))
        }
        let at = (shown?.start ?? 0) + timeInScene
        let drift = abs(p.currentTime().seconds - at)
        if drift > 0.6 { p.seek(to: CMTime(seconds: at, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
        if playing { if p.rate == 0 { p.play() } } else { p.pause() }
    }
    func stop() { players.values.forEach { $0.pause() }; players = [:] }
}

struct MemoryPlayer: View {
    @State var memory: Memory
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var phase
    @State private var clock = StoryClock()
    @State private var mood: MemoryMood
    @State private var style: MemoryStyle
    @State private var length: Int                 // 0 kurz, 1 mittel, 2 lang
    @State private var title: String
    @State private var scenes: [StoryScene] = []
    @State private var chrome = false
    @State private var ended = false
    @State private var muted = false
    @State private var transition: MemoryTransition
    @State private var loop: Bool
    /// what is kept on this iPhone: anything else asks on leaving
    @State private var kept: Settings
    /// the song before "Off"
    @State private var song: MemoryMood
    @State private var looks = false
    /// the memory "Save to Memories" made of an album or a collection
    @State private var saved: Memory?
    @State private var asking = false
    /// where to go once "Save to Memories?" is answered: the next memory, or back
    @State private var onward = false
    /// a finger is on the strip of pictures
    @State private var scrubbing = false
    @State private var renaming = false
    @State private var grid = false
    @State private var viewer: ViewerRequest?
    @State private var music = MemoryMusic()
    @State private var videos = StoryVideos()
    /// a swipe down closes; the system shrinks the player into its card meanwhile
    @State private var drag: CGFloat = 0
    @State private var countdown: Int?
    @State private var next: Memory?
    /// too little of it is left to play
    @State private var over = false
    /// on the way back, or to the next one: changes no longer count
    @State private var closed = false

    init(memory: Memory) {
        _memory = State(initialValue: memory)
        let s = Settings(of: memory.id)
        _kept = State(initialValue: s)
        _mood = State(initialValue: s.mood)
        _song = State(initialValue: s.mood == .none ? .gentle : s.mood)
        _style = State(initialValue: s.style)
        _length = State(initialValue: s.length)
        _transition = State(initialValue: s.transition)
        _loop = State(initialValue: s.loop)
        _title = State(initialValue: memory.title)
    }

    /// Everything "Customize" changes
    struct Settings: Equatable {
        var mood: MemoryMood, style: MemoryStyle, length: Int, transition: MemoryTransition, loop: Bool
        init(mood: MemoryMood, style: MemoryStyle, length: Int, transition: MemoryTransition, loop: Bool) {
            self.mood = mood; self.style = style; self.length = length; self.transition = transition; self.loop = loop
        }
        init(of id: String) {
            let p = MemoryPrefs.shared
            mood = MemoryMood(rawValue: p.mood[id] ?? 1) ?? .gentle
            style = MemoryStyle(rawValue: p.style[id] ?? 0) ?? .natural
            length = max(0, min(2, p.length[id] ?? 1))
            transition = MemoryTransition(rawValue: p.transition[id] ?? 0) ?? .automatic
            loop = p.loop.contains(id)
        }
        func keep(for id: String) {
            var p = MemoryPrefs.shared
            p.mood[id] = mood.rawValue; p.style[id] = style.rawValue; p.length[id] = length
            p.transition[id] = transition == .automatic ? nil : transition.rawValue
            if loop { p.loop.insert(id) } else { p.loop.remove(id) }
            MemoryPrefs.shared = p
        }
    }
    private var settings: Settings { Settings(mood: mood, style: style, length: length, transition: transition, loop: loop) }
    /// Made for the moment, from an album or a collection: not among the memories yet
    private var passing: Bool { memory.id.hasPrefix("album-") || memory.id.hasPrefix("collection-") }
    /// (a memory of videos alone can't be kept: memories are made of photos)
    private var asks: Bool { settings != kept && (!passing || MemoryCenter.keepable(memory.assets).filter(\.isImage).count >= 3) }

    private var total: Double { scenes.last?.end ?? 0 }

    private var curated: [Asset] {
        let n = [15, 30, 999][length]
        let ready = memory.assets.filter { ImageCache.shared.hash($0.id) != nil }
        let src = ready.isEmpty ? memory.assets : ready
        guard src.count > n else { return src }
        let picked = MemoryEngine.best(src, max: n)   // (of 31 screenshots nothing was left but the title)
        // eigene Reihenfolge (GitHub #62) auch bei kurzer Fassung beibehalten
        guard MemoryPrefs.shared.order[memory.id] != nil else { return picked }
        let pos = Dictionary(src.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        return picked.sorted { (pos[$0.id] ?? 0) < (pos[$1.id] ?? 0) }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                TimelineView(.animation(minimumInterval: nil, paused: !clock.playing)) { ctx in
                    let _ = clock.jumps
                    let t = clock.time(ctx.date)
                    stage(t: t, size: geo.size)
                        .memoryStyle(style)
                        .onChange(of: Int(t * 10)) { tick(t) }
                }
                .ignoresSafeArea()
                if ended { endOverlay(size: geo.size) }
                else if chrome { controls(size: geo.size) }
                if over { Color.black.ignoresSafeArea() }
            }
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { v in tap(at: v.location, width: geo.size.width) })
            .simultaneousGesture(DragGesture(minimumDistance: 20)
                .onChanged { v in
                    if !scrubbing, abs(v.translation.height) > abs(v.translation.width) { drag = v.translation.height }
                }
                .onEnded { v in
                    if !scrubbing, drag > 140 || v.predictedEndTranslation.height > 400 { close() }
                    withAnimation(.snappy) { drag = 0 }
                })
        }
        .ignoresSafeArea()
        .statusBarHidden(!chrome)
        .preferredColorScheme(.dark)
        .overlay(alignment: .top) { BusyBadge().padding(.top, 50) }
        .onAppear {
            guard let m = MemoryCenter.current(memory) else { over = true; Task { refresh() }; return }
            memory = m
            rebuild()
            music.play(mood); clock.play()
            MemoryRecent.add(memory)
            preload(from: 0)
            next = following()
        }
        // the library changed, also from the viewer that lies over the player
        .onChange(of: PhotoIndex.shared.version) { refresh() }
        .onChange(of: viewer == nil) { _, closed in if closed { refresh(leaving: false) } }
        .onDisappear { music.stop(); videos.stop(); BackupEngine.shared.memoryPlaying = false }
        // the screen stays on while it plays, and it doesn't run on where nobody sees it
        .onChange(of: clock.playing, initial: true) { _, on in BackupEngine.shared.memoryPlaying = on }
        .onChange(of: phase) { _, p in
            if p == .active { if looks, !muted { music.resume() } }
            else { countdown = nil; if clock.playing { chrome = true }; pause() }
        }
        .onChange(of: mood) { _, m in
            if m != .none { song = m }
            // neues Tempo → Szenen neu auf den Takt legen, an derselben Stelle (Anteil) weiter
            let f = total > 0 ? clock.time() / total : 0
            rebuild()
            clock.seek(f * total)
            music.play(m); if muted || !(clock.playing || looks) { music.pause() }
        }
        .onChange(of: length) { rebuild(); restart() }
        .onChange(of: transition) { rebuild() }
        .onChange(of: muted) { _, m in if m { music.pause() } else if clock.playing { music.resume() } }
        .interactiveDismissDisabled(asks)
        .confirmationDialog("Save to Memories?", isPresented: $asking, titleVisibility: .visible) {
            Button("Save to Memories") { keep(); goOn() }
            Button("Discard Changes", role: .destructive) { goOn() }
            Button("Cancel", role: .cancel) { onward = false }
        }
        .fullScreenCover(isPresented: $looks, onDismiss: { if !clock.playing { music.pause() } }) {
            MemoryLooks(memory: memory, mood: $mood, style: $style).preferredColorScheme(.dark)
        }
        .task(id: countdown) {
            // „Als Nächstes“: nach 5 s den nächsten Rückblick starten (Apples Up-Next-Countdown)
            guard let c = countdown else { return }
            try? await Task.sleep(for: .seconds(1))
            guard countdown == c, !Task.isCancelled else { return }
            if c <= 1 { playNext() } else { countdown = c - 1 }
        }
        .sheet(isPresented: $grid) {
            MemoryGrid(assets: memory.assets, open: { i in grid = false; viewer = ViewerRequest(assets: memory.assets, index: i) },
                       remove: { a in
                MemoryCenter.shared.remove(a.id, from: memory.id)
                let rest = memory.assets.filter { $0.id != a.id }
                guard rest.count >= 3 else { grid = false; app.toast(String(localized: "Rückblick entfernt – zu wenige Fotos")); leave(); return }
                memory = Memory(id: memory.id, title: memory.title, subtitle: MemoryEngine.range(rest), assets: rest,
                                key: memory.key.id == a.id ? (MemoryEngine.keyPhoto(rest) ?? rest[0]) : memory.key, date: memory.date,
                                custom: memory.custom, place: memory.place, personID: memory.personID, personName: memory.personName)
                rebuild()
                app.toast(String(localized: "Aus Rückblick entfernt"))
            }, makeKey: { a in
                MemoryCenter.shared.setKey(a.id, for: memory.id)
                memory = Memory(id: memory.id, title: memory.title, subtitle: memory.subtitle, assets: memory.assets, key: a,
                                date: memory.date, custom: memory.custom, place: memory.place, personID: memory.personID, personName: memory.personName)
                app.toast(String(localized: "Titelbild festgelegt"))
            }, save: { list in
                memory = MemoryCenter.shared.saveEdits(memory, assets: list)
                rebuild()
                app.toast(String(localized: "Rückblick gesichert"))
            })
            .overlay(alignment: .top) { ToastBadge() }
        }
        .overlay(alignment: .top) { ToastBadge() }
        .fullScreenCover(item: $viewer, onDismiss: { refresh() }) { r in ViewerView(assets: r.assets, start: r.index).preferredColorScheme(.dark) }
        .sheet(isPresented: $renaming, onDismiss: { if !chrome && !ended { resume() } }) {
            TextPrompt(title: String(localized: "Titel bearbeiten"), placeholder: String(localized: "Titel"), text: title) { t in
                title = t; MemoryCenter.shared.update { $0.titles[memory.id] = t }
            }
            .preferredColorScheme(.dark)
        }
    }

    // MARK: Bild

    @ViewBuilder private func stage(t: Double, size: CGSize) -> some View {
        let i = scenes.lastIndex { $0.start <= t } ?? 0
        ZStack {
            if scenes.indices.contains(i) {
                let s = scenes[i]
                // vorige Szene bleibt darunter, bis die neue ganz eingeblendet ist (keine schwarze Lücke)
                if i > 0, t - s.start < StoryTimeline.fade {
                    sceneView(scenes[i - 1], t: t, size: size)
                }
                let f = min(1, (t - s.start) / StoryTimeline.fade)
                sceneView(s, t: t, size: size)
                    .opacity(s.transition == .push ? 1 : f)
                    .offset(x: s.transition == .push ? (1 - ease(f)) * size.width : 0)
                    .scaleEffect(s.transition == .zoom ? 1.12 - 0.12 * ease(f) : 1)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private func ease(_ x: Double) -> Double { 1 - pow(1 - x, 3) }

    @ViewBuilder private func sceneView(_ s: StoryScene, t: Double, size: CGSize) -> some View {
        let p = max(0, min(1, (t - s.start) / (s.duration + StoryTimeline.fade)))
        switch s.kind {
        case .title:
            ZStack(alignment: .bottomLeading) {
                kenBurns(memory.key, seed: 99, p: p, size: size)
                LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .center, endPoint: .bottom)
                // Titel blendet ein und wächst leicht (wie Apples Titelkarte)
                let a = min(1, max(0, (t - 0.3) / 0.9))
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.system(size: 42, weight: .bold)).lineLimit(3)
                    Text(memory.subtitle).font(.system(size: 15, weight: .semibold)).opacity(0.85)
                }
                .foregroundStyle(.white).shadow(radius: 10)
                .opacity(a).scaleEffect(1.06 - 0.06 * a, anchor: .bottomLeading)
                .padding(.horizontal, 28).padding(.bottom, 90)
            }
        case .one(let a):
            kenBurns(a, seed: s.id, p: p, size: size)
        case .two(let a, let b):
            HStack(spacing: 3) {
                kenBurns(a, seed: s.id, p: p, size: CGSize(width: (size.width - 3) / 2, height: size.height))
                kenBurns(b, seed: s.id + 1, p: p, size: CGSize(width: (size.width - 3) / 2, height: size.height))
            }
        case .three(let a, let b, let c):
            HStack(spacing: 3) {
                kenBurns(a, seed: s.id, p: p, size: CGSize(width: (size.width - 3) * 0.55, height: size.height))
                VStack(spacing: 3) {
                    let w = (size.width - 3) * 0.45, h = (size.height - 3) / 2
                    kenBurns(b, seed: s.id + 1, p: p, size: CGSize(width: w, height: h))
                    kenBurns(c, seed: s.id + 2, p: p, size: CGSize(width: w, height: h))
                }
            }
        case .video(let a):
            ZStack {
                kenBurns(a, seed: s.id, p: 0, size: size)
                if let player = videos.player(a) { PlayerSurface(player: player).allowsHitTesting(false) }
            }
            .frame(width: size.width, height: size.height)
        }
    }

    /// Langsamer Zoom und Schwenk, aus der Uhr berechnet: steht bei Pause, läuft danach weiter.
    private func kenBurns(_ a: Asset, seed: Int, p: Double, size: CGSize) -> some View {
        let dirs: [CGSize] = [.init(width: -18, height: -10), .init(width: 16, height: 12), .init(width: -12, height: 14), .init(width: 14, height: -12)]
        let d = dirs[abs(seed) % dirs.count]
        let zoomIn = seed % 2 == 0
        let scale = zoomIn ? 1.04 + 0.12 * p : 1.16 - 0.12 * p
        return AssetThumb(id: a.id, size: .preview)
            .scaledToFill()
            .frame(width: size.width, height: size.height)
            .scaleEffect(scale)
            .offset(x: d.width * p, y: d.height * p)
            .frame(width: size.width, height: size.height)
            .clipped()
    }

    // MARK: Ablauf

    private func tick(_ t: Double) {
        if total > 0, t >= total, !ended { finish(); return }
        let i = scenes.lastIndex { $0.start <= t } ?? 0
        if scenes.indices.contains(i), case .video(let a) = scenes[i].kind {
            videos.sync(current: a, timeInScene: t - scenes[i].start, length: scenes[i].duration, playing: clock.playing)
        } else { videos.sync(current: nil, timeInScene: 0, playing: false) }
        if Int(t * 10) % 10 == 0 { preload(from: i + 1) }
    }

    private func preload(from i: Int) {
        for s in scenes.dropFirst(max(0, i)).prefix(2) {
            for a in s.assets { Task { _ = await ImageCache.shared.load(a.id, .preview) } }
            if case .video(let a) = s.kind { _ = videos.player(a) }
        }
    }

    /// Tippen: Rand = Szene vor/zurück (Apple: skipToSegmentWithOffset:byTappingEdge:), Mitte = Steuerung ein und aus.
    private func tap(at p: CGPoint, width: CGFloat) {
        #if DEBUG
        if ProcessInfo.processInfo.environment["FOTOS_DIAG_TAP"] != nil { print("DIAG tap", p.x, chrome, ended) }
        #endif
        if ended { return }
        if chrome { if clock.playing { withAnimation(.easeInOut(duration: 0.2)) { chrome = false } } else { resume() }; return }
        if p.x < width * 0.25 { skip(-1) }
        else if p.x > width * 0.75 { skip(1) }
        else { withAnimation(.easeInOut(duration: 0.2)) { chrome = true } }
    }

    private func skip(_ d: Int) {
        guard !scenes.isEmpty else { return }     // tapped before the first scene was made
        let t = clock.time()
        let i = scenes.lastIndex { $0.start <= t } ?? 0
        if d < 0 {
            // erst an den Anfang der Szene, erneutes Tippen eine zurück (Apple: rewindToBeginningOfCurrentSegment)
            let target = t - scenes[i].start > 1.2 || i == 0 ? scenes[i].start : scenes[i - 1].start
            clock.seek(target + 0.01)
        } else if i + 1 < scenes.count {
            clock.seek(scenes[i + 1].start + StoryTimeline.fade)    // ohne Überblenden direkt die nächste
        } else { finish() }
    }

    /// Schließen (X oder nach unten wischen) – auch über die App, falls dismiss nicht greift.
    private func close() {
        guard asks else {
            // nothing to ask, but the album's own look and music are kept
            if passing, settings != kept { settings.keep(for: memory.id) }
            return leave()
        }
        onward = false; countdown = nil; pause(); asking = true
    }
    private func leave() { closed = true; music.stop(); videos.stop(); dismiss(); app.memory = nil }
    private func goOn() { if onward { startNext() } else { leave() } }

    /// "Save to Memories": the changes, and a memory made for the moment as one of its own
    private func keep() {
        settings.keep(for: memory.id)
        if passing {
            if saved == nil {
                guard let m = MemoryCenter.shared.addCustom(title: title, assets: memory.assets) else {
                    kept = settings
                    return app.toast(String(localized: "Zu wenige Fotos für einen Rückblick"))
                }
                // the same memory as the one just seen: all its photos, their order and its picture
                saved = MemoryCenter.shared.saveEdits(m, assets: MemoryCenter.keepable(memory.assets))
                MemoryCenter.shared.setKey(memory.key.id, for: m.id)
            }
            if let saved { settings.keep(for: saved.id) }
        }
        kept = settings
        app.toast(String(localized: "Rückblick gesichert"))
    }

    /// The memory after this one
    private func following() -> Memory? {
        for m in MemoryCenter.shared.items.drop(while: { $0.id != memory.id }).dropFirst() {
            if let now = MemoryCenter.current(m) { return now }
        }
        return nil
    }

    /// Takes over what changed in the library, and goes on at the same place. false: too little is left, and the player closes
    /// (`leaving`: at once).
    @discardableResult
    private func refresh(leaving: Bool = true) -> Bool {
        guard !closed, !over || leaving else { return false }
        guard let m = MemoryCenter.current(memory) else {
            over = true; countdown = nil; asking = false; pause()
            guard leaving, viewer == nil else { return false }   // (closes with the viewer)
            grid = false; looks = false; renaming = false
            app.toast(String(localized: "Zu wenige Fotos für einen Rückblick"))
            leave()
            return false
        }
        over = false
        if let n = next {
            let now = MemoryCenter.current(n) ?? following()
            if now != n { next = now; if now == nil { countdown = nil } }
        }
        guard m != memory else { return true }
        let t = clock.time(), i = scenes.lastIndex { $0.start <= t } ?? 0, left = Set(m.assets.map(\.id))
        let old = scenes.indices.contains(i) ? scenes[i] : nil
        let stay = scenes.dropFirst(i).lazy.flatMap(\.assets).first { left.contains($0.id) }
        memory = m
        rebuild()
        if ended { clock.seek(max(0, total - 0.01)) }
        else if i > 0 {
            if let stay, let s = scenes.first(where: { $0.assets.contains { $0.id == stay.id } }) {
                let same = old?.assets.contains { $0.id == stay.id } == true
                clock.seek(s.start + (same ? min(t - (old?.start ?? t), s.duration - 0.01) : StoryTimeline.fade))
            } else { clock.seek(max(0, total - 0.01)) }
        }
        return true
    }

    private func rebuild() { scenes = StoryTimeline.build(curated, mood: mood, transition: transition) }

    private func pause() { clock.pause(); music.pause(); videos.sync(current: nil, timeInScene: 0, playing: false) }
    private func resume() {
        withAnimation(.easeInOut(duration: 0.2)) { chrome = false }
        clock.play(); if !muted { music.resume() }
    }
    private func restart() {
        ended = false; countdown = nil
        clock.seek(0); music.play(mood); if muted { music.pause() }
        withAnimation(.easeInOut(duration: 0.2)) { chrome = false }
        clock.play()
    }
    private func finish() {
        if loop, !scenes.isEmpty { clock.seek(0); return }
        clock.pause(); clock.seek(max(0, total - 0.01)); music.pause()
        withAnimation(.easeInOut(duration: 0.4)) { ended = true; chrome = false }
        if next != nil, !asks { countdown = 5 }
    }
    private func playNext() {
        guard asks else { return startNext() }
        onward = true; countdown = nil; asking = true
    }
    private func startNext() {
        guard let n = next.flatMap({ MemoryCenter.current($0) }) ?? following() else { return leave() }
        closed = true
        countdown = nil
        app.memory = nil
        Task { try? await Task.sleep(for: .milliseconds(700)); app.memory = n   /* after the way back into the card */ }
    }

    // MARK: Steuerung

    private func controls(size: CGSize) -> some View {
        ZStack {
            VStack(spacing: 0) {
                topBar.padding(.horizontal, 16).padding(.top, 58)
                Spacer()
                MemoryScrubber(scenes: scenes, key: memory.key, total: total, clock: clock, scrubbing: $scrubbing)
                    .frame(height: 40)
                    .padding(.horizontal, 20).padding(.bottom, 18)
                HStack {
                    customize
                    Spacer()
                    circle("square.grid.3x3", size: BarSize.bottom) { pause(); grid = true }
                        .accessibilityLabel(String(localized: "Alle Fotos anzeigen"))
                }
                .padding(.horizontal, 20).padding(.bottom, 40)
            }
            Button { if clock.playing { pause() } else { clock.play(); if !muted { music.resume() } } } label: {
                Image(systemName: clock.playing ? "pause.fill" : "play.fill").font(.system(size: 34))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 84, height: 84).contentShape(.rect)
            }
            .glassEffect(.regular.tint(.black.opacity(0.35)).interactive(), in: .circle)
            .accessibilityLabel(clock.playing ? "Pause" : "Play")
            .accessibilityIdentifier("memory.play")
        }
        .font(.system(size: 19, weight: .semibold))
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .background {
            VStack {
                LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom).frame(height: 190)
                Spacer()
                LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom).frame(height: 260)
            }
            .ignoresSafeArea().allowsHitTesting(false)
        }
        .transition(.opacity)
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            // as wide as the buttons on the other side, so that the title stands in the middle
            circle("chevron.backward") { close() }
                .accessibilityLabel("Back").accessibilityIdentifier("memory.back")
                .frame(width: 2 * BarSize.top, alignment: .leading)
            VStack(spacing: 2) {
                Text(title).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                Text(mood == .none ? mood.title : String(localized: "Musik: \(mood.title)"))
                    .font(.system(size: 12, weight: .medium)).opacity(0.85).lineLimit(1)
            }
            .shadow(color: .black.opacity(0.5), radius: 6)
            .frame(maxWidth: .infinity)
            HStack(spacing: 0) {
                Button { muted.toggle() } label: {
                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: BarSize.top, height: BarSize.top).contentShape(.rect)
                }
                .accessibilityLabel(muted ? "Sound On" : "Sound Off")
                Menu {
                    Button("Start Over", systemImage: "arrow.counterclockwise") { restart() }
                    Button(String(localized: "Titel bearbeiten"), systemImage: "pencil") { pause(); renaming = true }
                    Button(String(localized: "Als Video teilen"), systemImage: "square.and.arrow.up") {
                        guard refresh() else { return }
                        let s = curated, t = title, st = style, m = mood
                        pause()
                        Task { await MemoryExport.share(memory, slides: s, title: t, style: st, mood: m, app: app) }
                    }
                    Divider()
                    MemoryMenuItems(memory: memory) { leave() }
                } label: { Image(systemName: "ellipsis").frame(width: BarSize.top, height: BarSize.top).contentShape(.rect) }
                    .accessibilityLabel(String(localized: "More"))
            }
            .glassEffect(.regular.tint(.black.opacity(0.35)).interactive(), in: .capsule)
        }
    }

    /// Photos' menu: Customize Look, Transition & Duration, Music, Loop
    private var customize: some View {
        Menu {
            Button("Customize Look", systemImage: "camera.filters") { pause(); looks = true; if !muted { music.resume() } }
            Menu("Transition & Duration", systemImage: "timer") {
                Section("Transition") {
                    Picker("Transition", selection: $transition) { ForEach(MemoryTransition.allCases) { Text($0.title).tag($0) } }
                        .pickerStyle(.inline).labelsHidden()
                }
                Section("Duration") {
                    Picker("Duration", selection: $length) {
                        Text(String(localized: "Kurz")).tag(0); Text(String(localized: "Mittel")).tag(1); Text(String(localized: "Lang")).tag(2)
                    }
                    .pickerStyle(.inline).labelsHidden()
                }
            }
            Menu {
                Toggle("Song Included", isOn: Binding(get: { mood != .none }, set: { _ in mood = song }))
                Toggle("Off", isOn: Binding(get: { mood == .none }, set: { _ in mood = .none }))
                Menu("Change Song") {
                    Picker("Song", selection: $mood) {
                        ForEach(MemoryMood.allCases.filter { $0 != .none }) { Label($0.title, systemImage: $0.icon).tag($0) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                }
            } label: {
                Label("Music", systemImage: "music.note")
                Text(mood.title)
            }
            Toggle("Loop", systemImage: "repeat", isOn: $loop)
        } label: {
            Text("Customize").font(.system(size: 16, weight: .semibold))
                .padding(.horizontal, 20).frame(height: BarSize.bottom).contentShape(.rect)
        }
        .menuOrder(.fixed)
        .glassEffect(.regular.tint(.black.opacity(0.35)).interactive(), in: .capsule)
        .accessibilityIdentifier("memory.customize")
    }

    private func circle(_ icon: String, size: CGFloat = BarSize.top, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: size, height: size) }
            .glassEffect(.regular.tint(.black.opacity(0.35)).interactive(), in: .circle)
    }

    // MARK: Ende (Apple: PlaybackEnd + Up Next)

    private func endOverlay(size: CGSize) -> some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(spacing: 18) {
                HStack {
                    circle("chevron.backward") { close() }.accessibilityLabel("Back")
                    Spacer()
                }
                .padding(.horizontal, 16).padding(.top, 58)
                Spacer()
                Text(title).font(.system(size: 34, weight: .bold)).multilineTextAlignment(.center)
                Text(memory.subtitle).font(.system(size: 15, weight: .semibold)).opacity(0.8)
                HStack(spacing: 28) {
                    VStack(spacing: 6) { circle("arrow.counterclockwise", size: 60) { restart() }; Text(String(localized: "Nochmal")).font(.footnote) }
                    VStack(spacing: 6) {
                        circle("square.and.arrow.up", size: 60) {
                            countdown = nil
                            guard refresh() else { return }
                            let s = curated, t = title, st = style, m = mood
                            Task { await MemoryExport.share(memory, slides: s, title: t, style: st, mood: m, app: app) }
                        }
                        Text(String(localized: "Teilen")).font(.footnote)
                    }
                }
                .padding(.top, 10)
                Spacer()
                if let n = next {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(String(localized: "Als Nächstes")).font(.system(size: 15, weight: .semibold))
                            Spacer()
                            if let c = countdown {
                                Button { countdown = nil } label: {
                                    Text(String(localized: "in \(c) s · Abbrechen")).font(.system(size: 13, weight: .medium)).opacity(0.8)
                                }
                            }
                        }
                        Button { playNext() } label: {
                            HStack(spacing: 12) {
                                AssetThumb(id: n.key.id, size: .thumbnail).frame(width: 64, height: 64)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(n.title).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                                    Text(n.subtitle).font(.system(size: 13)).opacity(0.75)
                                }
                                Spacer()
                                Image(systemName: "play.fill")
                            }
                            .padding(12)
                            .glassEffect(.regular.tint(.black.opacity(0.35)).interactive(), in: .rect(cornerRadius: 20))
                        }
                    }
                    .padding(.horizontal, 20).padding(.bottom, 50)
                }
            }
            .foregroundStyle(.white)
            .buttonStyle(.plain)
        }
        .transition(.opacity)
    }
}

/// The strip of pictures above the buttons: where the memory is, and a finger on it jumps there.
private struct MemoryScrubber: View {
    let scenes: [StoryScene]
    /// stands for the title
    let key: Asset
    let total: Double
    let clock: StoryClock
    @Binding var scrubbing: Bool

    private func picture(at t: Double) -> String { (scenes.last { $0.start <= t }?.assets.first ?? key).id }

    var body: some View {
        GeometryReader { g in
            let n = max(1, Int(g.size.width / 30)), w = g.size.width / CGFloat(n), h = g.size.height
            HStack(spacing: 0) {
                ForEach(0..<n, id: \.self) { i in
                    Color.white.opacity(0.15)
                        .overlay { AssetThumb(id: picture(at: (Double(i) + 0.5) / Double(n) * total)) }
                        .frame(width: w, height: h).clipped()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(alignment: .leading) {
                TimelineView(.animation(minimumInterval: 0.05, paused: !clock.playing)) { c in
                    let _ = clock.jumps
                    let at = total > 0 ? max(0, min(1, clock.time(c.date) / total)) : 0
                    Capsule().fill(.white).shadow(color: .black.opacity(0.5), radius: 3)
                        .frame(width: 5, height: h + 10)
                        .offset(x: (g.size.width - 5) * at)
                }
            }
            .contentShape(Rectangle().inset(by: -8))
            .highPriorityGesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    scrubbing = true
                    clock.seek(max(0, min(0.995, v.location.x / max(1, g.size.width))) * total)
                }
                .onEnded { _ in Task { scrubbing = false } })
        }
        .accessibilityElement()
        .accessibilityLabel("Position")
        .accessibilityValue(total > 0 ? "\(Int(clock.time() / total * 100)) percent" : "")
        .accessibilityAdjustableAction { d in
            let i = scenes.lastIndex { $0.start <= clock.time() } ?? 0, to = d == .increment ? i + 1 : i - 1
            if scenes.indices.contains(to) { clock.seek(scenes[to].start + 0.01) }
        }
        .accessibilityIdentifier("memory.strip")
    }
}

/// "Memory Looks": one card for each mix of song and look, to swipe through; both can also be chosen one by one.
private struct MemoryLooks: View {
    let memory: Memory
    @Binding var mood: MemoryMood
    @Binding var style: MemoryStyle
    @Environment(\.dismiss) private var dismiss
    @State private var cards: [MemoryMix]
    @State private var page: Int

    init(memory: Memory, mood: Binding<MemoryMood>, style: Binding<MemoryStyle>) {
        self.memory = memory
        _mood = mood; _style = style
        let now = MemoryMix(mood: mood.wrappedValue, style: style.wrappedValue)
        let all = MemoryMix.all.contains(now) ? MemoryMix.all : MemoryMix.all + [now]
        _cards = State(initialValue: all)
        _page = State(initialValue: all.firstIndex(of: now) ?? 0)
        _first = State(initialValue: now)
    }
    /// as it was when the page opened
    @State private var first: MemoryMix
    private var now: MemoryMix { MemoryMix(mood: mood, style: style) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                round("arrow.uturn.backward") { show(first) }
                    .disabled(now == first).opacity(now == first ? 0.5 : 1)
                    .accessibilityLabel("Undo")
                Spacer()
                Text("Memory Looks").font(.system(size: 17, weight: .semibold))
                Spacer()
                round("checkmark") { dismiss() }
                    .accessibilityLabel(String(localized: "Fertig")).accessibilityIdentifier("looks.done")
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            TabView(selection: $page) {
                ForEach(cards.indices, id: \.self) { i in
                    Color.black
                        .overlay { AssetThumb(id: memory.key.id, size: .preview).memoryStyle(cards[i].style) }
                        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                        .padding(.horizontal, 24).padding(.bottom, 44)
                        .accessibilityLabel(cards[i].title)
                        .tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            HStack(spacing: 12) {
                Image(systemName: mood.icon).font(.system(size: 20)).frame(width: 48, height: 48)
                    .background(.white.opacity(0.15), in: .rect(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 2) {
                    Text(mood.title).font(.system(size: 16, weight: .semibold))
                    Text(style.title).font(.system(size: 14)).opacity(0.75)
                }
                .lineLimit(1)
                Spacer()
                Menu {
                    Picker("Music", selection: Binding(get: { mood }, set: { show(MemoryMix(mood: $0, style: style)) })) {
                        ForEach(MemoryMood.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
                    }
                } label: { symbol("music.note") }
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Music")
                Menu {
                    Picker("Look", selection: Binding(get: { style }, set: { show(MemoryMix(mood: mood, style: $0)) })) {
                        ForEach(MemoryStyle.allCases) { Text($0.title).tag($0) }
                    }
                } label: { symbol("camera.filters") }
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Look")
            }
            .padding(.horizontal, 24).padding(.vertical, 14)
        }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .background(Color.black)
        .onChange(of: page) { _, i in
            guard cards.indices.contains(i), cards[i] != now else { return }
            mood = cards[i].mood; style = cards[i].style
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }

    /// The card of this mix; one of the owner's own goes to the end.
    private func show(_ m: MemoryMix) {
        if !cards.contains(m) { cards = MemoryMix.all + [m] }
        mood = m.mood; style = m.style
        withAnimation(.snappy) { page = cards.firstIndex(of: m) ?? 0 }
    }

    private func symbol(_ icon: String) -> some View {
        Image(systemName: icon).font(.system(size: 18, weight: .semibold)).frame(width: BarSize.top, height: BarSize.top).contentShape(.rect)
    }
    private func round(_ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { symbol(icon) }.glassEffect(.regular.interactive(), in: .circle)
    }
}
