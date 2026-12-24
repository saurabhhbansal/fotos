import SwiftUI
import AVFoundation
import Speech

/// Captions for a video, written on this iPhone from what is said in it (iOS' own speech model, no server).
/// Kept in memory only: a video that comes up again has them at once.
@MainActor @Observable
final class VideoCaptions {
    struct Line: Equatable { let start: Double, end: Double, text: String }
    private(set) var on = false
    /// nil = the iPhone's own language
    private(set) var language: String? = UserDefaults.standard.string(forKey: "captions.language")
    private(set) var languages: [Locale] = []
    private var id = ""
    private var lines: [String: [Line]] = [:]
    /// "Preparing Captions…" or why there are none
    private var message: String?
    @ObservationIgnored private var work: Task<Void, Never>?

    private var key: String { id + "|" + (language ?? "") }

    func toggle(_ id: String) {
        on.toggle(); self.id = id
        Haptics.light()
        work?.cancel(); message = nil
        if on { start() }
    }
    func choose(_ language: String?, for id: String) {
        guard language != self.language || !on else { return }
        self.language = language
        UserDefaults.standard.set(language, forKey: "captions.language")
        self.id = id; on = true
        start()
    }
    /// Another video is on the screen
    func follow(_ id: String) {
        guard id != self.id else { return }
        work?.cancel(); message = nil; self.id = id
        if on { start() }
    }

    /// t: seconds of the video itself
    func text(at t: Double, of id: String) -> String? {
        guard on, id == self.id else { return nil }
        if let l = lines[key]?.last(where: { $0.start <= t }), t < l.end { return l.text }
        return message
    }

    func loadLanguages() async {
        guard languages.isEmpty else { return }
        languages = await SpeechTranscriber.supportedLocales.sorted { Self.name($0) < Self.name($1) }
    }
    static func name(_ l: Locale) -> String { Locale(identifier: "en").localizedString(forIdentifier: l.identifier) ?? l.identifier }

    // MARK: Listening

    private enum Trouble: Error { case device, language, noSound }

    private func start() {
        work?.cancel()
        guard lines[key] == nil else { return }
        message = "Preparing Captions…"
        let key = key, id = id, language = language
        work = Task {
            do {
                var all: [Line] = []
                try await Self.listen(id, language) { new in
                    guard !Task.isCancelled, self.key == key else { return }
                    all += new; self.lines[key] = all
                    if !all.isEmpty { self.message = nil }
                }
                guard !Task.isCancelled, self.key == key else { return }
                lines[key] = all
                message = all.isEmpty ? "No speech was found in this video." : nil
            } catch {
                guard !Task.isCancelled, self.key == key else { return }
                lines[key] = nil
                switch error {
                case Trouble.device: message = "Captions aren’t available on this device."
                case Trouble.language: message = "Captions aren’t available in this language. Hold the captions button to choose another."
                case Trouble.noSound: message = "This video has no sound."
                default: message = "Captions couldn’t be made. Try again later."
                }
                Log.note("captions: \(error)")
            }
            guard message != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, self.key == key else { return }
            message = nil
            if lines[key] == nil { on = false }
        }
    }

    private static func listen(_ id: String, _ language: String?, found: @escaping @MainActor ([Line]) -> Void) async throws {
        guard SpeechTranscriber.isAvailable else { throw Trouble.device }
        let wish = Locale(identifier: language ?? Locale.preferredLanguages.first ?? "en-US")
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wish) else { throw Trouble.language }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        // the language's model comes from Apple the first time
        if let need = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) { try await need.downloadAndInstall() }
        try Task.checkCancellation()
        let sound = try await soundFile(id)
        defer { try? FileManager.default.removeItem(at: sound) }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let reader = Task {
            for try await r in transcriber.results where r.isFinal {
                let words = r.text.runs.map { run in
                    (text: String(r.text[run.range].characters), start: (run.audioTimeRange ?? r.range).start.seconds, end: (run.audioTimeRange ?? r.range).end.seconds)
                }
                await found(split(words))
            }
        }
        try await withTaskCancellationHandler {
            do {
                if let last = try await analyzer.analyzeSequence(from: try AVAudioFile(forReading: sound)) {
                    try await analyzer.finalizeAndFinish(through: last)
                } else { await analyzer.cancelAndFinishNow() }
                try await reader.value
            } catch { reader.cancel(); await analyzer.cancelAndFinishNow(); throw error }
        } onCancel: { Task { await analyzer.cancelAndFinishNow() } }
    }

    /// Only the sound, as a small file. A video that lies only in Drime is loaded for it.
    private static func soundFile(_ id: String) async throws -> URL {
        var video: AVURLAsset?
        var loaded: URL?
        defer { if let loaded { try? FileManager.default.removeItem(at: loaded) } }
        if LocalCopy.allowed, let local = await LocalCopy.video(id), local.url.isFileURL { video = local }
        if video == nil {
            let f = try await MediaSource.shared.namedOriginal(id, edited: true)
            if f.temporary { loaded = f.url }
            video = AVURLAsset(url: f.url)
        }
        guard let video else { throw Trouble.noSound }
        let comp = AVMutableComposition()
        // newer iPhones add a second, switched off track with spatial sound
        for t in try await video.loadTracks(withMediaType: .audio) where (try? await t.load(.isPlayable)) != false {
            let range = try await t.load(.timeRange)
            try comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)?.insertTimeRange(range, of: t, at: range.start)
            break
        }
        guard !comp.tracks.isEmpty, let ex = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetAppleM4A) else { throw Trouble.noSound }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("captions-\(UUID().uuidString).m4a")
        try await ex.export(to: out, as: .m4a)
        return out
    }

    /// Two short lines at a time; a pause or the end of a sentence starts a new one.
    nonisolated static func split(_ words: [(text: String, start: Double, end: Double)]) -> [Line] {
        var out: [Line] = [], text = "", start = 0.0, end = 0.0
        func close() {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { out.append(Line(start: start, end: max(end + 0.4, start + 1), text: t)) }
            text = ""
        }
        for w in words where !w.text.isEmpty {
            if !text.isEmpty, w.start - end > 1.2 || text.count + w.text.count > 70 { close() }
            if text.isEmpty { start = w.start }
            text += w.text; end = w.end
            if text.count > 25, let c = text.trimmingCharacters(in: .whitespaces).last, ".?!。？！।".contains(c) { close() }
        }
        close()
        return out
    }
}

/// Tap: on or off. Hold: the language.
struct CaptionsButton: View {
    let video: VideoState
    let captions: VideoCaptions
    let width: CGFloat

    var body: some View {
        Menu {
            Picker("Language", selection: Binding(get: { captions.language ?? "" }, set: { captions.choose($0.isEmpty ? nil : $0, for: video.id) })) {
                Text("iPhone Language").tag("")
                ForEach(captions.languages, id: \.identifier) { Text(verbatim: VideoCaptions.name($0)).tag($0.identifier) }
            }
        } label: {
            Image(systemName: captions.on ? "captions.bubble.fill" : "captions.bubble")
                .frame(width: width, height: VideoControls.height).contentShape(.rect)
        } primaryAction: { captions.toggle(video.id) }
        .accessibilityLabel("Captions").accessibilityValue(captions.on ? "On" : "Off").accessibilityIdentifier("video.captions")
        .task { await captions.loadLanguages() }
    }
}
