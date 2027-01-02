import SwiftUI

/// Way B: a Worker in the user's own Cloudflare account. It answers while the iPhone is off, from a list the app keeps
/// in the user's Drime.
struct AgentWorkerPage: View {
    @State private var agents = AgentCenter.shared
    @State private var maker = AgentCloudflare.shared
    @State private var asking: AgentQuestion?
    @State private var busy = false
    @State private var message: String?
    @State private var updateFound = false
    @State private var canAllow = false
    @State private var question: Question?
    @State private var lastUsed: Date?

    private enum Question { case disconnect, leave, rotate, takeOver }

    var body: some View {
        List {
            if agents.link != nil { connection } else if agents.allowed { AgentServerSetup() } else {
                Section {
                    Button("Continue…") { asking = .library }.accessibilityIdentifier("agents.own.start")
                } footer: { Text("A small server in your own Cloudflare account answers your assistants, also while your iPhone is off. First you are asked what they may read.") }
            }
        }
        .agentQuestion($asking) { _ in agents.allow() }
        .navigationTitle("Your Own Cloudflare")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: [agents.link?.host ?? "", agents.allowed ? "1" : "0"]) {
            guard let l = agents.link else {
                guard agents.allowed else { return }
                maker.resume()   // a setup that was interrupted goes on
                return await maker.look()
            }
            await agents.lookAtPhones()
            lastUsed = await agents.lastUsed()
            (updateFound, canAllow) = await maker.about(l)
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
        if let l = agents.link, agents.refused {
            refused(l)
        } else if let l = agents.link, let k = agents.keys {
            if let s = maker.said { Section { Text(verbatim: s) } }
            if agents.serverSignedOut { signedOut }
            Section {
                LabeledContent("Server", value: l.host)
                if writes {
                    LabeledContent("Last Updated", value: agents.lastExport?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "Not yet"))
                }
                if let d = lastUsed { LabeledContent("Last Used", value: d.formatted(date: .abbreviated, time: .shortened)) }
                if let e = agents.syncError { Text(verbatim: e).foregroundStyle(.red) }
            }
            Section {
                AgentCopyRow(title: "Address", value: k.url)
                AgentCopyRow(title: "Access Key", value: k.access, secret: true)
                AgentCopyRow(title: "Both in One Address", value: k.addressWithKey, secret: true)
                Button("New Key") { question = .rotate }
            } header: { Text("For Your Assistant") } footer: {
                Text("On claude.ai, add a custom connector with this address and the key as API key. Treat the key like a password.")
            }
            AgentPhonesSection { question = .takeOver }
            if writes { pictures }
            if canAllow, ServerSignIn.available, l.signIn != true, !agents.serverSignedOut { change }
            if l.account != nil { ownServer }
            Section {
                if agents.shared {
                    Button("Remove from This iPhone", role: .destructive) { question = .leave }
                    Button("Disconnect All Phones", role: .destructive) { question = .disconnect }
                } else {
                    Button("Disconnect", role: .destructive) { question = .disconnect }
                }
            }
        }
    }

    private var writes: Bool { agents.turn == .mine || agents.turn == .claim }

    /// The server's keys are another phone's now: nothing here but the way back
    @ViewBuilder private func refused(_ l: AgentLink) -> some View {
        Section {
            LabeledContent("Server", value: l.host)
            NavigationLink("Enter a Code") { AgentJoinPage() }
            Button("Remove from This iPhone", role: .destructive) { question = .leave }
        } header: { Text("This iPhone Is No Longer Connected") } footer: {
            Text("The server does not take this iPhone’s key any more: another phone set it up again, made a new key, or disconnected it. Nothing is written for assistants from here. To join again, enter the code from the other phone.")
        }
    }

    private var signedOut: some View {
        Section {
            if ServerSignIn.available { Button { allow() } label: { Text("Allow Again").bold() } }
        } header: { Text("Drime Has Ended the Server’s Access") } footer: {
            Text("Your assistants get no answers until you allow it again. Address and key stay the same, and the backup is not affected. Use the same Drime account as in this app.")
        }
    }

    /// Connected with a pasted token
    private var change: some View {
        Section {
            Button("Allow Access to Drime Instead of the Token") { allow() }
        } footer: { AgentAllowNote() }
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
            Text("So assistants can look at photos while your iPhone is off. About 40 KB each, in your Drime.")
        }
    }

    // MARK: Questions

    private var host: String { agents.link?.host ?? "" }

    private var questionTitle: Text {
        switch question {
        case .disconnect: Text("Disconnect \(host)?")
        case .leave: Text("Remove \(host) from this iPhone?")
        case .rotate: Text("Make a new key?")
        case .takeOver: Text("Use this iPhone’s library?")
        case nil: Text(verbatim: "")
        }
    }

    private func questionText(_ q: Question) -> Text {
        switch q {
        case .disconnect:
            if agents.link?.signIn == true { Text("Assistants lose access, on all your phones. The server ends its access to your Drime, and the list and pictures in Drime are moved to its trash.") }
            else { Text("Assistants lose access, on all your phones. The server deletes your Drime token, and the list and pictures in Drime are moved to its trash. Then delete the token in Drime under Settings, Developers.") }
        case .leave: Text("The server stays, and so does the access of your other phones and assistants. If assistants saw this iPhone’s library, its list is removed from Drime.")
        case .rotate:
            if agents.shared { Text("Assistants with the old key can no longer connect. Your other phones are disconnected until you give them a new code.") }
            else { Text("Assistants with the old key can no longer connect.") }
        case .takeOver: Text("Assistants then see the photos on this iPhone instead, and what they may do follows this iPhone’s choices.")
        }
    }

    @ViewBuilder private func answers(_ q: Question) -> some View {
        switch q {
        case .disconnect: Button("Disconnect", role: .destructive) { disconnect() }
        case .leave: Button("Remove", role: .destructive) { leave() }
        case .rotate: Button("New Key", role: .destructive) { work { try await agents.rotate(); Haptics.success() } }
        case .takeOver: Button("Use This Library") { work { try await agents.takeOver(); Haptics.success() } }
        }
        Button("Cancel", role: .cancel) {}
    }

    private func work(_ job: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            do { try await job() } catch OAuthSheet.Failure.cancelled {} catch { message = error.localizedDescription; Haptics.error() }
            busy = false
        }
    }

    private func allow() {
        let token = agents.link?.signIn != true && !agents.serverSignedOut
        work {
            try await agents.allowServer()
            if token { message = String(localized: "The server now has its own access. You can delete the token you made for it in Drime under Settings, Developers.") }
            Haptics.success()
        }
    }

    private func leave() {
        work {
            message = await agents.leave()
            Haptics.success()
        }
    }

    private func disconnect() {
        work {
            let r = await agents.disconnect()
            message = [r.problem ?? String(localized: "Disconnected."), r.rest].compactMap { $0 }.joined(separator: " ")
            Haptics.success()
        }
    }
}
