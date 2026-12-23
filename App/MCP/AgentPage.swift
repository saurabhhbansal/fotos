import SwiftUI

/// The way into "AI Assistants" from the account sheet, with the number of proposals that wait.
struct AgentRow: View {
    var body: some View {
        let n = AgentCenter.inUse ? AgentCenter.shared.requests.count : 0
        // (`.badge` stands behind the arrow here)
        NavigationLink { AgentPage() } label: { LabeledContent("AI Assistants") { if n > 0 { Text(n.formatted()) } } }
            .accessibilityIdentifier("account.agents")
    }
}

/// AI assistants (Claude and others that speak MCP): two ways to connect, what they may do, what they did.
/// Dialogs and tasks hang on the list, never on a `Section`.
struct AgentPage: View {
    @State private var agents = AgentCenter.shared

    var body: some View {
        List {
            if !agents.requests.isEmpty { waiting }
            ways
            allowed
            files
            Section {
                NavigationLink("Activity") { AgentActivityPage() }
                    .accessibilityIdentifier("agents.activity")
            }
        }
        .navigationTitle("AI Assistants")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var waiting: some View {
        Section {
            ForEach(agents.requests) { r in
                NavigationLink { AgentRequestPage(request: r) } label: { AgentRequestRow(request: r) }
            }
        } header: { Text("Waiting for You") } footer: {
            Text("Assistants can only propose this. Nothing is removed until you confirm it.")
        }
    }

    private var ways: some View {
        Section {
            NavigationLink { AgentLocalPage() } label: {
                way("On This iPhone", "Works while this app is open, in the same Wi-Fi", agents.serverWanted)
            }
            .accessibilityIdentifier("agents.local")
            NavigationLink { AgentWorkerPage() } label: {
                way("Your Own Cloudflare", agents.serverSignedOut ? "Drime has ended its access. Tap to allow it again." : "Also works while your iPhone is off", agents.link != nil)
            }
            .accessibilityIdentifier("agents.own")
        } header: { Text("Connect") } footer: {
            Text("Let an assistant such as Claude organise your library: search it, sort photos into albums, group people, find duplicates. Hidden and deleted photos are never visible to it. The assistant passes what it reads on to the company that runs it.")
        }
    }

    private func way(_ name: LocalizedStringKey, _ what: LocalizedStringKey, _ on: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                Text(what).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            Text(on ? "On" : "Off").foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var allowed: some View {
        @Bindable var agents = agents
        return Section {
            Toggle("Allow Changes", isOn: $agents.allowChanges)
                .accessibilityIdentifier("agents.allowChanges")
            Toggle("Share People", isOn: $agents.sharePeople)
            Toggle("Share Locations", isOn: $agents.shareLocations)
        } header: { Text("What Assistants May Do") } footer: {
            Text("With Allow Changes they can organise your library: albums, favourites and captions, and with Share People also put a person’s photos together, merge, name and hide people. For that they see how alike faces are, as numbers from this iPhone. You can undo it under Activity. Deleting is only ever a proposal.")
        }
    }

    private var files: some View {
        @Bindable var agents = agents
        return Section {
            Toggle("Original Photos & Videos", isOn: $agents.shareOriginals)
                .accessibilityIdentifier("agents.shareOriginals")
        } footer: { filesText }
    }
    private var filesText: Text {
        let first = Text("Assistants can download the files themselves, for example to use them in a project. They cannot change or delete them. A download link works for 15 minutes, for anyone who has it.")
        guard agents.link != nil else { return first }
        return Text("\(first) Through your Cloudflare server, files always contain the place where they were taken.")
    }
}

/// Text to copy, shortened in the middle.
struct AgentCopyRow: View {
    let title: LocalizedStringKey
    let value: String
    var secret = false
    @State private var copied = false

    var body: some View {
        Button {
            // a key: not to other devices, and gone from the clipboard after a while
            UIPasteboard.general.setItems([["public.utf8-plain-text": value]],
                                          options: secret ? [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)] : [:])
            Haptics.light()
            copied = true
            Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    Text(verbatim: secret ? String(value.prefix(12)) + "••••••••" : value)
                        .font(.footnote.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Image(systemName: copied ? "checkmark" : "doc.on.doc").foregroundStyle(.tint)
            }
            .contentShape(.rect)
        }
        .accessibilityLabel(Text(title))
        .accessibilityHint(Text("Copies it"))
    }
}

/// Way A: the server in the app.
struct AgentLocalPage: View {
    @State private var agents = AgentCenter.shared
    @State private var address: String?
    @State private var confirmKey = false

    private var url: String { "http://\(address ?? "—"):\(AgentConfig.port)/mcp" }
    private var command: String { "claude mcp add --transport http fotos \(url) --header \"Authorization: Bearer \(agents.serverKey)\"" }

    var body: some View {
        List {
            Section {
                Toggle("Allow Connections", isOn: Binding(get: { agents.serverWanted }, set: { agents.setServer($0); address = AgentServer.wifiAddress() }))
                    .accessibilityIdentifier("agents.server")
                if agents.serverWanted { status }
            } footer: {
                Text("Works while this app is open and on screen, for a computer in the same Wi-Fi. Photos go straight from this iPhone to that computer. The connection is not encrypted, so only use it in a Wi-Fi you trust.")
            }
            if agents.serverWanted {
                setup
                Section {
                    Button("New Key", role: .destructive) { confirmKey = true }
                } footer: { Text("Assistants with the old key can no longer connect.") }
            }
        }
        .navigationTitle("On This iPhone")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Make a new key?", isPresented: $confirmKey, titleVisibility: .visible) {
            Button("New Key", role: .destructive) { agents.newServerKey(); Haptics.success() }
            Button("Cancel", role: .cancel) {}
        }
        .task(id: agents.serverWanted) {
            // the address changes with the Wi-Fi
            while !Task.isCancelled { address = AgentServer.wifiAddress(); try? await Task.sleep(for: .seconds(5)) }
        }
        // iOS would lock the screen and with it end the server
        .onChange(of: agents.serverWanted, initial: true) { _, on in UIApplication.shared.isIdleTimerDisabled = on }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    private var status: some View {
        HStack(spacing: 8) {
            Circle().fill(agents.server == .on ? Color.green : Color.orange).frame(width: 9, height: 9)
            statusText.foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("agents.server.status")
    }
    private var statusText: Text {
        switch agents.server {
        case .on: address == nil ? Text("No Wi-Fi") : Text("Ready for connections")
        case .failed(let why): Text(verbatim: why)
        default: Text("Starting …")
        }
    }

    private var setup: some View {
        Section {
            AgentCopyRow(title: "Address", value: url)
            AgentCopyRow(title: "Access Key", value: agents.serverKey, secret: true)
            AgentCopyRow(title: "Command for Claude Code", value: command, secret: true)
        } header: { Text("Set Up on Your Computer") } footer: {
            Text("The key opens your library to whoever has it. Treat it like a password. Keep this page open to stop the iPhone from locking.")
        }
    }
}
