import SwiftUI

/// The account belongs to Drime, and so does deleting it. What that takes along is said here, then Drime's own page for it opens.
struct DeleteAccountPage: View {
    /// Leads straight to "Delete account" in Drime's settings (looked up in Drime's web app, 31 Dec 2026)
    static let page = "https://app.drime.cloud/account-settings#delete-account"
    @Environment(\.openURL) private var openURL
    /// Originals that are not in Photos
    @State private var missing = 0

    var body: some View {
        List {
            Section {
                point("exclamationmark.triangle", "Everything in your Drime is deleted for good: the photos and videos backed up there, and all your other files.")
                point("person.2", "Shared albums and links you made stop working, also for the other people.")
                point("creditcard", "A paid plan at Drime ends with the account. Drime decides about that, not Fotos.")
                point("photo.on.rectangle", "What is in Photos on your devices stays.")
            }
            if missing > 0 {
                Section {
                    NavigationLink("Restore Originals") { RestorePage() }.accessibilityIdentifier("delete.restore")
                } header: { Text("Do This First") } footer: {
                    Text("The originals of \(missing.formatted()) photos and videos are only in Drime. They are lost if you delete the account before they are back in Photos.")
                }
            }
            Section {
                Button("Continue at Drime", role: .destructive) { if let u = AgentConfig.url(Self.page) { openURL(u) } }
                    .frame(maxWidth: .infinity).accessibilityIdentifier("delete.continue")
            } footer: { Text("Opens Drime’s page for it in your browser, where you may have to sign in. Fotos can’t delete the account itself.") }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Delete Drime Account").navigationBarTitleDisplayMode(.inline)
        .onAppear { missing = RestoreOriginals.shared.missing }
    }

    private func point(_ symbol: String, _ text: LocalizedStringKey) -> some View {
        Label { Text(text) } icon: { Image(systemName: symbol).foregroundStyle(.secondary) }
    }
}
