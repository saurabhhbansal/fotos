import SwiftUI

/// A photo goes to an AI service only after the owner allowed that for this one: for Google, for OpenAI, for OpenRouter with each
/// company behind a model, for each address of a server of their own. Asked before the first edit, taken back under AI Editing.
enum AIConsent {
    private static let key = "ai.allowed"

    /// What was allowed belongs to this: another company or another address is another question.
    static func id(_ service: AIService, _ own: AIOwn?) -> String {
        switch service {
        case .google, .openAI: service.rawValue
        case .openRouter: "openRouter|" + (own.map { String($0.model.id.split(separator: "/").first ?? "") } ?? "")
        case .custom: "custom|" + (own?.base?.absoluteString ?? "")
        }
    }
    static var all: Set<String> { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
    static func given(_ service: AIService, _ own: AIOwn?) -> Bool { all.contains(id(service, own)) }
    static func set(_ on: Bool, _ id: String) {
        var a = all
        if on { a.insert(id) } else { a.remove(id) }
        UserDefaults.standard.set(a.sorted(), forKey: key)
    }

    /// The company that runs a model of OpenRouter: "Google" for "Google: Nano Banana 3", else the first part of "google/…"
    static func maker(_ m: AIModel) -> String {
        if let n = m.name, let r = n.range(of: ": ") { return String(n[..<r.lowerBound]) }
        return m.id.split(separator: "/").first.map(String.init) ?? m.id
    }
    /// Where the service says what it does with pictures
    static func terms(_ service: AIService) -> (title: String, url: URL)? {
        switch service {
        case .google: URL(string: "https://ai.google.dev/gemini-api/terms").map { ("Google’s Terms for the Gemini API", $0) }
        case .openAI: URL(string: "https://openai.com/policies/").map { ("OpenAI’s Policies", $0) }
        case .openRouter: URL(string: "https://openrouter.ai/privacy").map { ("OpenRouter’s Privacy Policy", $0) }
        case .custom: nil
        }
    }
}

/// "Send photos to Google?"
struct AIConsentPage: View {
    /// true: allowed. Called once the answer is kept.
    let answered: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var ai = AIEditor.shared

    var body: some View {
        ConsentPage(icon: "wand.and.sparkles", title: "Send Photos to \(ai.receiver)?", points: points, id: "ai.ask") { yes in
            if yes { ai.allowed = true }
            answered(yes)
            dismiss()
        } extra: {
            Section {
                if let t = AIConsent.terms(ai.service) {
                    Link(destination: t.url) { Label(t.title, systemImage: "arrow.up.right.square") }.accessibilityIdentifier("ai.ask.terms")
                }
            } footer: { Text("You can take this back at any time under AI Editing.") }
        }
    }

    private var points: [InfoTopic.Point] {
        var p = [InfoTopic.Point("photo", "For each edit you start with it, \(ai.who) gets the part of the photo around what you mark, or the whole photo if you mark nothing or extend it, and the words you type."),
                 .init("mappin.slash", "The picture is made anew for this. The place, the date and the file name are not in it.")]
        switch ai.service {
        case .openRouter: p.append(.init("building.2", "OpenRouter passes it on to \(AIConsent.maker(ai.routed)), the company behind \(ai.routed.title)."))
        case .custom: p.append(.init("server.rack", "It goes to \(ai.address?.absoluteString ?? "your server"). Whoever runs this server can see and keep it."
                                     + (ai.address?.scheme == "https" ? "" : " The connection is not encrypted.")))
        case .google, .openAI: p.append(.init("building.2", "What \(ai.service.company) does with pictures is set out in its terms. Free and paid use can differ."))
        }
        p.append(.init("hand.raised", "Nothing is sent by itself, only when you start an edit."))
        return p
    }
}
