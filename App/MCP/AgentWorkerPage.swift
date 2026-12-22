import SwiftUI

/// Way B: a Worker in the user's own Cloudflare account. It answers while the iPhone is off, from a list the app keeps
/// in the user's Drime.
struct AgentWorkerPage: View {
    @State private var agents = AgentCenter.shared
    @State private var maker = AgentCloudflare.shared
    @State private var busy = false
    @State private var message: String?
    @State private var updateFound = false
    @State private var question: Question?
    @State private var lastUsed: Date?

    private enum Question { case disconnect, rotate }

    var body: some View {
        List {
            if agents.link != nil { connection } else { AgentServerSetup() }
        }
        .navigationTitle("Your Own Cloudflare")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: agents.link) {
            guard let l = agents.link else { return maker.resume() }   // a setup that was interrupted goes on
            lastUsed = await agents.lastUsed()
            updateFound = await maker.differs(l)
        }
        .onChange(of: maker.finished) { updateFound = false }
        .confirmationDialog(questionTitle, isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }),
                            titleVisibility: .visible, presenting: question) { answers($0) } message: { questionText($0) }
        .alert("AI Assistants", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: message ?? "") }
        .disabled(busy)
        .overlay { if busy { LoadingIndicator() } }
    }

    // MARK: Connected

    @ViewBuilder private var connection: some View {
        if let l = agents.link, let k = agents.keys {
            if let s = maker.said { Section { Text(verbatim: s) } }
            Section {
                LabeledContent("Server", value: l.host)
                LabeledContent("Last Updated", value: agents.lastExport?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "Not yet"))
                if let d = lastUsed { LabeledContent("Last Used", value: d.formatted(date: .abbreviated, time: .shortened)) }
                if let e = agents.syncError { Text(verbatim: e).foregroundStyle(.red) }
            }
            Section {
                AgentCopyRow(title: "Address", value: k.url)
                AgentCopyRow(title: "Access Key", value: k.access, secret: true)
            } header: { Text("For Your Assistant") } footer: {
                Text("On claude.ai, add a custom connector with this address, choose API key as the sign-in and enter the key. It is then in the Claude app too. Other apps send the key as “Authorization: Bearer”.")
            }
            Section {
                AgentCopyRow(title: "Address with Key", value: k.addressWithKey, secret: true)
            } header: { Text("If an App Only Takes an Address") } footer: {
                Text("Treat this address like a password: whoever has it can read your library.")
            }
            Section {
                Button("New Key") { question = .rotate }
            } footer: { Text("If the address or key got into the wrong hands. The old one stops at once.") }
            pictures
            if l.account != nil { ownServer }
            Section {
                Button("Disconnect", role: .destructive) { question = .disconnect }
            }
        }
    }

    /// Only for a server the app made
    private var ownServer: some View {
        Section {
            if updateFound { NavigationLink("Update Server") { AgentServerPage(purpose: .update) } }
            NavigationLink("Remove Server") { AgentServerPage(purpose: .remove) }
        } footer: { Text("Disconnect leaves the empty server in your Cloudflare account; Remove Server deletes it there as well.") }
    }

    private var pictures: some View {
        @Bindable var agents = agents
        return Section {
            Picker("Small Pictures", selection: $agents.pictures) {
                Text("Off").tag(0)
                ForEach([500, 2000, 5000], id: \.self) { n in Text("Newest \(n.formatted())").tag(n) }
            }
        } footer: {
            Text("So assistants can look at photos while your iPhone is off: about 40 KB each, in your Drime. The app updates the list a few times a day. Replaced copies stay in Drime’s trash until you empty it.")
        }
    }

    // MARK: Questions

    private var host: String { agents.link?.host ?? "" }

    private var questionTitle: Text {
        switch question {
        case .disconnect: Text("Disconnect \(host)?")
        case .rotate: Text("Make a new key?")
        case nil: Text(verbatim: "")
        }
    }

    private func questionText(_ q: Question) -> Text {
        switch q {
        case .disconnect:
            Text("Assistants lose access, the server deletes your Drime token, and the list and pictures in Drime are moved to its trash. Then delete the token in Drime under Settings, Developers.")
        case .rotate: Text("Assistants with the old key can no longer connect.")
        }
    }

    @ViewBuilder private func answers(_ q: Question) -> some View {
        switch q {
        case .disconnect: Button("Disconnect", role: .destructive) { disconnect() }
        case .rotate: Button("New Key", role: .destructive) { work { try await agents.rotate(); Haptics.success() } }
        }
        Button("Cancel", role: .cancel) {}
    }

    private func work(_ job: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            do { try await job() } catch { message = error.localizedDescription; Haptics.error() }
            busy = false
        }
    }

    private func disconnect() {
        work {
            message = await agents.disconnect() ?? String(localized: "Disconnected. Now delete the token you made for this server in Drime under Settings, Developers.")
            Haptics.success()
        }
    }
}
