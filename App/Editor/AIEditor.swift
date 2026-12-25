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
    /// … or: no key yet, and any key typed is fine (kept for this run only)
    nonisolated static let anyKey = ProcessInfo.processInfo.environment["HR_TEST_AI"] == "key"
    private var typedKey: String?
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
        if Self.anyKey { return typedKey }
        #endif
        return Keychain.get(Self.name(service))
    }
    /// true = kept
    func set(_ key: String?) -> Bool {
        #if DEBUG
        if Self.anyKey { typedKey = key; look(); return true }
        #endif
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
        if AIEditor.anyKey { try await Task.sleep(for: .seconds(1)); return (200, Data()) }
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

/// The thing under the finger, as an outline. `at` only on `VisionWork`'s queue.
enum ThingOutline {
    /// iOS 27 cuts out exactly what is tapped, also something small in the background. Its model may have to be loaded from
    /// Apple first; until then, and before iOS 27, only things that stand out are found.
    static func best(_ p: CGPoint, in image: CGImage) async -> CleanStroke? {
        #if canImport(MediaIntelligence)
        if #available(iOS 27, *), let o = await tapped(p, in: image) { return o }
        #endif
        return await VisionWork.run(.userInitiated) { at(p, in: image) }
    }

    #if canImport(MediaIntelligence)
    @available(iOS 27, *)
    private static func tapped(_ p: CGPoint, in image: CGImage) async -> CleanStroke? {
        // y runs up in Vision
        let cut = GenerateIterativeSegmentationRequest(seedPoint: NormalizedPoint(x: p.x, y: 1 - p.y), nil)
        guard case .ready = await cut.assetStatus else {
            Task.detached(priority: .utility) {
                do { try await cut.downloadAssets() } catch { Log.note("tap to select: \(error.localizedDescription)") }
            }
            return nil
        }
        cut.qualityLevel = .accurate
        guard let found = try? await cut.perform(on: image, orientation: nil), let mask = try? found.cgImage else { return nil }
        return await VisionWork.run(.userInitiated) { outline(VNImageRequestHandler(cgImage: mask), around: p) }
    }
    #endif

    /// The white area around p in a mask
    private static func outline(_ mask: VNImageRequestHandler, around p: CGPoint) -> CleanStroke? {
        let find = VNDetectContoursRequest()
        find.detectsDarkOnLight = false; find.contrastAdjustment = 1; find.maximumImageDimension = 512
        guard (try? mask.perform([find])) != nil, let all = find.results?.first else { return nil }
        let q = CGPoint(x: p.x, y: 1 - p.y)
        let around = all.topLevelContours.filter { $0.normalizedPath.contains(q) }.max { $0.pointCount < $1.pointCount }
        guard let c = around, let line = try? c.polygonApproximation(epsilon: 0.002), line.pointCount > 2 else { return nil }
        let points = line.normalizedPoints.map { CGPoint(x: CGFloat($0.x), y: 1 - CGFloat($0.y)) }
        guard area(points) < 0.6 else { return nil }
        return CleanStroke(points: points, width: 0.012, filled: true)
    }
    private static func area(_ p: [CGPoint]) -> CGFloat {
        abs(zip(p, p.dropFirst() + p.prefix(1)).reduce(0) { $0 + $1.0.x * $1.1.y - $1.1.x * $1.0.y }) / 2
    }

    /// p: 0…1, y runs down. nil = nothing stands out there, or it is most of the photo.
    static func at(_ p: CGPoint, in image: CGImage) -> CleanStroke? {
        let h = VNImageRequestHandler(cgImage: image), cut = VNGenerateForegroundInstanceMaskRequest()
        guard (try? h.perform([cut])) != nil, let o = cut.results?.first else { return nil }
        for i in o.allInstances {
            guard let mask = try? o.generateMask(forInstances: [i]), let plane = SpatialPlane(buffer: mask) else { continue }
            let x = min(plane.w - 1, max(0, Int(p.x * CGFloat(plane.w)))), y = min(plane.h - 1, max(0, Int(p.y * CGFloat(plane.h))))
            guard plane.v[y * plane.w + x] > 0.5 else { continue }
            guard Double(plane.v.count(where: { $0 > 0.5 })) < 0.6 * Double(plane.v.count) else { return nil }
            return outline(VNImageRequestHandler(cvPixelBuffer: mask), around: p)
        }
        return nil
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

/// Which AI service edits photos, and the owner's key for it: two rows, always. The key's row changes only inside, and only
/// once the keyboard is gone: a row that disappears together with its text field leaves the keyboard's space empty.
struct AIEditingPage: View {
    @State private var ai = AIEditor.shared
    @State private var typed = ""
    @State private var busy = false
    @State private var message: String?
    @State private var removing = false
    @FocusState private var typing: Bool

    var body: some View {
        List {
            Section {
                Picker("Service", selection: $ai.service) { ForEach(AIService.allCases) { Text($0.title).tag($0) } }
                    .disabled(busy)
                key
            } footer: {
                Text("\(ai.service.company) gets the part of the photo you mark, or all of it if you mark nothing, and bills your account there. The key stays on this iPhone.")
            }
        }
        .navigationTitle("AI Editing")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: ai.service) { typed = "" }
        .confirmationDialog("Remove the key from this iPhone?", isPresented: $removing, titleVisibility: .visible) {
            Button("Remove Key", role: .destructive) { _ = ai.set(nil) }
        } message: { Text("Photos you have already edited stay as they are.") }
        .alert("AI Editing", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: message ?? "") }
    }

    private var key: some View {
        HStack(spacing: 12) {
            if ai.hasKey {
                Text("API Key")
                Spacer()
                Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Button("Remove", role: .destructive) { removing = true }.accessibilityIdentifier("ai.remove")
            } else {
                SecureField("API Key", text: $typed)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.done).onSubmit(save)
                    .focused($typing).disabled(busy)
                    .accessibilityIdentifier("ai.key")
                if busy { LoadingIndicator(diameter: 20) }
                else if AIService.clean(typed) != nil { Button("Save") { save() }.bold().accessibilityIdentifier("ai.save") }
                else { Link("Get a Key", destination: ai.service.keyPage) }
            }
        }
        .buttonStyle(.borderless)
    }

    /// A key the service refuses is not kept. Whether it may edit pictures shows only with the first edit.
    private func save() {
        guard !busy, let key = AIService.clean(typed) else { return }
        busy = true; typing = false
        Task {
            defer { busy = false }
            let service = ai.service
            try? await Task.sleep(for: .milliseconds(400))      // the keyboard is on its way out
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
