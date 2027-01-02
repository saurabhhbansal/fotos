import SwiftUI

/// Sections of "Your Own Cloudflare" while nothing is connected: make the server, then give it a Drime token.
struct AgentServerSetup: View {
    @State private var maker = AgentCloudflare.shared

    var body: some View {
        if maker.setup?.step == .drime { drime } else { server }
        AgentServerState()
        if maker.ask == nil, maker.doing == nil { others }
    }

    // MARK: The server

    @ViewBuilder private var server: some View {
        if maker.doing == nil, maker.ask == nil {
            if maker.setup?.step == .address { waiting } else {
                if maker.setup != nil { interrupted }
                AgentAccessSections(purpose: .setUp)
            }
        }
    }

    private var interrupted: some View {
        Section { Text("The setup was interrupted. Start it again; it goes on with what is there.") }
    }

    private var waiting: some View {
        Section {
            if let s = maker.setup { LabeledContent("Server", value: s.base.host ?? "") }
            Button("Continue") { maker.resume() }
        } footer: {
            Text("The server is in your Cloudflare account. The app is waiting for its address to answer; a new address can take a few minutes, sometimes longer.")
        }
    }

    // MARK: The Drime token

    @ViewBuilder private var drime: some View {
        Section {
            if let s = maker.setup { LabeledContent("Server", value: s.base.host ?? "") }
        } header: { Text("Your Server Is Ready") } footer: {
            if maker.setup?.pasted == true { Text("You can delete the Cloudflare token now, under My Profile, API Tokens.") }
        }
        if canAllow { allow }
        Section {
            if let u = URL(string: "https://app.drime.cloud/account-settings#developers") { Link("Open Drime Settings", destination: u) }
            AgentPasteRow(title: "Drime Token") { maker.finish($0) }.disabled(maker.doing != nil)
        } header: { Text(canAllow ? "Or Use a Drime Token" : "One More Step: a Drime Token") } footer: {
            Text("Under Developers, only for this server: Restricted, Files: Write, everything else No Access. When you paste it, the app sends it to your server above. It can technically reach all files in your Drime. The server stores it encrypted with your access key; this app does not keep it.")
        }
    }

    private var canAllow: Bool { ServerSignIn.available && maker.canAllow }

    private var allow: some View {
        Section {
            Button { maker.allow() } label: { Text("Allow Access to Drime").bold() }
                .disabled(maker.doing != nil)
        } header: { Text("One More Step") } footer: { AgentAllowNote() }
    }

    private var others: some View {
        Section {
            NavigationLink("Use the Server of Another Phone") { AgentJoinPage() }
                .accessibilityIdentifier("agents.join")
            if maker.setup != nil { Button("Start Over", role: .destructive) { maker.clear() } }
            NavigationLink("Set Up by Hand") { AgentByHandPage() }
        }
    }
}

/// What the user gives the server at Drime. Said wherever the button is.
struct AgentAllowNote: View {
    var body: some View {
        Text("Drime asks you once more, this time for your server and not for this app. Use the same Drime account as in this app. The server may then see, create and edit files; technically that is every file in your Drime, although it only needs this app’s list and the originals you ask for. Its access is stored there encrypted with your access key and never comes to this iPhone. You can end it here, or in Drime under Settings, Devices & apps.")
    }
}

/// Update or remove the connected server: needs a new access to Cloudflare, because the app keeps none.
struct AgentServerPage: View {
    let purpose: AgentCloudflare.Purpose
    @Environment(\.dismiss) private var dismiss
    @State private var maker = AgentCloudflare.shared

    var body: some View {
        List {
            Section { Text(what) }
            if maker.doing == nil, maker.ask == nil { AgentAccessSections(purpose: purpose) }
            AgentServerState()
        }
        .navigationTitle(purpose == .remove ? Text("Remove Server") : Text("Update Server"))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: maker.finished) { dismiss() }
    }

    private var what: LocalizedStringKey {
        guard purpose == .remove else { return "This version of the app brings another version of the server along. Your address, your key and the connection stay as they are." }
        return AgentCenter.shared.shared
            ? "Assistants lose access, on all your phones, and the server is deleted from your Cloudflare account together with its access to your Drime and all links. The list and pictures in Drime are moved to its trash. Your photos stay."
            : "Assistants lose access, and the server is deleted from your Cloudflare account together with its access to your Drime and all links. The list and pictures in Drime are moved to its trash. Your photos stay."
    }
}

/// The two ways to an access: Cloudflare's sign-in, or a token the user makes there.
struct AgentAccessSections: View {
    let purpose: AgentCloudflare.Purpose
    @State private var maker = AgentCloudflare.shared

    var body: some View {
        if CloudflareSignIn.available { signIn }
        token
    }

    private var signIn: some View {
        Section {
            Button { maker.signIn(purpose) } label: { Text(purpose == .setUp ? "Set Up with Cloudflare" : "Sign In to Cloudflare").bold() }
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                if purpose == .setUp { about } else { Text("The app uses the access only for this and ends it afterwards.") }
                if !AgentConfig.cloudflareForEveryone {
                    Text("This sign-in is not open to every Cloudflare account yet. If Cloudflare shows an error, close its page and use a Cloudflare token instead.")
                }
            }
        }
    }

    private var about: some View {
        Text("Sign in and allow it. The app then makes a small server in your own Cloudflare account; the free plan is enough. It reads a list of your photos, without hidden ones, from your Drime for your assistant, also while your iPhone is off. The app ends its access to Cloudflare as soon as the server is there.")
    }

    private var token: some View {
        Section {
            Link("Open Cloudflare", destination: Cloudflare.tokenPage)
            AgentPasteRow(title: "Cloudflare Token") { maker.paste($0, purpose) }
        } header: { Text(CloudflareSignIn.available ? "Or Use a Cloudflare Token" : "Use a Cloudflare Token") } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text("Cloudflare opens with everything filled in. Create the token, copy it, come back and paste it. The app uses it only for this and does not keep it. You can delete it in Cloudflare afterwards.")
                if purpose == .setUp, !CloudflareSignIn.available {
                    Text("The app makes a small server in your own Cloudflare account; the free plan is enough. It reads a list of your photos, without hidden ones, from your Drime for your assistant, also while your iPhone is off.")
                }
            }
        }
    }
}

/// What is going on, a question that has to be answered, and the result.
struct AgentServerState: View {
    @State private var maker = AgentCloudflare.shared

    var body: some View {
        if let d = maker.doing {
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(verbatim: d)
                }
                .accessibilityElement(children: .combine)
            } footer: { Text("You can leave this page. Keep the app open.") }
        } else if let q = maker.ask {
            question(q)
        }
        if maker.doing == nil, let s = maker.said {
            Section { Text(verbatim: s).textSelection(.enabled) }
        }
    }

    @ViewBuilder private func question(_ q: AgentCloudflare.Ask) -> some View {
        switch q {
        case .account(let all): accounts(all)
        case .existing(let p): existing(p.script)
        case .remove(let p): remove(p.script)
        }
    }

    private func accounts(_ all: [CloudflareAPI.Account]) -> some View {
        Section {
            ForEach(all) { a in
                Button { maker.choose(a) } label: { Text(verbatim: AgentText.line(a.name, 80)) }
            }
            Button("Cancel", role: .cancel) { maker.cancel() }
        } header: { Text("Which Account?") } footer: { Text("The server is made in the account you choose.") }
    }

    private func existing(_ name: String) -> some View {
        Section {
            Button("Use This Server") { maker.confirm() }
            Button("Cancel", role: .cancel) { maker.cancel() }
        } header: { Text("There Is a Server Already") } footer: {
            Text("“\(name)” in your Cloudflare account is a server made for Fotos. The app can bring it up to date and connect it to this iPhone. What was connected to it before loses access. If another phone of yours uses it, tap Cancel and choose Use the Server of Another Phone, so that both keep working.")
        }
    }

    private func remove(_ name: String) -> some View {
        Section {
            Button("Remove “\(name)”", role: .destructive) { maker.confirm() }
            Button("Cancel", role: .cancel) { maker.cancel() }
        } header: { Text("Remove It?") } footer: { Text("Only this server is deleted; everything else in your Cloudflare account stays.") }
    }
}

/// A name and the system's paste button: nothing is read from the clipboard before it is tapped.
struct AgentPasteRow: View {
    let title: LocalizedStringKey
    let use: @MainActor (String) -> Void

    var body: some View {
        LabeledContent {
            PasteButton(payloadType: String.self) { all in
                guard let s = all.first else { return }
                Task { @MainActor in use(s) }
            }
            .buttonBorderShape(.capsule)
        } label: { Text(title) }
    }
}
