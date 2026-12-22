import SwiftUI

/// Account sheet → shared library: the albums shared between people who use this app, through their Drime accounts
/// (`App/Sharing`). Replaces HomeRoll's "Partner" screen, which needed several users on one Immich server.
struct SharedLibraryView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false
    @State private var shared = SharedAlbums.shared

    var body: some View {
        NavigationStack {
            List {
                if DrimeAPI.shared.isConnected { albums } else {
                    Text(SharingError.notConnected.localizedDescription).foregroundStyle(.secondary)
                }
            }
            .navigationTitle(String(localized: "Shared Albums"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(String(localized: "Fertig")) { dismiss() } } }
            .refreshable { await shared.refresh(force: true) }
            .sheet(isPresented: $creating) { NewSharedAlbumSheet() }
        }
        .task { await shared.refresh() }
    }

    @ViewBuilder private var albums: some View {
        Section {
            ForEach(shared.mine) { a in row(a) }
            Button { creating = true } label: { Label(String(localized: "New Shared Album"), systemImage: "person.2.badge.plus") }
        } header: { Text(String(localized: "Shared by You")) } footer: {
            Text(String(localized: "Open an album in Collections to add photos."))
        }
        Section {
            ForEach(shared.withMe) { a in row(a) }
            if shared.withMe.isEmpty {
                Text(shared.refreshing ? String(localized: "Loading …") : String(localized: "Nobody shares an album with you yet.")).foregroundStyle(.secondary)
            }
        } header: { Text(String(localized: "Shared with You")) } footer: {
            if let p = shared.problem { Text(p) }
        }
    }

    private func row(_ a: SharedAlbums.Album) -> some View {
        NavigationLink { SharedPeopleView(id: a.id) } label: {
            HStack {
                Text(a.name).lineLimit(1)
                Spacer()
                Text("\(a.rows.count)").foregroundStyle(.secondary)
            }
        }
    }
}
