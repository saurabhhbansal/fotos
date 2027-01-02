import SwiftUI

/// Behind the profile picture: the clouds the library can be backed up to
struct CloudsPage: View {
    /// Closes the whole sheet (after disconnecting)
    let done: () -> Void
    @State private var opened: CloudProvider?
    @State private var drime = DrimeConnection.shared
    @State private var clouds = Clouds.shared

    /// Copies come on top of Drime, so only with it connected. One that is connected can always be opened.
    private var also: Set<CloudProvider> {
        var out = Set(clouds.connections.compactMap { CloudProvider(rawValue: $0.kind) })
        if Clouds.offered && drime.shownAsConnected { out.insert(.koofr) }
        return out
    }

    var body: some View {
        List { CloudList(also: also) { opened = $0 } }
            .listStyle(.insetGrouped)
            .navigationTitle("Cloud")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(item: $opened) { provider in
                if provider == .drime { DrimeAccountPage(done: done) } else { CopyCloudPage(provider: provider) }
            }
    }
}

/// The connection to Drime: whose it is, and the ways to change, end or delete it
struct DrimeAccountPage: View {
    let done: () -> Void
    @State private var drime = DrimeConnection.shared
    @State private var engine = BackupEngine.shared
    @State private var askBackup = false

    var body: some View {
        List {
            if drime.shownAsConnected {
                Section { LabeledContent("Account", value: drime.email ?? "Connected") }
            } else {
                let again = drime.needsReconnect
                Section {
                    DrimeConnectForm { askBackup = engine.afterConnecting(again: again) }
                } footer: { if again { Text("Drime ended the sign-in. Nothing was lost.") } }
            }
            DrimeSignInSection()
            if drime.shownAsConnected || drime.needsReconnect {
                DisconnectSection(done: done)
                Section { NavigationLink("Delete Drime Account…") { DeleteAccountPage() }.accessibilityIdentifier("drime.delete") }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Drime")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $askBackup) { BackupConsentView() }
        .onAppear { drime.refresh() }
    }
}

private struct DisconnectSection: View {
    let done: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @State private var confirm = false
    /// Originals that are not in Photos
    @State private var missing = 0

    private var text: String {
        var text = "Your files stay in Drime. Photos that are only in Drime disappear from this app until you connect again."
        if missing > 0 { text = "The originals of \(missing.formatted()) photos and videos are only in Drime. Use Restore Originals first if you want them back on this device.\n\n" + text }
        return text + " Your other devices stay connected."
    }

    var body: some View {
        Section {
            Button("Disconnect Drime…", role: .destructive) { missing = RestoreOriginals.shared.missing; confirm = true }
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("drime.disconnect")
                .confirmationDialog("Disconnect Drime?", isPresented: $confirm, titleVisibility: .visible) {
                    Button("Disconnect", role: .destructive) {
                        BackupEngine.shared.cancel()
                        ImmichClient.shared.logout()
                        done()
                        DrimeConnection.shared.refresh()
                    }
                    Button("Disconnect and Erase Previews", role: .destructive) { BackupEngine.shared.cancel(); app.signOut(timeline) }
                    Button("Cancel", role: .cancel) {}
                } message: { Text(verbatim: text) }
        }
    }
}

extension BackupEngine {
    /// After Drime was connected on a settings page. Returns whether the question about the backup has to be asked ("Not Now"
    /// before: never upload unasked). Signing in again keeps the switch as it was.
    func afterConnecting(again: Bool) -> Bool {
        if needsConsent || !again && !enabled { return true }
        if enabled { start() } else { browse() }
        return false
    }
}
