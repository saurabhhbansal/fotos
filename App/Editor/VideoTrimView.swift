import SwiftUI
import AVKit
import CoreImage
import CryptoKit

/// Video bearbeiten: the same editor as for photos, opened on its “Video” tab (trim, sound, slo-mo).
struct VideoTrimView: View {
    let asset: Asset
    let onDone: (Asset) -> Void
    var body: some View { EditorView(asset: asset, onDone: onDone) }
}

/// Player, filmstrip and export of the video being edited. All times are seconds of the unedited video,
/// also for slo-mo clips (the player runs a stretched composition, `SlowMo` converts).
@MainActor @Observable
final class EditVideo {
    /// Made on first use: SwiftUI builds the view (and with it this object) more often than it shows it
    @ObservationIgnored private(set) lazy var player = AVPlayer()
    private(set) var source: AVAsset?
    private(set) var frames: [UIImage] = []
    private(set) var duration: Double = 0
    private(set) var time: Double = 0
    private(set) var playing = false
    /// A finger moves the playhead: the player shows where it is
    private(set) var scrubbing = false
    private(set) var fps = 30.0
    private(set) var hasAudio = true
    /// Ab 100 fps gilt ein Video als Zeitlupe: Standardbereich und Dehnung
    private(set) var slowDefault: SlowMo?
    /// The playhead has come to rest: the still picture for the other tabs is out of date.
    @ObservationIgnored var still: (() async -> Void)?

    @ObservationIgnored private let alive = Alive("EditVideo")
    @ObservationIgnored private var trim: VideoTrim?
    @ObservationIgnored private var look = EditState()
    @ObservationIgnored private var shown: (slow: SlowMo?, look: EditState)?
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    /// Play was asked for and the player is still being made ready
    @ObservationIgnored private var starting: Task<Void, Never>?
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var filming: Task<Void, Never>?
    /// `stop()` was called: a load still under way must set up nothing any more
    @ObservationIgnored private var stops = 0
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var nextSeek: Double?

    // MARK: Settings

    func range(_ t: VideoTrim?) -> ClosedRange<Double> {
        let a = max(0, min(t?.start ?? 0, duration)), b = min(duration, t?.end ?? duration)
        return a...max(a, b)
    }
    func slow(_ t: VideoTrim?) -> SlowMo? {
        guard let d = slowDefault else {
            guard let v = t?.speed, v > 0, abs(v - 1) > 0.01, duration > 0 else { return nil }
            return SlowMo(range: 0...duration, factor: 1 / v)
        }
        var s = SlowMo(range: d.range, factor: (t?.speed).map { $0 > 0 ? 1 / $0 : d.factor } ?? d.factor)
        if let a = t?.slowStart, let b = t?.slowEnd, b >= a { s.range = a...b }
        return s
    }
    /// "Playback Speed": as slow as the video's own pictures allow (24 a second at least). For slo-mo clips it is the slow part.
    var speeds: [Double] {
        [1] + (fps >= 100 ? [60, 30, 24] : abs(fps - 50) < 1 ? [25] : [30, 24]).map { $0 / fps }.filter { $0 < 0.9 }
    }
    func speed(_ t: VideoTrim?) -> Double {
        let now = t?.speed ?? slowDefault.map { 1 / $0.factor } ?? 1
        return speeds.min { abs($0 - now) < abs($1 - now) } ?? 1
    }
    /// Pictures a second in the saved file
    private func frameRate(_ s: SlowMo) -> Int32 { slowDefault != nil ? 30 : Int32(max(24, min(60, (fps / s.factor).rounded()))) }
    /// Länge beim Abspielen (Zeitlupe dehnt)
    func playLength(_ t: VideoTrim?) -> Double {
        let r = range(t)
        return slow(t).map { $0.play(r.upperBound) - $0.play(r.lowerBound) } ?? (r.upperBound - r.lowerBound)
    }
    /// Values that change nothing are left out, so “back to the full length” counts as not edited.
    func normal(_ t: VideoTrim) -> VideoTrim? {
        var t = t
        if t.start < 0.05 { t.start = 0 }
        if let e = t.end, e > duration - 0.05 { t.end = nil }
        if t.muted == false { t.muted = nil }
        if let v = t.speed, abs(v - (slowDefault.map { 1 / $0.factor } ?? 1)) < 0.01 { t.speed = nil }
        if let d = slowDefault, let a = t.slowStart, let b = t.slowEnd,
           abs(a - d.range.lowerBound) < 0.03, abs(b - d.range.upperBound) < 0.03 { t.slowStart = nil; t.slowEnd = nil }
        return t == VideoTrim() ? nil : t
    }

    // MARK: Load

    func load(_ av: AVAsset, trim: VideoTrim?) async -> Bool {
        let stopped = stops
        guard let d = try? await av.load(.duration).seconds, d.isFinite, d > 0 else { return false }
        source = av; duration = d; self.trim = trim
        slowDefault = await SlowMo.detect(av)
        if let track = try? await av.loadTracks(withMediaType: .video).first, let f = try? await track.load(.nominalFrameRate), f > 1 { fps = Double(f) }
        hasAudio = ((try? await av.loadTracks(withMediaType: .audio)) ?? []).isEmpty == false
        guard stops == stopped else { return false }
        time = range(trim).lowerBound
        player.actionAtItemEnd = .pause
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
        filming = Task { frames = await Self.strip(av, duration: d, count: 12) }
        return true
    }

    /// Small pictures for a filmstrip, evenly spread.
    static func strip(_ av: AVAsset, duration: Double, count n: Int) async -> [UIImage] {
        guard duration > 0 else { return [] }
        let gen = AVAssetImageGenerator(asset: av)
        gen.appliesPreferredTrackTransform = true; gen.maximumSize = CGSize(width: 160, height: 160)
        // near its own moment: without a limit a short clip shows its first frame again and again
        let near = CMTime(seconds: duration / Double(n) / 2, preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = near; gen.requestedTimeToleranceAfter = near
        let times = (0..<n).map { CMTime(seconds: duration * (Double($0) + 0.5) / Double(n), preferredTimescale: 600) }
        var out: [UIImage] = []
        for await r in gen.images(for: times) { if let cg = try? r.image { out.append(UIImage(cgImage: cg)) } }
        return out
    }

    /// The unedited frame under the playhead.
    func frame(full: Bool = false) async -> CIImage? {
        guard let source else { return nil }
        let gen = AVAssetImageGenerator(asset: source)
        gen.appliesPreferredTrackTransform = true
        if !full { gen.maximumSize = CGSize(width: 1600, height: 1600) }
        let close = CMTime(value: 1, timescale: 30)
        gen.requestedTimeToleranceBefore = close; gen.requestedTimeToleranceAfter = close
        let at = CMTime(seconds: min(time, max(0, duration - 0.05)), preferredTimescale: 600)
        guard let cg = try? await gen.image(at: at).image else { return nil }
        return CIImage(cgImage: cg)
    }

    // MARK: Playback

    private func tick(_ t: Double) {
        guard playing else { return }
        let r = range(trim)
        time = min(duration, slow(trim).map { $0.source(t) } ?? t)
        if time >= r.upperBound - 0.02 { pause(); seek(r.lowerBound) }
    }

    func toggle() { if playing || starting != nil { pause() } else { play() } }
    func play() {
        let r = range(trim)
        if time < r.lowerBound || time >= r.upperBound - 0.1 { seek(r.lowerBound) }
        starting?.cancel()
        starting = Task {
            await refreshNow()
            guard !Task.isCancelled else { return }     // paused or closed meanwhile
            starting = nil
            player.play(); playing = true
        }
    }
    func pause() {
        guard playing || starting != nil else { return }
        starting?.cancel(); starting = nil
        player.pause(); playing = false
        Task { await still?() }
    }

    /// Scrubbing: the newest position wins, never a queue of old ones.
    func seek(_ t: Double, settled: Bool = false) {
        time = min(duration, max(0, t))
        nextSeek = time
        if !seeking { chase() }
        if settled { Task { await still?() } }
    }
    func scrub(_ on: Bool) {
        guard on != scrubbing else { return }
        if on { pause(); scrubbing = true; Task { await refreshNow() } }
        else { Task { await still?(); scrubbing = false } }
    }
    private func chase() {
        guard let t = nextSeek else { return }
        nextSeek = nil; seeking = true
        let p = slow(trim).map { $0.play(t) } ?? t
        player.seek(to: CMTime(seconds: p, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.seeking = false
                self.chase()
            }
        }
    }

    /// Settings changed: sound at once, slo-mo and look as soon as they rest for a moment.
    func follow(_ s: EditState) {
        trim = s.video; player.isMuted = s.video?.isMuted ?? false
        look = s; look.video = nil
        refreshing?.cancel()
        refreshing = Task {
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled { await refreshNow() }
        }
    }
    func refreshNow() async {
        guard let source else { return }
        let slow = slow(trim), look = look
        if let s = shown, s.slow == slow, s.look == look, player.currentItem != nil { return }
        let before = shown
        shown = (slow, look)
        var item = player.currentItem
        if item == nil || before?.slow != slow {
            if let slow, let comp = try? await slow.composition(source) { item = SlowMo.item(comp) } else { item = AVPlayerItem(asset: source) }
        }
        guard let item else { return }
        let vc: AVMutableVideoComposition?
        if look.hasColor || look.hasGeometry {
            vc = try? await Self.composition(item.asset, look, renderer, rate: slow.map(frameRate))
        } else { vc = nil }
        guard shown?.slow == slow, shown?.look == look else { return }     // something newer is on its way
        item.videoComposition = vc
        if player.currentItem !== item { player.replaceCurrentItem(with: item) }
        seek(time)
    }
    @ObservationIgnored private let renderer = EditRenderer()

    func stop() {
        stops += 1
        filming?.cancel()
        starting?.cancel(); starting = nil
        player.pause(); playing = false; still = nil
        refreshing?.cancel()
        shown = nil     // a refresh still under way must not give the player its video back
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
        player.replaceCurrentItem(with: nil)
    }

    // MARK: Look and export

    /// Every frame goes through the photo renderer. Standard range (Rec. 709): the filters are made for it, and
    /// player, preview picture and saved file then agree.
    private static func composition(_ asset: AVAsset, _ s: EditState, _ r: EditRenderer, rate: Int32?) async throws -> AVMutableVideoComposition {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw EditError.render }
        let (natural, turn) = try await track.load(.naturalSize, .preferredTransform)
        let box = CGRect(origin: .zero, size: natural).applying(turn)
        var state = s; state.upgradeGeometry(box.size, force: true)
        let look = state, f = look.cropFrame(box.size)
        // video encoders want even sides
        let size = CGSize(width: max(16, CGFloat(f.a).rounded(.down) * 2), height: max(16, CGFloat(f.b).rounded(.down) * 2))
        let vc = try await AVMutableVideoComposition.videoComposition(with: asset, applyingCIFiltersWithHandler: { req in
            let out = r.apply(req.sourceImage, look), e = out.extent
            guard e.width > 0, e.height > 0, !e.isInfinite else {
                req.finish(with: req.sourceImage, context: r.context); return
            }
            let fit = out.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
                .transformed(by: CGAffineTransform(scaleX: size.width / e.width, y: size.height / e.height))
                .cropped(to: CGRect(origin: .zero, size: size))
            req.finish(with: fit, context: r.context)
        })
        vc.renderSize = size
        vc.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        vc.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        vc.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        if let rate { vc.frameDuration = CMTime(value: 1, timescale: rate); vc.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid }
        return vc
    }

    /// The finished .mov. Only cut or muted: copied without encoding again (full quality, HDR stays).
    func export(_ source: AVAsset, _ s: EditState, _ r: EditRenderer) async throws -> URL {
        pause()
        let slow = slow(s.video), range = range(s.video), look = s.hasColor || s.hasGeometry
        // without slo-mo the same composition with nothing stretched: one video and the playable sound track
        let comp = try await (slow ?? SlowMo(range: 0...0, factor: 1)).composition(source, trim: range, audio: !(s.video?.isMuted ?? false))
        let preset = look || slow != nil ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetPassthrough
        guard let ex = AVAssetExportSession(asset: comp, presetName: preset) else { throw EditError.render }
        if look {
            ex.videoComposition = try await Self.composition(comp, s, r, rate: slow.map(frameRate))
        } else if let slow {
            // Zeitlupe einrechnen: neu kodieren mit 30 Bildern/s, sonst würde das Ergebnis erneut als Zeitlupe gelten
            let vc = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: comp)
            vc.frameDuration = CMTime(value: 1, timescale: frameRate(slow))
            vc.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid   // sonst übernimmt der Export die 240-fps-Bildzeiten
            ex.videoComposition = vc
        }
        if slow != nil { ex.audioTimePitchAlgorithm = .varispeed }
        ex.metadata = (try? await source.load(.metadata)) ?? []             // Ort, Kamera, Aufnahmedatum
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("original-edit-\(UUID().uuidString).mov")
        do { try await ex.export(to: out, as: .mov) } catch { try? FileManager.default.removeItem(at: out); throw error }
        return out
    }

    nonisolated static func sha1(_ url: URL) throws -> String {
        var h = Insecure.SHA1()
        let f = try FileHandle(forReadingFrom: url)
        try f.forEachChunk { h.update(data: $0) }
        try f.close()
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

extension Fmt {
    /// 00:34.76
    static func moment(_ t: Double) -> String {
        let c = Int((max(0, t) * 100).rounded())
        return String(format: "%02d:%02d.%02d", c / 6000, c / 100 % 60, c % 100)
    }
    /// 00:34
    static func clock(_ t: Double) -> String {
        let s = Int(max(0, t))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

/// Sound on or off, left in the header of the Video tab
struct SoundButton: View {
    let session: EditSession
    let video: EditVideo
    var body: some View {
        let off = session.state.video?.isMuted == true
        Button { Haptics.light(); session.trim { $0.muted = !$0.isMuted } } label: {
            Image(systemName: off || !video.hasAudio ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(BarSize.topSymbol).foregroundStyle(off ? Color.yellow : .primary).frame(width: BarSize.inTop, height: BarSize.inTop)
        }
        .buttonStyle(.glass).buttonBorderShape(.circle)
        .disabled(!video.hasAudio)
        .accessibilityLabel(!video.hasAudio ? String(localized: "No sound") : off ? String(localized: "Ton ist aus") : String(localized: "Ton ist an")).accessibilityIdentifier("editor.sound")
    }
}

/// "Playback Speed": the video stretched over fewer pictures a second
struct SpeedMenu: View {
    let session: EditSession
    let video: EditVideo
    var body: some View {
        let now = video.speed(session.state.video)
        Menu {
            Picker("Playback Speed", selection: Binding(get: { now }, set: { v in session.trim { $0.speed = v } })) {
                ForEach(video.speeds, id: \.self) { s in Text(verbatim: "\(Int((s * 100).rounded()))% (\(Int((s * video.fps).rounded())) fps)").tag(s) }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: "gauge.with.dots.needle.67percent").font(.system(size: 20, weight: .medium))
                .foregroundStyle(session.state.video?.speed != nil ? Color.yellow : .primary)
                .frame(width: EditorView.bar, height: EditorView.bar).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Playback Speed").accessibilityIdentifier("editor.speed")
    }
}

/// Adjust, Filters and Crop of a video: play and find a frame, on the lower part of the picture
struct MiniPlayer: View {
    let video: EditVideo
    let trim: VideoTrim?
    @State private var from: Double?
    @GestureState private var touching = false

    var body: some View {
        let r = video.range(trim), length = max(0.01, r.upperBound - r.lowerBound)
        let part = min(1, max(0, (video.time - r.lowerBound) / length))
        HStack(alignment: .top, spacing: 10) {
            Button { video.toggle() } label: {
                Image(systemName: video.playing ? "pause.fill" : "play.fill").font(.system(size: 17)).frame(width: 26, height: 26).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(video.playing ? String(localized: "Pause") : String(localized: "Wiedergabe")).accessibilityIdentifier("editor.play")
            VStack(spacing: 2) {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.3))
                        Capsule().fill(.white).frame(width: max(7, g.size.width * part))
                    }
                    .frame(height: 7).frame(maxHeight: .infinity)
                    .contentShape(.rect)
                    .gesture(DragGesture(minimumDistance: 2)
                        .updating($touching) { _, on, _ in on = true }
                        .onChanged { v in
                            if from == nil { from = part; video.scrub(true) }
                            let p = min(1, max(0, (from ?? 0) + v.translation.width / max(1, g.size.width)))
                            video.seek(r.lowerBound + p * length)
                        }
                        .onEnded { _ in release() })
                    // also where iOS takes the gesture away (a call, another gesture): `onEnded` never comes then
                    .onChange(of: touching) { _, on in if !on { release() } }
                }
                .frame(height: 26)
                HStack {
                    Text(verbatim: Fmt.clock(video.time - r.lowerBound))
                    Spacer()
                    Text(verbatim: Fmt.clock(video.playLength(trim)))
                }
                .font(.system(size: 13).monospacedDigit())
            }
        }
        .foregroundStyle(.white).shadow(color: .black.opacity(0.6), radius: 3)
    }

    private func release() {
        guard from != nil else { return }
        from = nil; video.scrub(false)
    }
}

/// The Video tab: the filmstrip with the play button, like Photos. Slo-mo clips have their slow part below it.
struct VideoControlsPane: View {
    let session: EditSession
    let video: EditVideo
    @Binding var scrubbing: Bool

    var body: some View {
        let trim = session.state.video
        VStack(spacing: 10) {
            HStack(spacing: 1) {
                Button { video.toggle() } label: {
                    Image(systemName: video.playing ? "pause.fill" : "play.fill").font(.system(size: 22)).foregroundStyle(.white)
                        .frame(width: 47, height: 51).background(TrimBar.gray, in: .rect(topLeadingRadius: 5, bottomLeadingRadius: 5)).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(video.playing ? String(localized: "Pause") : String(localized: "Wiedergabe")).accessibilityIdentifier("editor.play")
                TrimBar(session: session, video: video, range: video.range(trim), scrubbing: $scrubbing).frame(height: 51)
            }
            if video.slowDefault != nil, let slow = video.slow(trim), slow.factor > 1 {
                SlowMoBar(session: session, video: video, range: slow.range).frame(height: 30).padding(.leading, 48)
            }
        }
        .padding(.horizontal, 16).padding(.top, 18)
    }
}

/// Filmstrip with a handle at both ends; dragging anywhere else moves the playhead.
private struct TrimBar: View {
    static let gray = Color(white: 0.42)
    let session: EditSession
    let video: EditVideo
    let range: ClosedRange<Double>
    @Binding var scrubbing: Bool
    private enum Grip { case start, end, playhead }
    @State private var grip: (Grip, from: Double)?
    @GestureState private var touching = false
    private let handle: CGFloat = 18, tall: CGFloat = 51, film: CGFloat = 41

    var body: some View {
        GeometryReader { g in
            let w = max(1, g.size.width - 2 * handle), d = max(video.duration, 0.01)
            let x0 = CGFloat(range.lowerBound / d) * w, x1 = CGFloat(range.upperBound / d) * w + handle
            let cut = range.lowerBound > 0 || range.upperBound < video.duration || (grip.map { $0.0 != .playhead } ?? false)
            let head = handle + CGFloat(min(video.time, d) / d) * w, y = (tall - film) / 2
            ZStack(alignment: .topLeading) {
                UnevenRoundedRectangle(bottomTrailingRadius: 5, topTrailingRadius: 5).fill(Self.gray)
                HStack(spacing: 0) {
                    ForEach(Array(video.frames.enumerated()), id: \.offset) { _, f in
                        Image(uiImage: f).resizable().scaledToFill()
                            .frame(width: w / CGFloat(max(1, video.frames.count)), height: film).clipped()
                    }
                }
                .frame(width: w, height: film, alignment: .leading).background(.black).offset(x: handle, y: y)
                Color.black.opacity(0.6).frame(width: max(0, x0), height: film).offset(x: handle, y: y)
                Color.black.opacity(0.6).frame(width: max(0, w + handle - x1), height: film).offset(x: x1, y: y)
                if cut {
                    TrimFrame(handle: handle, edge: y).fill(.yellow, style: FillStyle(eoFill: true))
                        .frame(width: x1 + handle - x0, height: tall).offset(x: x0)
                }
                chevron("chevron.compact.left", cut).offset(x: x0)
                chevron("chevron.compact.right", cut).offset(x: x1)
                Capsule().fill(.white).frame(width: 4, height: tall).shadow(color: .black.opacity(0.5), radius: 2).offset(x: head - 2)
                if grip != nil {
                    // the time stands over the photo, a thin line leads down to the playhead
                    Rectangle().fill(.white).frame(width: 1, height: 18).offset(x: head - 0.5, y: -21)
                    Text(verbatim: Fmt.moment(video.time)).font(.system(size: 16).monospacedDigit()).foregroundStyle(.white)
                        .padding(.horizontal, 7).frame(height: 28).background(.regularMaterial, in: .rect(cornerRadius: 5))
                        .environment(\.colorScheme, .dark).fixedSize()
                        .frame(width: 90).offset(x: min(g.size.width - 90, max(-48, head - 45)), y: -58)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($touching) { _, on, _ in on = true }
                .onChanged { v in drag(v, w: w, x0: x0, x1: x1, d: d) }
                .onEnded { _ in release() })
            .onChange(of: touching) { _, on in if !on { release() } }     // cancelled by iOS: no `onEnded`
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "Video")).accessibilityIdentifier("editor.trim")
        .accessibilityValue(Fmt.duration(Int((range.upperBound - range.lowerBound) * 1000)))
    }

    private func chevron(_ name: String, _ on: Bool) -> some View {
        Image(systemName: name).font(.system(size: 19, weight: .bold)).foregroundStyle(on ? Color.black : .white)
            .frame(width: handle, height: tall)
    }

    private func release() {
        guard let g = grip?.0 else { return }
        video.seek(g == .playhead ? video.time : g == .start ? range.lowerBound : range.upperBound, settled: true)
        grip = nil; session.interacting = false; scrubbing = false
    }

    private func drag(_ v: DragGesture.Value, w: CGFloat, x0: CGFloat, x1: CGFloat, d: Double) {
        if grip == nil {
            let x = v.startLocation.x
            let near0 = abs(x - (x0 + handle / 2)), near1 = abs(x - (x1 + handle / 2))
            let g: Grip = min(near0, near1) > 26 ? .playhead : near0 <= near1 ? .start : .end
            video.pause()
            grip = (g, g == .start ? range.lowerBound : g == .end ? range.upperBound : Double((x - handle) / w) * d)
            session.interacting = true; scrubbing = true
            if g != .playhead { Haptics.selection() }
        }
        guard let (g, from) = grip else { return }
        let t = from + Double(v.translation.width / w) * d, least = min(0.5, d)
        switch g {
        case .playhead: video.seek(min(range.upperBound, max(range.lowerBound, t)))
        case .start:
            let to = max(0, min(range.upperBound - least, t))
            if to == 0, range.lowerBound > 0 { Haptics.rigid() }
            session.trim { $0.start = to }; video.seek(to)
        case .end:
            let to = min(d, max(range.lowerBound + least, t))
            if to == d, range.upperBound < d { Haptics.rigid() }
            session.trim { $0.end = to }; video.seek(to)
        }
    }
}

/// Handles left and right with a thin bar above and below.
private struct TrimFrame: Shape {
    let handle: CGFloat, edge: CGFloat
    func path(in r: CGRect) -> Path {
        var p = Path(roundedRect: r, cornerRadius: 5)
        p.addRect(CGRect(x: r.minX + handle, y: r.minY + edge, width: max(0, r.width - 2 * handle), height: max(0, r.height - 2 * edge)))
        return p
    }
}

/// Zeitlupen-Leiste wie Apple: dichte Striche = normal, weite Striche = verlangsamt, zwei weiße Griffe.
private struct SlowMoBar: View {
    let session: EditSession
    let video: EditVideo
    let range: ClosedRange<Double>
    @State private var grip: (low: Bool, from: Double)?
    @GestureState private var touching = false
    private let inset: CGFloat = 18

    var body: some View {
        GeometryReader { g in
            let w = max(1, g.size.width - 2 * inset), d = max(video.duration, 0.01)
            let x0 = inset + CGFloat(range.lowerBound / d) * w, x1 = inset + CGFloat(range.upperBound / d) * w
            ZStack(alignment: .leading) {
                Canvas { ctx, size in
                    var x = inset
                    while x < size.width - inset {
                        let slow = x >= x0 && x <= x1
                        let y: CGFloat = slow ? 4 : 8
                        ctx.fill(Path(CGRect(x: x, y: y, width: 1.5, height: size.height - 2 * y)), with: .color(.primary.opacity(slow ? 0.9 : 0.45)))
                        x += slow ? 9 : 3
                    }
                }
                Capsule().fill(.white).frame(width: 6, height: 30).offset(x: x0 - 3)
                Capsule().fill(.white).frame(width: 6, height: 30).offset(x: x1 - 3)
            }
            .contentShape(Rectangle().inset(by: -6))
            .gesture(DragGesture(minimumDistance: 1)
                .updating($touching) { _, on, _ in on = true }
                .onChanged { v in
                    if grip == nil {
                        let low = abs(v.startLocation.x - x0) <= abs(v.startLocation.x - x1)
                        video.pause(); session.interacting = true; Haptics.selection()
                        grip = (low, low ? range.lowerBound : range.upperBound)
                    }
                    guard let grip else { return }
                    let t = grip.from + Double(v.translation.width / w) * d
                    let a = grip.low ? max(0, min(range.upperBound - 0.2, t)) : range.lowerBound
                    let b = grip.low ? range.upperBound : min(d, max(range.lowerBound + 0.2, t))
                    session.trim { $0.slowStart = a; $0.slowEnd = b }
                }
                .onEnded { _ in release() })
            .onChange(of: touching) { _, on in if !on { release() } }     // cancelled by iOS: no `onEnded`
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(String(localized: "Zeitlupe"))
    }

    private func release() {
        guard grip != nil else { return }
        grip = nil; session.interacting = false
    }
}
