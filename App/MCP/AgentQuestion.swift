import SwiftUI

/// What the owner is asked before assistants may read the library, and before they get people, places or the files themselves.
enum AgentQuestion: String, Identifiable {
    case library, people, locations, originals
    var id: String { rawValue }

    private var icon: String {
        switch self { case .library: "sparkles"; case .people: "person.2"; case .locations: "mappin.and.ellipse"; case .originals: "arrow.down.circle" }
    }
    private var title: String {
        switch self {
        case .library: "Let AI Assistants Read Your Library?"
        case .people: "Share People with AI Assistants?"
        case .locations: "Share Places with AI Assistants?"
        case .originals: "Share Original Files with AI Assistants?"
        }
    }
    private var points: [InfoTopic.Point] {
        let company = InfoTopic.Point("building.2", "What an assistant reads goes to the company that runs it, for example Anthropic for Claude or OpenAI for ChatGPT. You choose the assistant; its company’s terms apply.")
        return switch self {
        case .library: [
            .init("list.bullet.rectangle", "Assistants you connect can read the list of your photos: file names, dates, labels, captions, text found in pictures and album names. They can also look at the pictures."),
            company,
            .init("eye.slash", "Hidden and recently deleted photos and shared albums are never visible to them."),
            .init("switch.2", "People, places, original files and changes stay off until you turn them on.")]
        case .people: [
            .init("person.2", "Assistants see who is in which photo, with the names and birthdays you gave, and numbers that say how alike the faces in a group are."),
            company]
        case .locations: [.init("mappin.and.ellipse", "Assistants see where each photo was taken."), company]
        case .originals: [
            .init("arrow.down.circle", "Assistants can download the files as they are, with everything in them: the camera, the date, and the place if the camera saved it."),
            .init("timer", "A download link works for 15 minutes, for anyone who has it."),
            company]
        }
    }

    @MainActor func page(_ answer: @escaping (Bool) -> Void) -> some View {
        ConsentPage(icon: icon, title: title, points: points, id: "agents.ask", answer: answer) {
            Text(self == .library ? "You can take this back at any time: turn the connection off." : "You can turn this off at any time under What They May Do.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

extension View {
    /// Shows the question; `yes` runs after an Allow.
    func agentQuestion(_ q: Binding<AgentQuestion?>, yes: @escaping @MainActor (AgentQuestion) -> Void) -> some View {
        sheet(item: q) { asked in asked.page { ok in q.wrappedValue = nil; if ok { yes(asked) } } }
    }
}
