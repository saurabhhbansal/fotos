import SwiftUI
import UIKit
import Vision
import CoreImage

/// The owner's own key for an AI service. The key lies in the Keychain of this iPhone only.
@MainActor @Observable
final class AIEditor {
    static let shared = AIEditor()
    var service: AIService { didSet { UserDefaults.standard.set(service.rawValue, forKey: "ai.service"); look() } }
    var quality: AIQuality { didSet { UserDefaults.standard.set(quality.rawValue, forKey: "ai.quality") } }
    private(set) var hasKey = false

    #if DEBUG
    /// Tests: answers come from this iPhone (`AIClient`), nothing is sent.
    nonisolated static let sample = ProcessInfo.processInfo.environment["HR_TEST_AI"] == "sample"
    #endif

    private init() {
        service = UserDefaults.standard.string(forKey: "ai.service").flatMap(AIService.init) ?? .google
        quality = UserDefaults.standard.string(forKey: "ai.quality").flatMap(AIQuality.init) ?? .fast
        look()
    }
    private static func name(_ s: AIService) -> String { "ai.key." + s.rawValue }
    private func look() { hasKey = key != nil }

    var key: String? {
        #if DEBUG
        if Self.sample { return "sample-key-for-tests" }
        #endif
        return Keychain.get(Self.name(service))
    }
    /// true = kept
    func set(_ key: String?) -> Bool {
        Keychain.set(key, for: Self.name(service))
        look()
        return hasKey == (key != nil)
    }
}

/// Talks to the AI service only: no cache, no cookies, and a redirect is not followed – the key would go along.
enum AIClient {
    private final class Stay: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
    }
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil; c.httpCookieStorage = nil; c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 300; c.timeoutIntervalForResource = 600      // a fine picture takes minutes
        return URLSession(configuration: c, delegate: Stay(), delegateQueue: nil)
    }()

    static func send(_ call: AICall) async throws -> (status: Int, data: Data) {
        #if DEBUG
        if AIEditor.sample { return try await sample(call) }
        #endif
        guard let host = call.url.host, call.url.scheme == "https", AIService.allCases.contains(where: { $0.host == host }) else { throw URLError(.badURL) }
        var r = URLRequest(url: call.url)
        r.httpMethod = call.method; r.httpBody = call.body
        for (k, v) in call.headers { r.setValue(v, forHTTPHeaderField: k) }
        let (d, answer) = try await session.data(for: r)
        return ((answer as? HTTPURLResponse)?.statusCode ?? 0, d)
    }

    #if DEBUG
    /// The photo that would have been sent comes back with its colours turned round.
    private static func sample(_ call: AICall) async throws -> (status: Int, data: Data) {
        try await Task.sleep(for: .seconds(2))
        guard let b = call.body, let o = try JSONSerialization.jsonObject(with: b) as? [String: Any],
              let parts = (o["contents"] as? [[String: Any]])?.first?["parts"] as? [[String: Any]],
              let s = (parts.compactMap { $0["inline_data"] as? [String: Any] }.first)?["data"] as? String, let d = Data(base64Encoded: s),
              let img = CIImage(data: d)?.applyingFilter("CIColorInvert"),
              let jpeg = CIContext().jpegRepresentation(of: img, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { return (500, Data()) }
        let answer: [String: Any] = ["candidates": [["content": ["parts": [["inlineData": ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]]]], "finishReason": "STOP"]]]
        return (200, try JSONSerialization.data(withJSONObject: answer))
    }
    #endif
}

/// The thing under the finger, as an outline. Only on `VisionWork`'s queue.
enum ThingOutline {
    /// p: 0…1, y runs down. nil = nothing stands out there, or it is most of the photo.
    static func at(_ p: CGPoint, in image: CGImage) -> CleanStroke? {
        let h = VNImageRequestHandler(cgImage: image), cut = VNGenerateForegroundInstanceMaskRequest()
        guard (try? h.perform([cut])) != nil, let o = cut.results?.first else { return nil }
        for i in o.allInstances {
            guard let mask = try? o.generateMask(forInstances: [i]), let plane = SpatialPlane(buffer: mask) else { continue }
            let x = min(plane.w - 1, max(0, Int(p.x * CGFloat(plane.w)))), y = min(plane.h - 1, max(0, Int(p.y * CGFloat(plane.h))))
            guard plane.v[y * plane.w + x] > 0.5 else { continue }
            guard Double(plane.v.count(where: { $0 > 0.5 })) < 0.6 * Double(plane.v.count) else { return nil }
            let find = VNDetectContoursRequest()
            find.detectsDarkOnLight = false; find.contrastAdjustment = 1; find.maximumImageDimension = 512
            guard (try? VNImageRequestHandler(cvPixelBuffer: mask).perform([find])) != nil, let all = find.results?.first else { return nil }
            // y runs up in Vision
            let q = CGPoint(x: p.x, y: 1 - p.y)
            let around = all.topLevelContours.filter { $0.normalizedPath.contains(q) }.max { $0.pointCount < $1.pointCount }
            guard let c = around, let line = try? c.polygonApproximation(epsilon: 0.002), line.pointCount > 2 else { return nil }
            return CleanStroke(points: line.normalizedPoints.map { CGPoint(x: CGFloat($0.x), y: 1 - CGFloat($0.y)) }, width: 0.012, filled: true)
        }
        return nil
    }
}

// MARK: - Clean Up in the editor

/// Photos' Clean Up with the owner's own AI service: mark something and it is gone, or say what should change.
struct CleanUpPane: View {
    let session: EditSession
    @State private var ai = AIEditor.shared
    @State private var text = ""
    @State private var settings = false
    @State private var failure: AIFailure?
    @State private var work: Task<Void, Never>?
    @FocusState private var typing: Bool

    private var wish: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 12) {
            if session.cleaning {
                Text(wish.isEmpty ? "Cleaning Up…" : "Editing…").font(.system(size: 15, weight: .medium))
                HStack(spacing: 14) {
                    LoadingIndicator(diameter: 24).tint(.primary)
                    Button("Cancel") { work?.cancel() }.buttonStyle(.glass).accessibilityIdentifier("editor.clean.cancel")
                }
                .frame(minHeight: 48)
                note("This can take a minute.")
            } else if ai.hasKey {
                Text("Tap, brush, or circle what you want to remove.").font(.system(size: 15, weight: .medium)).multilineTextAlignment(.center)
                HStack(spacing: 10) {
                    TextField(session.marks.isEmpty ? "Or describe a change" : "Or say what should be there", text: $text, axis: .vertical)
                        .lineLimit(1...3).focused($typing).submitLabel(.done)
                        .onChange(of: text) { _, t in if t.contains("\n") { text = t.replacingOccurrences(of: "\n", with: " "); typing = false } }
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24))
                        .accessibilityIdentifier("editor.clean.text")
                    let ready = !session.marks.isEmpty || !wish.isEmpty
                    Button { start() } label: {
                        Text(wish.isEmpty ? "Remove" : "Apply").font(.system(size: 16, weight: .semibold)).foregroundStyle(ready ? Color.black : .secondary)
                            .padding(.horizontal, 18).frame(minHeight: 48).contentShape(.capsule)
                    }
                    .buttonStyle(.plain).glassEffect(.regular.tint(ready ? .yellow : nil).interactive(ready), in: .capsule)
                    .disabled(!ready).accessibilityIdentifier("editor.clean.go")
                }
                note(session.asset.isLivePhoto && !session.marks.isEmpty ? "The Live Photo is saved as a still photo."
                     : session.marks.isEmpty && !wish.isEmpty ? "The whole photo is sent to \(ai.service.company)." : "The part you mark and what is around it are sent to \(ai.service.company).")
            } else {
                Text("Remove things from your photos, or describe a change.").font(.system(size: 15, weight: .medium)).multilineTextAlignment(.center)
                Button("Set Up AI Editing") { settings = true }.buttonStyle(.glass).controlSize(.large).accessibilityIdentifier("editor.clean.setup")
                note("Works with your own key from Google or OpenAI.")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(minHeight: 150)
        .onDisappear { work?.cancel() }
        .sheet(isPresented: $settings) {
            NavigationStack {
                AIEditingPage().toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { settings = false } } }
            }
        }
        .alert("AI Editing", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            if failure?.kind == .key || failure?.kind == .refused { Button("Open Settings") { settings = true } }
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: failure?.text ?? "") }
    }

    private func note(_ s: String) -> some View {
        Text(s).font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
    }

    private func start() {
        typing = false
        Haptics.light()
        let wish = wish
        work = Task {
            do { try await session.clean(wish); text = ""; Haptics.success() }
            catch {
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return }
                Haptics.error()
                failure = error as? AIFailure ?? AIFailure(kind: .other, text: error.localizedDescription)
            }
        }
    }
}

// MARK: - Settings

struct AIEditingRow: View {
    @State private var ai = AIEditor.shared
    var body: some View {
        NavigationLink { AIEditingPage() } label: { LabeledContent("AI Editing") { if ai.hasKey { Text(ai.service.title) } } }
            .accessibilityIdentifier("account.ai")
    }
}

/// Which AI service edits photos, and the owner's key for it.
struct AIEditingPage: View {
    @State private var ai = AIEditor.shared
    @State private var typed = ""
    @State private var busy = false
    @State private var message: String?
    @State private var removing = false

    var body: some View {
        List {
            Section {
                Picker("Service", selection: $ai.service) { ForEach(AIService.allCases) { Text($0.title).tag($0) } }
                Picker("Quality", selection: $ai.quality) { ForEach(AIQuality.allCases) { Text($0.title).tag($0) } }
            } footer: {
                Text("Clean Up in the editor removes things from your photos and makes changes you describe. \(ai.service.company) bills every edit to your own account there; the finest detail costs more.")
            }
            Section {
                if ai.hasKey {
                    LabeledContent("API Key") { Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    Button("Remove Key", role: .destructive) { removing = true }.accessibilityIdentifier("ai.remove")
                } else {
                    SecureField("API Key", text: $typed)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.done).onSubmit(save)
                        .accessibilityIdentifier("ai.key")
                    Button { save() } label: { HStack { Text("Save Key"); if busy { Spacer(); LoadingIndicator(diameter: 20) } } }
                        .disabled(busy || AIService.clean(typed) == nil).accessibilityIdentifier("ai.save")
                    Link("Get a Key from \(ai.service.company)", destination: ai.service.keyPage)
                }
            } footer: {
                Text("The key stays in the Keychain of this iPhone and is sent only to \(ai.service.company).\n\nFor every edit you start, \(ai.service.company) gets your words and the part of the photo around what you mark, or the whole photo if you mark nothing. Place, date and file name are not sent. The terms and privacy policy of \(ai.service.company) apply.")
            }
        }
        .navigationTitle("AI Editing")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: ai.service) { typed = "" }
        .disabled(busy)
        .confirmationDialog("Remove the key from this iPhone?", isPresented: $removing, titleVisibility: .visible) {
            Button("Remove Key", role: .destructive) { _ = ai.set(nil) }
        } message: { Text("Photos you have already edited stay as they are.") }
        .alert("AI Editing", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: message ?? "") }
    }

    /// A key the service refuses is not kept. Whether it may edit pictures shows only with the first edit.
    private func save() {
        guard !busy, let key = AIService.clean(typed) else { return }
        busy = true
        Task {
            defer { busy = false }
            let service = ai.service
            var note: String?
            do {
                let r = try await AIClient.send(AIEdit.test(service, quality: ai.quality, key: key))
                if let f = AIEdit.failure(service, status: r.status, r.data) {
                    if f.kind == .key { message = f.text; Haptics.error(); return }
                    note = "The key is saved, but \(service.company) didn’t confirm that it may edit pictures. " + f.text
                }
            } catch { note = "The key is saved. It couldn’t be checked right now: \(error.localizedDescription)" }
            guard ai.set(key) else { message = "The key couldn’t be saved in the Keychain."; return }
            typed = ""; message = note
            Haptics.success()
        }
    }
}
