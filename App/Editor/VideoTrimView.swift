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
    private(set) var hasAudio = true
    /// Ab 100 fps gilt ein Video als Zeitlupe: Standardbereich und Dehnung
    private(set) var slowDefault: SlowMo?
    /// The playhead has come to rest: the still picture for the other tabs is out of date.
    @ObservationIgnored var still: (() async -> Void)?

    @ObservationIgnored private var trim: VideoTrim?
    @ObservationIgnored private var look = EditState()
    @ObservationIgnored private var shown: (slow: SlowMo?, look: EditState)?
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var nextSeek: Double?

    // MARK: Settings

    func range(_ t: VideoTrim?) -> ClosedRange<Double> {
        let a = max(0, min(t?.start ?? 0, duration)), b = min(duration, t?.end ?? duration)
        return a...max(a, b)
    }
    func slow(_ t: VideoTrim?) -> SlowMo? {
        guard var s = slowDefault else { return nil }
        if let a = t?.slowStart, let b = t?.slowEnd, b >= a { s.range = a...b }
        return s
    }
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
        if let d = slowDefault, let a = t.slowStart, let b = t.slowEnd,
           abs(a - d.range.lowerBound) < 0.03, abs(b - d.range.upperBound) < 0.03 { t.slowStart = nil; t.slowEnd = nil }
        return t == VideoTrim() ? nil : t
    }

    // MARK: Load

    func load(_ av: AVAsset, trim: VideoTrim?) async -> Bool {
        guard let d = try? await av.load(.duration).seconds, d.isFinite, d > 0 else { return false }
        source = av; duration = d; self.trim = trim
        slowDefault = await SlowMo.detect(av)
        hasAudio = ((try? await av.loadTracks(withMediaType: .audio)) ?? []).isEmpty == false
        time = range(trim).lowerBound
        player.actionAtItemEnd = .pause
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
        Task { frames = await Self.strip(av, duration: d, count: 12) }
        return true
    }

    /// Small pictures for a filmstrip, evenly spread.
    static func strip(_ av: AVAsset, duration: Double, count n: Int) async -> [UIImage] {
        guard duration > 0 else { return [] }
        let gen = AVAssetImageGenerator(asset: av)
        gen.appliesPreferredTrackTransform = true; gen.maximumSize = CGSize(width: 160, height: 160)
        let times = (0..<n).map { CMTime(seconds: duration * (Double($0) + 0.5) / Double(n), preferredTimescale: 600) }
        var out: [UIImage] = []
        for await r in gen.images(for: times) { if let cg = try? r.image { out.append(UIImage(cgImage: cg)) } }
        return out
    }

    /// The unedited frame under the playhead.
    func frame() async -> CIImage? {
        guard let source else { return nil }
        let gen = AVAssetImageGenerator(asset: source)
        gen.appliesPreferredTrackTransform = true; gen.maximumSize = CGSize(width: 1600, height: 1600)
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

    func toggle() { if playing { pause() } else { play() } }
    func play() {
        let r = range(trim)
        if time < r.lowerBound || time >= r.upperBound - 0.1 { seek(r.lowerBound) }
        Task {
            await refreshNow()
            player.play(); playing = true
        }
    }
    func pause() {
        guard playing else { return }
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
        if look.hasColor || look.hasGeometry {
            item.videoComposition = try? await Self.composition(item.asset, look, renderer, slow: slow != nil)
        } else if item.videoComposition != nil { item.videoComposition = nil }
        guard shown?.slow == slow, shown?.look == look else { return }     // something newer is on its way
        if player.currentItem !== item { player.replaceCurrentItem(with: item) }
        seek(time)
    }
    @ObservationIgnored private let renderer = EditRenderer()

    func stop() {
        player.pause(); playing = false; still = nil
        refreshing?.cancel()
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
        player.replaceCurrentItem(with: nil)
    }

    // MARK: Look and export

    /// Every frame goes through the photo renderer. Standard range (Rec. 709): the filters are made for it, and
    /// player, preview picture and saved file then agree.
    private static func composition(_ asset: AVAsset, _ s: EditState, _ r: EditRenderer, slow: Bool) async throws -> AVMutableVideoComposition {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw EditError.render }
        let (natural, turn) = try await track.load(.naturalSize, .preferredTransform)
        let box = CGRect(origin: .zero, size: natural).applying(turn)
        var state = s; state.upgradeGeometry(box.size, force: true)
        let look = state, f = look.cropFrame(box.size)
        // video encoders want even sides
        let size = CGSize(width: max(16, CGFloat(f.a).rounded(.down) * 2), height: max(16, CGFloat(f.b).rounded(.down) * 2))
        let vc = try await AVMutableVideoComposition.videoComposition(with: asset, applyingCIFiltersWithHandler: { req in
            let out = r.apply(req.sourceImage, look), e = out.extent
            let fit = out.transformed(by: CGAffineTransform(scaleX: size.width / e.width, y: size.height / e.height))
                .cropped(to: CGRect(origin: .zero, size: size))
            req.finish(with: fit, context: r.context)
        })
        vc.renderSize = size
        vc.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        vc.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        vc.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        if slow { vc.frameDuration = CMTime(value: 1, timescale: 30); vc.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid }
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
            ex.videoComposition = try await Self.composition(comp, s, r, slow: slow != nil)
        } else if slow != nil {
            // Zeitlupe einrechnen: neu kodieren mit 30 Bildern/s, sonst würde das Ergebnis erneut als Zeitlupe gelten
            let vc = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: comp)
            vc.frameDuration = CMTime(value: 1, timescale: 30)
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

/// The Video tab: sound, length, and the filmstrip with the play button, like Photos.
struct VideoControlsPane: View {
    let session: EditSession
    let video: EditVideo

    var body: some View {
        let trim = session.state.video
        VStack(spacing: 12) {
            HStack {
                Button {
                    Haptics.light()
                    session.trim { $0.muted = !$0.isMuted }
                } label: {
                    Image(systemName: trim?.isMuted == true || !video.hasAudio ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 17, weight: .semibold)).foregroundStyle(trim?.isMuted == true ? Color.yellow : .white)
                        .frame(width: 44, height: 44).contentShape(.circle)
                }
                .buttonStyle(.plain).glassEffect(.regular.interactive(), in: .circle)
                .disabled(!video.hasAudio)
                .accessibilityLabel(trim?.isMuted == true ? String(localized: "Ton ist aus") : String(localized: "Ton ist an"))
                Spacer()
                Text(Fmt.duration(Int(video.playLength(trim) * 1000)))
                    .font(.system(size: 15, weight: .semibold).monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Color.clear.frame(width: 44, height: 44)
            }
            if let slow = video.slow(trim) { SlowMoBar(session: session, video: video, range: slow.range).frame(height: 30).padding(.leading, 52) }
            HStack(spacing: 2) {
                Button { video.toggle() } label: {
                    Image(systemName: video.playing ? "pause.fill" : "play.fill").font(.system(size: 20))
                        .frame(width: 50, height: 56).contentShape(.rect)
                }
                .buttonStyle(.plain).background(Color(white: 0.2))
                .accessibilityLabel(video.playing ? String(localized: "Pause") : String(localized: "Wiedergabe"))
                TrimBar(session: session, video: video, range: video.range(trim)).frame(height: 56).background(Color(white: 0.2))
            }
            .clipShape(.rect(cornerRadius: 10))
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }
}

/// Filmstrip with a handle at both ends; dragging anywhere else moves the playhead.
private struct TrimBar: View {
    let session: EditSession
    let video: EditVideo
    let range: ClosedRange<Double>
    private enum Grip { case start, end, playhead }
    @State private var grip: (Grip, from: Double)?
    private let handle: CGFloat = 18

    var body: some View {
        GeometryReader { g in
            let w = max(1, g.size.width - 2 * handle), d = max(video.duration, 0.01)
            let x0 = CGFloat(range.lowerBound / d) * w, x1 = CGFloat(range.upperBound / d) * w + handle
            let cut = range.lowerBound > 0 || range.upperBound < video.duration || (grip.map { $0.0 != .playhead } ?? false)
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    ForEach(Array(video.frames.enumerated()), id: \.offset) { _, f in
                        Image(uiImage: f).resizable().scaledToFill()
                            .frame(width: w / CGFloat(max(1, video.frames.count)), height: 48).clipped()
                    }
                }
                .frame(width: w, height: 48, alignment: .leading).offset(x: handle, y: 4)
                Color.black.opacity(0.6).frame(width: max(0, x0), height: 48).offset(x: handle, y: 4)
                Color.black.opacity(0.6).frame(width: max(0, w + handle - x1), height: 48).offset(x: x1, y: 4)
                TrimFrame(handle: handle).fill(cut ? Color.yellow : Color(white: 0.2), style: FillStyle(eoFill: true))
                    .frame(width: x1 + handle - x0, height: 56).offset(x: x0)
                chevron("chevron.compact.left", cut).offset(x: x0)
                chevron("chevron.compact.right", cut).offset(x: x1)
                Capsule().fill(.white).frame(width: 4, height: 56).shadow(color: .black.opacity(0.5), radius: 2)
                    .offset(x: handle + CGFloat(min(video.time, d) / d) * w - 2)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in drag(v, w: w, x0: x0, x1: x1, d: d) }
                .onEnded { _ in
                    if let g = grip?.0 { video.seek(g == .playhead ? video.time : g == .start ? range.lowerBound : range.upperBound, settled: true) }
                    grip = nil; session.interacting = false
                })
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "Video"))
        .accessibilityValue(Fmt.duration(Int((range.upperBound - range.lowerBound) * 1000)))
    }

    private func chevron(_ name: String, _ on: Bool) -> some View {
        Image(systemName: name).font(.system(size: 19, weight: .bold)).foregroundStyle(on ? Color.black : .white)
            .frame(width: handle, height: 56)
    }

    private func drag(_ v: DragGesture.Value, w: CGFloat, x0: CGFloat, x1: CGFloat, d: Double) {
        if grip == nil {
            let x = v.startLocation.x
            let near0 = abs(x - (x0 + handle / 2)), near1 = abs(x - (x1 + handle / 2))
            let g: Grip = min(near0, near1) > 26 ? .playhead : near0 <= near1 ? .start : .end
            video.pause()
            grip = (g, g == .start ? range.lowerBound : g == .end ? range.upperBound : Double((x - handle) / w) * d)
            session.interacting = true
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
    let handle: CGFloat
    func path(in r: CGRect) -> Path {
        var p = Path(roundedRect: r, cornerRadius: 7)
        p.addRect(CGRect(x: r.minX + handle, y: r.minY + 4, width: max(0, r.width - 2 * handle), height: max(0, r.height - 8)))
        return p
    }
}

/// Zeitlupen-Leiste wie Apple: dichte Striche = normal, weite Striche = verlangsamt, zwei weiße Griffe.
private struct SlowMoBar: View {
    let session: EditSession
    let video: EditVideo
    let range: ClosedRange<Double>
    @State private var grip: (low: Bool, from: Double)?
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
                        ctx.fill(Path(CGRect(x: x, y: y, width: 1.5, height: size.height - 2 * y)), with: .color(.white.opacity(slow ? 0.9 : 0.45)))
                        x += slow ? 9 : 3
                    }
                }
                Capsule().fill(.white).frame(width: 6, height: 30).offset(x: x0 - 3)
                Capsule().fill(.white).frame(width: 6, height: 30).offset(x: x1 - 3)
            }
            .contentShape(Rectangle().inset(by: -6))
            .gesture(DragGesture(minimumDistance: 1)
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
                .onEnded { _ in grip = nil; session.interacting = false })
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(String(localized: "Zeitlupe"))
    }
}
