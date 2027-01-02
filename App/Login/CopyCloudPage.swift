import SwiftUI

/// A cloud the library is copied to besides Drime (`Clouds`): signing in, how far the copies are, and removing it.
/// So far Koofr: pCloud's sign-in needs the app registered there first.
struct CopyCloudPage: View {
    let provider: CloudProvider
    @State private var clouds = Clouds.shared
    @State private var email = ""
    @State private var password = ""
    @State private var working = false
    @State private var trouble: String?
    @State private var confirm = false

    private var connection: Clouds.Connection? { clouds.connection(provider.rawValue) }

    var body: some View {
        List {
            if let connection { status(connection) }
            if connection == nil || connection?.trouble == "signedOut" { signIn }
            if let trouble { Section { Text(verbatim: trouble).foregroundStyle(.red).accessibilityIdentifier("copy.trouble") } }
            if let connection { removal(connection) }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(provider.name)
        .navigationBarTitleDisplayMode(.inline)
        .disabled(working)
    }

    @ViewBuilder private var signIn: some View {
        Section {
            TextField("Email", text: $email)
                .textContentType(.username).keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityIdentifier("copy.email")
            SecureField("App Password", text: $password).textContentType(.password).accessibilityIdentifier("copy.password")
            Button("Connect") { connect() }
                .disabled(email.isEmpty || password.isEmpty)
                .accessibilityIdentifier("copy.connect")
        } footer: {
            Text("Make an app password for Fotos in \(provider.name) under Preferences, Password. It stays on this \(Devices.kind), and Fotos only writes into its own folder there. Not tried with \(provider.name) itself yet.")
        }
    }

    private func status(_ c: Clouds.Connection) -> some View {
        Section {
            LabeledContent("Account", value: c.account)
            LabeledContent("Copied", value: c.files.map { "\((c.held ?? 0).formatted()) of \($0.formatted())" } ?? "Not yet")
            if let missing = c.missing, missing > 0 { LabeledContent("Gone From \(provider.name)", value: missing.formatted()) }
            if let text = Self.text(c.trouble, provider.name) { Text(verbatim: text).foregroundStyle(.secondary) }
            if clouds.running {
                HStack { ProgressView(); Text("Copying …").foregroundStyle(.secondary) }
            } else {
                Button("Copy Now") { Task { await clouds.copyNow() } }.accessibilityIdentifier("copy.now")
            }
        } footer: {
            Text("New photos are copied after each backup. Free Up Space keeps an original until every connected cloud has it.")
        }
    }

    private func removal(_ c: Clouds.Connection) -> some View {
        Section {
            Button("Remove \(provider.name)…", role: .destructive) { confirm = true }
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("copy.remove")
                .confirmationDialog("Remove \(provider.name)?", isPresented: $confirm, titleVisibility: .visible) {
                    Button("Remove", role: .destructive) { run { try await clouds.remove(c.id) } }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Fotos stops copying to it. The files already there stay, and so does everything in Drime.")
                }
        }
    }

    private func connect() {
        run {
            try await clouds.connect(kind: provider.rawValue, account: email.trimmingCharacters(in: .whitespaces), secret: password)
            password = ""
            Task { await clouds.copyNow() }
        }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        working = true
        trouble = nil
        Task {
            do { try await work() } catch let e as CloudError { trouble = Self.text("\(e)", provider.name) }
            catch { trouble = "That didn’t work. Check the connection and try again." }
            working = false
        }
    }

    /// `trouble`: a `CloudError` in words, or "broken"
    static func text(_ trouble: String?, _ name: String) -> String? {
        switch trouble {
        case nil: nil
        case "signedOut": "\(name) didn’t accept the sign-in."
        case "offline": "\(name) can’t be reached."
        case "full": "\(name) is full."
        case "broken": "Many files are missing on \(name). Nothing was deleted."
        case "notFound": "Back up to Drime once first."
        default: "\(name) didn’t answer as expected."
        }
    }
}
