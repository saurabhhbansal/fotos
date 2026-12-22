import SwiftUI

/// Way B: a Worker in the user's own Cloudflare account. It answers while the iPhone is off, from a list the app keeps
/// in the user's Drime.
struct AgentWorkerPage: View {
    @State private var agents = AgentCenter.shared
    @State private var address = ""
    @State private var secret = ""
    @State private var token = ""
    @State private var busy = false
    @State private var message: String?
    /// The server answered; the owner has to confirm its name before anything is sent
    @State private var found: AgentWorker?
    @State private var question: Question?
    @State private var lastUsed: Date?

    private enum Question { case send, disconnect, rotate }

    var body: some View {
        List {
            if agents.link != nil { connection } else { setup }
        }
        .navigationTitle("Your Own Cloudflare")
        .navigationBarTitleDisplayMode(.inline)
        .task { lastUsed = await agents.lastUsed() }
        .confirmationDialog(questionTitle, isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }),
                            titleVisibility: .visible, presenting: question) { answers($0) } message: { questionText($0) }
        .alert("AI Assistants", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: message ?? "") }
        .disabled(busy)
        .overlay { if busy { LoadingIndicator() } }
    }

    // MARK: Not connected

    @ViewBuilder private var setup: some View {
        deploy
        makeToken
        enter
    }

    private var deploy: some View {
        Section {
            if let u = AgentConfig.url(AgentConfig.deploy) { Link("Deploy to Cloudflare", destination: u) }
            else { Text("Not available yet").foregroundStyle(.secondary) }
        } header: { Text("1. Make the Server") } footer: {
            Text("The app keeps a list of your photos, without hidden ones, in your Drime. A server in your own Cloudflare account reads it for your assistant, also while your iPhone is off. Replace the SETUP_SECRET there with a long password of your own, at least 16 characters.")
        }
    }

    private var makeToken: some View {
        Section {
            if let u = URL(string: "https://app.drime.cloud/account-settings#developers") { Link("Open Drime Settings", destination: u) }
        } header: { Text("2. Make a Drime Token") } footer: {
            Text("Under Developers, only for this server: Restricted, Files: Write, everything else No Access. It can technically reach all files in your Drime. The server stores it encrypted with your access key; this app does not keep it.")
        }
    }

    private var enter: some View {
        Section {
            TextField("https://…workers.dev", text: $address)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            SecureField("Setup Secret", text: $secret)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            SecureField("Drime Token", text: $token)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Connect") { look() }
                .disabled(trimmed(secret).isEmpty || trimmed(token).isEmpty || AgentWorker.address(address) == nil)
        } header: { Text("3. Connect It") }
    }
    private func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: Connected

    @ViewBuilder private var connection: some View {
        if let l = agents.link, let k = agents.keys {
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
            Section {
                Button("Disconnect", role: .destructive) { question = .disconnect }
            }
        }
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

    private var host: String { found?.base.host ?? agents.link?.host ?? "" }

    private var questionTitle: Text {
        switch question {
        case .send: Text("Connect to \(host)?")
        case .disconnect: Text("Disconnect \(host)?")
        case .rotate: Text("Make a new key?")
        case nil: Text(verbatim: "")
        }
    }

    private func questionText(_ q: Question) -> Text {
        switch q {
        case .send: Text("The setup secret and your Drime token are sent to this server. With the token it can reach all files in your Drime.")
        case .disconnect:
            Text("Assistants lose access, the server deletes your Drime token, and the list and pictures in Drime are moved to its trash. Then delete the token in Drime under Settings, Developers.")
        case .rotate: Text("Assistants with the old key can no longer connect.")
        }
    }

    @ViewBuilder private func answers(_ q: Question) -> some View {
        switch q {
        case .send: Button("Connect") { connect() }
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

    // MARK: Connecting

    /// Asks the server what it is. Nothing secret is sent before the owner has confirmed its name.
    private func look() {
        guard let base = AgentWorker.address(address) else { return }
        work {
            let w = AgentWorker(base: base)
            _ = try await w.info()
            found = w
            question = .send
        }
    }

    private func connect() {
        guard let w = found else { return }
        let s = trimmed(secret), t = trimmed(token)
        work {
            try await agents.connect(w, secret: s, token: t)
            secret = ""; token = ""; found = nil
            Haptics.success()
        }
    }

    private func disconnect() {
        work {
            message = await agents.disconnect() ?? String(localized: "Disconnected. Now delete the token you made for this server in Drime under Settings, Developers.")
            Haptics.success()
        }
    }
}
