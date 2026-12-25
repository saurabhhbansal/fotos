import SwiftUI
import UIKit
import CoreImage

/// The owner's own key for an AI service. The key lies in the Keychain of this iPhone only.
@MainActor @Observable
final class AIEditor {
    static let shared = AIEditor()
    var service: AIService { didSet { UserDefaults.standard.set(service.rawValue, forKey: "ai.service"); look() } }
    var quality: AIQuality { didSet { UserDefaults.standard.set(quality.rawValue, forKey: "ai.quality") } }
    private(set) var hasKey = false
    /// Who cleans up: the model on this iPhone, or the service. Not chosen yet: the iPhone, unless there is a key.
    var here: Bool {
        get { CleanModel.shared != nil && (!hasKey || (chosenHere ?? false)) }
        set { chosenHere = newValue; UserDefaults.standard.set(newValue, forKey: "ai.here") }
    }
    private var chosenHere = UserDefaults.standard.object(forKey: "ai.here") as? Bool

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

    /// Asks until there is a picture: again when the service is overloaded, then the next model.
    static func picture(_ service: AIService, _ job: AIJob) async throws -> Data {
        var first: AIFailure?
        for (i, model) in job.models.enumerated() {
            var tried = 0
            asking: while true {
                try Task.checkCancellation()
                let answer = try await send(try job.call(model))
                guard let f = AIEdit.failure(service, status: answer.status, answer.data) else {
                    return try AIEdit.picture(service, status: answer.status, answer.data)
                }
                tried += 1
                Log.note("ai edit: \(model) said \(answer.status)")
                if first == nil || first?.kind == .busy { first = f }
                switch AIEdit.step(status: answer.status, kind: f.kind, tried: tried, more: i + 1 < job.models.count) {
                case .again(let s): try await Task.sleep(for: .seconds(s * Double.random(in: 0.8...1.4)))
                case .other: break asking
                case .stop: throw first ?? f
                }
            }
        }
        throw first ?? AIFailure(kind: .other, text: "\(service.company) sent no picture back. Try again.")
    }

    #if DEBUG
    /// The photo that would have been sent comes back with its colours turned round.
    private static func sample(_ call: AICall) async throws -> (status: Int, data: Data) {
        try await Task.sleep(for: .seconds(2))
        guard let b = call.body, let o = try JSONSerialization.jsonObject(with: b) as? [String: Any],
              let parts = (o["contents"] as? [[String: Any]])?.first?["parts"] as? [[String: Any]],
              let s = (parts.compactMap { ($0["inlineData"] ?? $0["inline_data"]) as? [String: Any] }.first)?["data"] as? String, let d = Data(base64Encoded: s),
              let img = CIImage(data: d)?.applyingFilter("CIColorInvert"),
              let jpeg = CIContext().jpegRepresentation(of: img, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { return (500, Data()) }
        let answer: [String: Any] = ["candidates": [["content": ["parts": [["inlineData": ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]]]], "finishReason": "STOP"]]]
        return (200, try JSONSerialization.data(withJSONObject: answer))
    }
    #endif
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
