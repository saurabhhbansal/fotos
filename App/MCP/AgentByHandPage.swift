import SwiftUI

/// The long way to a server: deployed in the browser from the source code, then connected with its address and secret.
struct AgentByHandPage: View {
    @Environment(\.dismiss) private var dismiss
    @State private var agents = AgentCenter.shared
    @State private var address = ""
    @State private var secret = ""
    @State private var token = ""
    @State private var busy = false
    @State private var message: String?
    /// The server answered; the owner has to confirm its name before anything is sent
    @State private var found: AgentWorker?
    @State private var asking = false
    /// Without a token: Drime asks the user
    @State private var allowing = false

    private var host: String { found?.base.host ?? "" }

    var body: some View {
        List {
            deploy
            makeToken
            enter
        }
        .navigationTitle("Set Up by Hand")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(Text("Connect to \(host)?"), isPresented: $asking, titleVisibility: .visible) {
            Button("Connect") { connect() }
            Button("Cancel", role: .cancel) {}
        } message: {
            if allowing { Text("The setup secret is sent to this server. Then Drime asks you whether it may reach the files in your Drime. Phones and assistants connected to it before lose access.") }
            else { Text("The setup secret and your Drime token are sent to this server. With the token it can reach all files in your Drime. Phones and assistants connected to it before lose access.") }
        }
        .alert("AI Assistants", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: message ?? "") }
        .disabled(busy)
        .overlay { if busy { LoadingIndicator() } }
    }

    private var deploy: some View {
        Section {
            if let u = AgentConfig.url(AgentConfig.deploy) { Link("Deploy to Cloudflare", destination: u) }
            else { Text("Not available yet").foregroundStyle(.secondary) }
        } header: { Text("1. Make the Server") } footer: {
            Text("The app keeps a list of your photos, without hidden ones, in your Drime. A server in your own Cloudflare account reads it for your assistant, also while your iPhone is off. This way it is built from a copy of its source code in your GitHub account. Replace the SETUP_SECRET there with a long password of your own, at least 16 characters.")
        }
    }

    private var makeToken: some View {
        Section {
            if let u = URL(string: "https://app.drime.cloud/account-settings#developers") { Link("Open Drime Settings", destination: u) }
        } header: { Text(ServerSignIn.available ? "2. Make a Drime Token (Not Needed If You Allow Access Below)" : "2. Make a Drime Token") } footer: {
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
            Button("Connect") { look(allow: false) }
                .disabled(!ready || trimmed(token).isEmpty)
            if ServerSignIn.available {
                Button("Connect and Allow Access to Drime") { look(allow: true) }
                    .disabled(!ready || !trimmed(token).isEmpty)
            }
        } header: { Text("3. Connect It") } footer: {
            if ServerSignIn.available { AgentAllowNote() }
        }
    }
    private var ready: Bool { !trimmed(secret).isEmpty && AgentWorker.address(address) != nil }
    private func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func work(_ job: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            do { try await job() } catch OAuthSheet.Failure.cancelled {} catch { message = error.localizedDescription; Haptics.error() }
            busy = false
        }
    }

    /// Asks the server what it is. Nothing secret is sent before the owner has confirmed its name.
    private func look(allow: Bool) {
        guard let base = AgentWorker.address(address) else { return }
        work {
            let w = AgentWorker(base: base)
            let i = try await w.info()
            if allow, i.drime_sign_in != true { throw AgentWorker.Failure(text: String(localized: "This server is too old for that. Use a Drime token.")) }
            found = w; allowing = allow
            asking = true
        }
    }

    private func connect() {
        guard let w = found else { return }
        let s = trimmed(secret), drime: AgentDrimeAccess = allowing ? .allow { try await ServerSignIn.run() } : .token(trimmed(token))
        work {
            let left = try await agents.connect(w, secret: s, drime: drime)
            secret = ""; token = ""; found = nil
            AgentCloudflare.shared.clear()   // whatever was begun the other way
            AgentCloudflare.shared.said = left
            Haptics.success()
            dismiss()
        }
    }
}
