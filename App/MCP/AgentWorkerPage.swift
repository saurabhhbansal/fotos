import SwiftUI

/// Ways B and C: a Worker that answers while the iPhone is off, from a list the app keeps in the user's Drime.
struct AgentWorkerPage: View {
    let hosted: Bool
    @State private var agents = AgentCenter.shared
    @State private var address = ""
    @State private var code = ""
    @State private var token = ""
    @State private var busy = false
    @State private var message: String?
    /// The server answered; the owner has to confirm its name before anything is sent
    @State private var found: Found?
    @State private var question: Question?

    private struct Found { let worker: AgentWorker; let info: AgentWorker.Info }
    private enum Question { case send, disconnect, rotate }

    private var connected: Bool { agents.link?.hosted == hosted }

    var body: some View {
        List {
            if connected { connection } else if let other = agents.link { taken(other) } else { setup }
        }
        .navigationTitle(hosted ? Text("Hosted for You") : Text("Your Own Cloudflare"))
        .navigationBarTitleDisplayMode(.inline)
        .task { if connected { await agents.refreshStatus() } }
        .confirmationDialog(questionTitle, isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }),
                            titleVisibility: .visible, presenting: question) { answers($0) } message: { questionText($0) }
        .alert("AI Assistants", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: message ?? "") }
        .disabled(busy)
        .overlay { if busy { LoadingIndicator() } }
    }

    // MARK: Not connected

    private func taken(_ l: AgentLink) -> some View {
        Section { Text("The app is connected to \(l.host). Disconnect it first.").foregroundStyle(.secondary) }
    }

    @ViewBuilder private var setup: some View {
        if hosted, AgentConfig.url(AgentConfig.hosted) == nil {
            Section {
                Text("Coming Soon").foregroundStyle(.secondary)
            } footer: { privacy }
        } else {
            if hosted { getCode } else { deploy }
            enter
        }
    }

    private var getCode: some View {
        Section {
            if let u = AgentConfig.url(AgentConfig.website) { Link("Get a Code", destination: u) }
        } footer: { privacy }
    }

    private var deploy: some View {
        Section {
            if let u = AgentConfig.url(AgentConfig.deploy) { Link("Deploy to Cloudflare", destination: u) }
            else { Text("The Deploy button is coming soon.").foregroundStyle(.secondary) }
        } header: { Text("1. Make the Server") } footer: { privacy }
    }

    private var privacy: Text {
        hosted
        ? Text("Works while your iPhone is off. The app keeps a list of your photos (without hidden ones) in your Drime, and a server run by the maker of this app reads it for your assistant. Your Drime access is stored encrypted with your key and only reaches that folder. While it answers, the server handles what it reads, and whoever runs it could technically see it. The code is good as long as the service is operated.")
        : Text("Works while your iPhone is off. The app keeps a list of your photos (without hidden ones) in your Drime, and a server in your own Cloudflare account reads it for your assistant.")
    }

    private var enter: some View {
        Section {
            if !hosted {
                TextField("https://…workers.dev", text: $address)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            SecureField(hosted ? LocalizedStringKey("Code") : LocalizedStringKey("Setup Secret"), text: $code)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            if !hosted {
                SecureField("Drime Token (if the server asks for one)", text: $token)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            Button("Connect") { look() }
                .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty || (!hosted && AgentWorker.address(address) == nil))
        } header: { hosted ? Text("Enter Your Code") : Text("2. Connect It") } footer: {
            if !hosted {
                Text("A server with its own Drime sign-in only reaches one folder. A token reaches all files in your Drime: make one just for this (Restricted, Files: Write), and delete it in Drime when you stop.")
            }
        }
    }

    // MARK: Connected

    @ViewBuilder private var connection: some View {
        if let l = agents.link, let k = agents.keys {
            Section {
                LabeledContent("Server", value: l.host)
                LabeledContent("Last Updated", value: agents.lastExport?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "Not yet"))
                if let n = agents.notice { Text(verbatim: n) }
                if let e = agents.syncError { Text(verbatim: e).foregroundStyle(.red) }
            }
            Section {
                AgentCopyRow(title: "Address with Key", value: k.addressWithKey, secret: true)
            } header: { Text("For claude.ai and the Claude App") } footer: {
                Text("Add it as a custom connector. Treat this address like a password: whoever has it can read your library.")
            }
            Section {
                AgentCopyRow(title: "Address", value: k.url)
                AgentCopyRow(title: "Access Key", value: k.access, secret: true)
            } header: { Text("For Claude Code and Other Apps") } footer: {
                Text("For apps that can send a key (as “Authorization: Bearer”).")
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

    private var host: String { found?.worker.base.host ?? agents.link?.host ?? "" }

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
        case .send:
            usesToken ? Text("Your code and your Drime token are sent to this server. With the token it can reach all files in your Drime.")
                : Text("Your code is sent to this server, and Drime asks you to give it access to one folder.")
        case .disconnect:
            agents.link?.token == true
                ? Text("Assistants lose access, and the list and pictures in Drime are moved to its trash. Then delete the token in Drime under Settings, Developers.")
                : Text("Assistants lose access, and the list and pictures in Drime are moved to its trash.")
        case .rotate: Text("Assistants with the old key can no longer connect.")
        }
    }

    @ViewBuilder private func answers(_ q: Question) -> some View {
        switch q {
        case .send: Button("Connect") { connect() }
        case .disconnect: Button("Disconnect", role: .destructive) { work { message = await agents.disconnect(); Haptics.success() } }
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

    /// Drime's sign-in reaches one folder only: used whenever the server offers it.
    private var usesToken: Bool { !hosted && found?.info.oauth == nil }

    /// Asks the server what it is. Nothing secret is sent before the owner has confirmed its name.
    private func look() {
        guard let base = AgentWorker.address(hosted ? AgentConfig.hosted : address) else { return }
        work {
            let w = AgentWorker(base: base)
            let i = try await w.info()
            let oauth = i.oauth != nil && i.credentials.contains("oauth")
            if hosted, !oauth { throw AgentWorker.Failure(text: String(localized: "The server sent an unexpected reply.")) }
            if !oauth, !i.credentials.contains("token") { throw AgentWorker.Failure(text: String(localized: "This server is not set up completely.")) }
            if !oauth, token.trimmingCharacters(in: .whitespaces).isEmpty {
                throw AgentWorker.Failure(text: String(localized: "This server needs a Drime token. Make one in Drime under Settings, Developers."))
            }
            found = Found(worker: w, info: i)
            question = .send
        }
    }

    private func connect() {
        guard let f = found else { return }
        let how: AgentCenter.Credential = usesToken ? .token(token.trimmingCharacters(in: .whitespacesAndNewlines)) : .drimeSignIn
        let c = code.trimmingCharacters(in: .whitespacesAndNewlines)
        work {
            guard try await agents.connect(f.worker, info: f.info, code: c, hosted: hosted, how) else { return }
            code = ""; token = ""; found = nil
            Haptics.success()
        }
    }
}
