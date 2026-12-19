import SwiftUI
import AVKit

/// One player for the selected clip. Keep the sound preference across swipes.
@MainActor @Observable
final class VideoState {
    private(set) var id = ""
    private(set) var player: AVPlayer?
    /// The player's oriented size supersedes a missing or approximate poster.
    private(set) var presentationRatio: CGFloat?
    private(set) var playing = false
    var muted = true { didSet { updateAudio() } }
    private(set) var hasAudio = false { didSet { updateAudio() } }
    private(set) var routesAvailable = false
    // AirPlay route discovery is unavailable on Simulator, where creating
    // AVRouteDetector can return a null Objective-C object.
    #if !targetEnvironment(simulator)
    @ObservationIgnored private let routes = AVRouteDetector()
    #endif

    @ObservationIgnored private var volumeObserver: NSKeyValueObservation?
    @ObservationIgnored private var volumeRoute: [String] = []

    private func updateAudio() {
        let audible = hasAudio && !muted
        if !audible { player?.isMuted = true }
        guard playing, hasAudio, let player else {
            volumeObserver = nil
            PlaybackAudioSession.release()
            return
        }
        PlaybackAudioSession.activate(audible: audible)
        player.isMuted = !audible
        guard volumeObserver == nil else { return }
        let session = AVAudioSession.sharedInstance()
        volumeRoute = session.currentRoute.outputs.map(\.uid)
        volumeObserver = session.observe(\.outputVolume, options: [.old, .new]) { [weak self, weak player] session, change in
            guard let old = change.oldValue, let new = change.newValue, new != old else { return }
            let route = session.currentRoute.outputs.map(\.uid)
            Task { @MainActor in
                guard let self, let player, self.player === player, self.playing, self.hasAudio,
                      UIApplication.shared.applicationState == .active else { return }
                // A different speaker or pair of headphones has its own volume.
                guard self.volumeRoute == route else { self.volumeRoute = route; return }
                let mute = PlaybackInput.muted(after: new, from: old, wasMuted: self.muted)
                if self.muted != mute { self.muted = mute }
            }
        }
    }

    private(set) var time: Double = 0
    private(set) var duration: Double = 0
    /// Zeitlupe (120/240 fps): wird verlangsamt abgespielt wie bei Apple
    private(set) var slowMo: SlowMo?
    /// Weder Wiedergabedatei noch Ausweichweg sind auf dem iPhone abspielbar → Hinweis statt schwarzem Bild
    private(set) var unplayable = false
    /// Ignore periodic time updates while seeking.
    private(set) var scrubbing = false
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    /// play() kam, bevor der Player stand (lokale Kopie wird noch gesucht)
    @ObservationIgnored private var pendingPlay = false
    // Video-Diagnose (… → „Video-Diagnose kopieren“, GitHub-Issue #1): was wann passiert ist
    @ObservationIgnored private var started = Date()
    @ObservationIgnored private var log: [String] = []
    @ObservationIgnored private var watchers: [NSKeyValueObservation] = []
    @ObservationIgnored private var stallObserver: NSObjectProtocol?
    @ObservationIgnored private var source = ""

    /// Neues Video zeigen (alter Player wird angehalten und freigegeben).
    func attach(_ asset: Asset) {
        guard asset.id != id else { return }
        stop()
        id = asset.id
        duration = Double(asset.durationMs ?? 0) / 1000
        started = Date(); log = []; source = ""
        note("open video, \(Int(duration)) s")
        // Liegt das Video auch auf diesem iPhone, spielt es von dort (wie die Immich-App und Apple): sofort da,
        // egal ob der Server es umwandeln kann
        guard LocalCopy.allowed else { note("no photo access, using server"); beginServer(asset); return }
        let want = asset.id
        Task { [weak self] in
            let local = await LocalCopy.video(want)
            guard let self, self.id == want else { return }
            if let local {
                // Photos and the kept small copy are files; a Drime stream keeps its fallback.
                let file = local.url.isFileURL
                self.source = file ? "local copy on this iPhone" : "Drime stream"
                self.note("source: \(self.source)")
                self.begin(asset, av: local, local: file)
            }
            else { self.note("no local copy on this iPhone"); self.beginServer(asset) }
        }
    }

    private func beginServer(_ asset: Asset) {
        let want = asset.id
        Task { [weak self] in
            guard let av = await MediaSource.shared.playbackAsset(want), let self, self.id == want else { return }
            let file = av.url.isFileURL
            self.source = file ? "local copy on this iPhone" : "Drime stream"
            self.note("source: \(self.source)")
            self.begin(asset, av: av, local: file)
        }
    }

    private func begin(_ asset: Asset, av: AVURLAsset, local: Bool) {
        let p = AVPlayer(playerItem: AVPlayerItem(asset: av))
        p.isMuted = true
        player = p
        timeObserver = p.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.player === p, !self.scrubbing, !self.seeking, t.seconds.isFinite else { return }
                self.time = t.seconds
                if let d = p.currentItem?.duration.seconds, d.isFinite, d > 0 { self.duration = d }
            }
        }
        observeEnd(p)
        watch(p)
        let want = asset.id
        Task { [weak self] in
            // Normalfall sofort abspielen; erst wenn iOS die Datei nicht dekodieren kann, Ausweichweg suchen
            let playable = try? await av.load(.isPlayable)
            self?.note("playable: \(playable.map { String($0) } ?? "unknown")")
            guard !local else { return }
            if playable != false {
                // A stream can report playable and still never deliver a frame. Give it a moment to get ready.
                guard let item = self?.player?.currentItem else { return }
                for _ in 0..<40 where item.status == .unknown {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                guard let self, self.id == want, self.player?.currentItem === item, item.status != .readyToPlay else { return }
                self.note("stream not ready (status \(item.status.rawValue)), using the downloaded original")
            }
            let alt = await ImmichClient.shared.playableFallback(for: want)
            guard let self, self.id == want, let p = self.player else { return }
            self.note("fallback: \(alt?.url.path() ?? "none found")")
            if let alt { self.source = alt.url.path() }
            guard let alt else { self.unplayable = true; self.pause(); return }
            p.replaceCurrentItem(with: AVPlayerItem(asset: alt))
            self.observeEnd(p)
            if self.playing && !self.scrubbing { p.play() }
        }
        Task { [weak self] in
            guard (try? await av.load(.isPlayable)) == true,
                  let s = await SlowMo.detect(av), let comp = try? await s.composition(av) else { return }
            guard let self, self.id == want, let p = self.player else { return }
            let original = p.currentItem
            let slow = SlowMo.item(comp)
            p.replaceCurrentItem(with: slow)
            self.note("slo-mo x\(s.factor)")
            self.slowMo = s
            self.duration = (try? await comp.load(.duration).seconds) ?? self.duration
            self.observeEnd(p)
            if self.playing && !self.scrubbing { p.play() }
            // Scheitert die Zeitlupen-Wiedergabe (z. B. unbekannte Tonspur), lieber normal abspielen als schwarz bleiben
            for _ in 0..<50 where slow.status == .unknown { try? await Task.sleep(for: .milliseconds(100)) }
            guard slow.status == .failed, self.id == want, p.currentItem === slow, let original else { return }
            PerfLog.mark("Zeitlupe fehlgeschlagen, normale Wiedergabe: \(slow.error?.localizedDescription ?? "")")
            p.replaceCurrentItem(with: AVPlayerItem(asset: original.asset))
            self.slowMo = nil
            self.duration = (try? await original.asset.load(.duration).seconds) ?? self.duration
            self.observeEnd(p)
            if self.playing && !self.scrubbing { p.play() }
        }
        if pendingPlay { pendingPlay = false; play() }
    }

    private func observeEnd(_ p: AVPlayer) {
        invalidateSeeks()
        if let item = p.currentItem {
            Task { [weak self, weak p] in
                let audio = try? await item.asset.loadTracks(withMediaType: .audio)
                guard let self, let p, self.player === p, p.currentItem === item else { return }
                self.hasAudio = audio?.isEmpty != true
            }
        }
        if let e = endObserver { NotificationCenter.default.removeObserver(e) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: p.currentItem, queue: .main) { [weak self, weak p] _ in
            MainActor.assumeIsolated {
                // Loop only a playing clip. Seeking to the end while paused must stay there.
                guard let self, let p, self.player === p, self.playing, !self.scrubbing, !self.seeking else { return }
                self.time = 0
                self.seek(to: 0)
            }
        }
    }

    func play() {
        guard let p = player else { pendingPlay = true; return }
        playing = true
        updateAudio()
        guard !scrubbing, !seeking else { return }
        if duration > 0, time >= duration - 0.015 {
            time = 0
            seek(to: 0)
        } else { p.play() }
    }

    func pause() {
        pendingPlay = false
        playing = false
        stalled = false
        player?.pause()
        updateAudio()
    }

    func toggle() { playing ? pause() : play() }

    private(set) var scrubSpeed: CGFloat = 1
    @ObservationIgnored private var seekRevision = 0
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var pendingSeek: Double?
    @ObservationIgnored private var stalled = false

    private func invalidateSeeks() {
        seekRevision += 1
        seeking = false
        pendingSeek = nil
        stalled = false
    }

    func beginScrub() {
        guard let player, !scrubbing else { return }
        scrubbing = true
        scrubSpeed = 1
        stalled = false
        // Preserve the user's play/pause intent through tracking and the final seek.
        player.pause()
    }

    func scrub(to fraction: Double, speed: CGFloat = 1) {
        guard scrubbing, duration > 0 else { return }
        if speed != scrubSpeed { scrubSpeed = speed }
        let target = max(0, min(1, fraction)) * duration
        guard target != time else { return }
        time = target
        seek(to: target)
    }

    func endScrub() {
        guard scrubbing else { return }
        scrubbing = false
        // A playing video loops at its end. A paused video can inspect the last frame.
        if playing && time >= duration - 0.001 { time = 0 }
        let waitingForPreview = seeking
        seek(to: time)
        // A streamed key frame near the old position can take seconds. Don't
        // let that outdated request hold up the release position indefinitely.
        if waitingForPreview {
            let revision = seekRevision
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                guard let self, !self.scrubbing, self.seeking, self.seekRevision == revision,
                      let target = self.pendingSeek else { return }
                self.invalidateSeeks()
                self.player?.currentItem?.cancelPendingSeeks()
                self.seek(to: target)
            }
        }
    }

    /// Keep just the newest target while AVPlayer seeks. In particular, don't
    /// issue play() against an outstanding preview or a cancelled seek.
    private func seek(to target: Double, retry: Bool = false) {
        guard let p = player, let item = p.currentItem else { return }
        if seeking { pendingSeek = target; return }
        seeking = true
        seekRevision += 1
        let revision = seekRevision
        let streamed = (item.asset as? AVURLAsset)?.url.isFileURL == false
        let tolerance = scrubbing || retry ? CMTime(seconds: 0.15, preferredTimescale: 600)
            : (playing && streamed ? CMTime(value: 1, timescale: 30) : .zero)
        let destination = CMTime(seconds: target, preferredTimescale: 600)
        p.seek(to: destination, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self, weak p, weak item] finished in
            Task { @MainActor in
                guard let self, let p, let item, self.player === p, p.currentItem === item,
                      self.seekRevision == revision else { return }
                self.seeking = false
                if let next = self.pendingSeek {
                    self.pendingSeek = nil
                    self.seek(to: next)
                    return
                }
                guard !self.scrubbing else { return }
                if !finished && !retry && item.status != .failed {
                    self.seek(to: target, retry: true)
                    return
                }
                if self.playing && item.status != .failed { p.play() }
            }
        }
    }

    func stop() {
        volumeObserver = nil
        player?.pause(); PlaybackAudioSession.release()
        if let o = timeObserver { player?.removeTimeObserver(o) }
        if let e = endObserver { NotificationCenter.default.removeObserver(e) }
        timeObserver = nil; endObserver = nil
        invalidateSeeks()
        #if !targetEnvironment(simulator)
        routes.isRouteDetectionEnabled = false
        #endif
        routesAvailable = false
        hasAudio = false
        presentationRatio = nil
        player = nil; playing = false; time = 0; duration = 0; id = ""; slowMo = nil; unplayable = false; pendingPlay = false
        scrubbing = false
        watchers = []
        if let o = stallObserver { NotificationCenter.default.removeObserver(o) }
        stallObserver = nil
    }

    // MARK: Video-Diagnose

    private func note(_ s: String) {
        log.append(String(format: "%6.1fs  ", Date().timeIntervalSince(started)) + s)
        if log.count > 200 { log.removeFirst() }
    }

    /// Mitschreiben, wann der Player bereit ist, wartet, spielt oder hängt.
    private func watch(_ p: AVPlayer) {
        watchers = [
            p.observe(\.currentItem?.presentationSize, options: [.initial, .new]) { [weak self] p, _ in
                Task { @MainActor in
                    guard let self, self.player === p, let size = p.currentItem?.presentationSize,
                          size.width > 0, size.height > 0 else { return }
                    self.presentationRatio = size.width / size.height
                }
            },
            p.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
                let s = p.timeControlStatus, why = p.reasonForWaitingToPlay?.rawValue ?? "-"
                MainActor.assumeIsolated {
                    self?.note(s == .playing ? "player: playing" : s == .paused ? "player: paused" : "player: waiting (\(why))")
                }
            },
            p.observe(\.currentItem?.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] p, _ in
                Task { @MainActor in
                    guard let self, self.player === p, self.stalled,
                          p.currentItem?.isPlaybackLikelyToKeepUp == true else { return }
                    self.stalled = false
                    if self.playing && !self.scrubbing && !self.seeking && p.timeControlStatus != .playing {
                        p.play()
                    }
                }
            },
            p.observe(\.currentItem?.status, options: [.new]) { [weak self] p, _ in
                let st = p.currentItem?.status, err = p.currentItem?.error?.localizedDescription
                MainActor.assumeIsolated {
                    if st == .readyToPlay { self?.note("item: ready to play") }
                    if st == .failed { self?.note("item: failed \(err ?? "")") }
                }
            },
        ]
        #if !targetEnvironment(simulator)
        routes.isRouteDetectionEnabled = true
        watchers.append(routes.observe(\.multipleRoutesDetected, options: [.initial, .new]) { [weak self] detector, _ in
            Task { @MainActor in
                guard let self, self.routes.isRouteDetectionEnabled else { return }
                self.routesAvailable = detector.multipleRoutesDetected
            }
        })
        #endif
        if let o = stallObserver { NotificationCenter.default.removeObserver(o) }
        stallObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemPlaybackStalled, object: nil, queue: .main) { [weak self, weak p] n in
            let stalled = (n.object as AnyObject?).map { ObjectIdentifier($0) }
            MainActor.assumeIsolated {
                guard let p, let item = p.currentItem, stalled == ObjectIdentifier(item) else { return }
                self?.stalled = true
                self?.note("stalled at \(String(format: "%.1f", p.currentTime().seconds)) s")
            }
        }
    }

    /// Bericht zum Einfügen ins GitHub-Issue: App/Gerät, Server, Antworten der Adressen (nur Pfade, keine Serveradresse,
    /// kein Token), Videospur und was beim Abspielen passiert ist.
    func diagnostics(_ asset: Asset) async -> String {
        let api = ImmichClient.shared
        let info = Bundle.main.infoDictionary
        var u = utsname(); uname(&u)
        let model = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        var out = ["HomeRoll \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?")), iOS \(UIDevice.current.systemVersion), \(model)"]
        struct Version: Decodable { let major: Int; let minor: Int; let patch: Int }
        if let v: Version = try? await api.request("server/version") { out.append("server: immich \(v.major).\(v.minor).\(v.patch)") }
        out.append("realtime transcoding: \(await api.serverRealtime() ? "on" : "off")")
        out.append("photo access: \(LocalCopy.accessText), local copy: \(await LocalCopy.asset(asset.id) != nil ? "found" : "not found")")
        if let d = try? await api.asset(asset.id) {
            let size = d.exifInfo?.fileSizeInByte.map { String(format: "%.1f MB", Double($0) / 1_000_000) } ?? "?"
            out.append("asset: \(d.originalMimeType ?? "?"), \(size), \((d.duration ?? 0) / 1000) s, thumbhash \(d.thumbhash == nil ? "missing" : "ok")")
        }
        out.append("")
        var probes: [(String, URL?)] = [("thumbnail", api.thumbnailURL(asset.id, .thumbnail)), ("preview", api.thumbnailURL(asset.id, .preview)),
                                        ("playback", try? api.url("assets/\(asset.id)/video/playback")), ("original", api.originalURL(asset.id))]
        if await api.serverRealtime() { probes.append(("hls main", try? api.url("assets/\(asset.id)/video/stream/main.m3u8"))) }
        for (name, url) in probes {
            guard let url else { continue }
            out.append("\(name): \(await api.probe(url))")
        }
        if let a = player?.currentItem?.asset, let t = try? await a.loadTracks(withMediaType: .video).first {
            let fmt = (try? await t.load(.formatDescriptions))?.first.map { d -> String in
                let c = CMFormatDescriptionGetMediaSubType(d).bigEndian
                return withUnsafeBytes(of: c) { String(decoding: $0, as: UTF8.self) }
            } ?? "?"
            let sz = (try? await t.load(.naturalSize)) ?? .zero, fps = (try? await t.load(.nominalFrameRate)) ?? 0
            let hdr = (try? await t.load(.mediaCharacteristics))?.contains(.containsHDRVideo) == true
            out.append("video track: \(fmt) \(Int(sz.width))x\(Int(sz.height)) \(Int(fps.rounded())) fps\(hdr ? " hdr" : "")")
        }
        out.append("playing from: \(source.isEmpty ? "-" : source)")
        out.append("")
        out += log
        // Pfade enthalten nur die Objekt-ID; trotzdem keine Serveradresse mitgeben
        return "```\n" + out.joined(separator: "\n") + "\n```"
    }
}

/// Bildfläche für den Player (ohne AVKit-Knöpfe).
struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer?
    func makeUIView(context: Context) -> PlayerLayerView { PlayerLayerView() }
    func updateUIView(_ v: PlayerLayerView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
        v.playerLayer.videoGravity = .resizeAspect
    }
    final class PlayerLayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

/// A single native glass surface, with the full row height available for touch.
struct VideoControls: View {
    static let height: CGFloat = 48
    let video: VideoState

    var body: some View {
        let silent = video.muted || !video.hasAudio
        let expanded = video.scrubbing
        let inset: CGFloat = expanded ? 20 : Self.height
        HStack(spacing: 0) {
            Button { video.toggle() } label: {
                Image(systemName: video.playing ? "pause.fill" : "play.fill")
                    .frame(width: inset, height: Self.height).contentShape(.rect)
            }
            .accessibilityLabel(video.playing ? String(localized: "Pause") : String(localized: "Wiedergabe"))
            .accessibilityValue(video.playing ? String(localized: "Wiedergabe") : String(localized: "Pause"))
            .accessibilityIdentifier("video.playback")
            .opacity(expanded ? 0 : 1).allowsHitTesting(!expanded)
            PlaybackProgress(video: video)
                .frame(maxWidth: .infinity, minHeight: Self.height)
            Button { video.muted.toggle() } label: {
                Image(systemName: silent ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .frame(width: inset, height: Self.height).contentShape(.rect)
            }
            .disabled(!video.hasAudio)
            .accessibilityLabel(silent ? String(localized: "Ton an") : String(localized: "Ton aus"))
            .accessibilityValue(silent ? String(localized: "Ton aus") : String(localized: "Ton an"))
            .accessibilityIdentifier("video.mute")
            .opacity(expanded ? 0 : 1).allowsHitTesting(!expanded)
        }
        .font(.system(size: 18, weight: .semibold))
        .buttonStyle(.plain)
        .frame(height: Self.height)
        .padding(.top, expanded ? 22 : 0)
        .overlay(alignment: .top) {
            if expanded {
                ScrubTimes(video: video)
                    .padding(.horizontal, 20).padding(.top, 14)
                    .allowsHitTesting(false)
            }
        }
        .foregroundStyle(.white)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 26)
        .disabled(video.player == nil)
    }
}

private struct ScrubTimes: View {
    let video: VideoState

    var body: some View {
        let elapsed = Int((video.time * 100).rounded())
        let remaining = max(0, Int((video.duration - video.time).rounded()))
        HStack {
            Text(verbatim: String(format: "%02d:%02d.%02d", elapsed / 6000, elapsed / 100 % 60, elapsed % 100))
            Spacer()
            if video.scrubSpeed < 1 {
                Text(verbatim: video.scrubSpeed == 0.5 ? "½×" : video.scrubSpeed == 0.25 ? "¼×" : "0.1×")
                Spacer()
            }
            Text(verbatim: String(format: "%02d:%02d", remaining / 60, remaining % 60))
        }
        .font(.system(size: 13, weight: .semibold).monospacedDigit())
    }
}

/// Keep the time dependency alive even during tracking. UIKit's isTracking
/// changes outside SwiftUI and cannot trigger an update after a drag ends.
private struct PlaybackProgress: View {
    let video: VideoState

    var body: some View {
        let duration = video.duration
        let fraction = duration > 0 ? Float(video.time / duration) : 0
        PlaybackSlider(video: video, fraction: fraction, tracking: video.scrubbing)
    }
}

/// Use UISlider for native adjustable accessibility and touch cancellation.
/// The track itself is the seek target, including taps far from the current time.
private struct PlaybackSlider: UIViewRepresentable {
    let video: VideoState
    let fraction: Float
    let tracking: Bool

    func makeUIView(context: Context) -> Track {
        let slider = Track()
        slider.video = video
        slider.accessibilityIdentifier = "video.progress"
        slider.accessibilityLabel = String(localized: "Wiedergabe")
        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = .white.withAlphaComponent(0.25)
        let thumb = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
        slider.setThumbImage(thumb, for: .normal)
        slider.setThumbImage(thumb, for: .highlighted)
        slider.addTarget(slider, action: #selector(Track.adjusted), for: .valueChanged)
        return slider
    }

    func updateUIView(_ slider: Track, context: Context) {
        slider.isEnabled = video.duration > 0 && video.player != nil
        if !tracking { slider.setValue(fraction, animated: false) }
    }

    final class Track: UISlider {
        weak var video: VideoState?
        private var input: PlaybackInput?

        override func trackRect(forBounds bounds: CGRect) -> CGRect {
            let height: CGFloat = video?.scrubbing == true ? 15 : 7
            return CGRect(x: 0, y: bounds.midY - height / 2, width: bounds.width, height: height)
        }

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            guard let video, video.player != nil, video.duration > 0 else { return false }
            input = PlaybackInput(touch: touch.location(in: nil), track: convert(bounds, to: nil),
                                  reversed: effectiveUserInterfaceLayoutDirection == .rightToLeft)
            video.beginScrub()
            move(to: touch)
            return true
        }

        override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            move(to: touch)
            return true
        }

        private func move(to touch: UITouch) {
            guard var input else { return }
            input.move(to: touch.location(in: nil))
            self.input = input
            value = Float(input.fraction)
            video?.scrub(to: Double(input.fraction), speed: input.speed)
        }

        override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
            if let touch { move(to: touch) }
            input = nil
            video?.endScrub()
        }

        override func cancelTracking(with event: UIEvent?) {
            input = nil
            video?.endScrub()
        }

        // VoiceOver changes the value without a touch sequence.
        @objc func adjusted() {
            guard !isTracking, input == nil, let video else { return }
            video.beginScrub()
            video.scrub(to: Double(value))
            video.endScrub()
        }
    }
}

/// AirPlay-Knopf (Video auf Fernseher/Lautsprecher).
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .white; v.activeTintColor = .systemBlue
        v.prioritizesVideoDevices = true
        return v
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
