import SwiftUI

/// Takes the server another phone set up, with the code that phone shows.
struct AgentJoinPage: View {
    @Environment(\.dismiss) private var dismiss
    @State private var agents = AgentCenter.shared
    @State private var code: AgentJoinCode?
    @State private var asking = false
    @State private var busy = false
    @State private var message: String?

    private var host: String { code?.base?.host ?? "" }

    var body: some View {
        List {
            Section {
                AgentPasteRow(title: "Code") { read($0) }
            } footer: {
                Text("On the phone that has the server, open AI, then Your Own Cloudflare, then Add Another Phone, and bring its code here. Both phones must use the same Drime account.")
            }
        }
        .navigationTitle("Enter a Code")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(Text("Connect to \(host)?"), isPresented: $asking, titleVisibility: .visible) {
            Button("Connect") { join() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The keys in the code are sent to this server. Only use a code from your own phone.") }
        .alert("AI Assistants", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: message ?? "") }
        .disabled(busy)
        .overlay { if busy { LoadingIndicator() } }
    }

    /// Nothing is sent before the owner has confirmed the server's name.
    private func read(_ pasted: String) {
        guard let c = AgentJoinCode.read(pasted) else {
            message = String(localized: "This is not a whole code from Fotos. Copy it again on the other phone.")
            return
        }
        code = c
        asking = true
    }

    private func join() {
        guard let code, !busy else { return }
        busy = true
        Task {
            do {
                try await agents.join(code)
                AgentCloudflare.shared.clear()   // whatever was begun the other way
                Haptics.success()
                dismiss()
            } catch {
                message = error.localizedDescription
                Haptics.error()
            }
            busy = false
        }
    }
}

/// The code for another phone: it holds the keys of the server.
struct AgentCodePage: View {
    @State private var agents = AgentCenter.shared
    @State private var code: String?
    @State private var problem: String?

    var body: some View {
        List {
            Section {
                if let code {
                    AgentCopyRow(title: "Code", value: code, secret: true, otherDevices: true)
                    ShareLink("Send to Your Other Phone", item: code)
                } else if let problem {
                    Text(verbatim: problem).foregroundStyle(.red)
                    Button("Try Again") { make() }
                } else {
                    ProgressView()
                }
            } footer: {
                Text("On your other phone, open Fotos, then AI Assistants, and choose to use the server of another phone. The code holds the keys of your server, so treat it like a password and only use it on your own phones, signed in to the same Drime account.")
            }
        }
        .navigationTitle("Add Another Phone")
        .navigationBarTitleDisplayMode(.inline)
        .task { make() }
    }

    private func make() {
        problem = nil
        Task {
            do { code = try await agents.joinCode() } catch { problem = error.localizedDescription }
        }
    }
}

/// Whose library the assistants see, once there is more than one phone.
struct AgentPhonesSection: View {
    let takeOver: () -> Void
    @State private var agents = AgentCenter.shared

    var body: some View {
        Section {
            switch agents.turn {
            case .mine, .claim:
                if agents.shared { LabeledContent("Library", value: String(localized: "This iPhone")) }
            case .another(let name):
                LabeledContent("Library", value: name ?? String(localized: "None"))
                Button("Use This iPhone’s Library", action: takeOver)
            case .outdated:
                Text("Your other phone has a newer version of Fotos. Update this app to change anything here.")
            }
            NavigationLink("Add Another Phone") { AgentCodePage() }
                .accessibilityIdentifier("agents.code")
        } header: { Text("Your Phones") } footer: { footer }
    }

    private var footer: Text {
        switch agents.turn {
        case .mine, .claim:
            agents.shared ? Text("Assistants see this iPhone’s library, and your choices under What They May Do count.")
                          : Text("Your other phone can use the same server. Assistants then see the library of one of them.")
        case .another: Text("Assistants see one phone’s library at a time, with that phone’s choices under What They May Do. Changes they make are applied there.")
        case .outdated: Text(verbatim: "")
        }
    }
}
