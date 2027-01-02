import SwiftUI

/// A provider's logo on a tile, as app icons stand in a list
struct CloudLogo: View {
    let provider: CloudProvider
    @ScaledMetric(relativeTo: .body) private var side = 40.0

    var body: some View {
        Group {
            if let logo = UIImage(named: provider.logo) {
                // on white, as the companies ask, in either look
                Image(uiImage: logo).resizable().scaledToFit().padding(side * 0.18).frame(width: side, height: side).background(.white)
            } else {
                Image(systemName: provider.symbol).font(.system(size: side * 0.44)).foregroundStyle(.tint)
                    .frame(width: side, height: side).background(Color.raised)
            }
        }
        .clipShape(.rect(cornerRadius: side * 0.24))
        .accessibilityHidden(true)
    }
}

/// The providers as rows of a list, each with its logo, its name and how it stands
struct CloudList: View {
    /// A provider that can be connected was tapped
    let open: (CloudProvider) -> Void

    var body: some View {
        Section {
            ForEach(CloudProvider.listed) { provider in
                Button { open(provider) } label: { CloudRow(provider: provider) }
                    .disabled(!provider.isAvailable)
                    .accessibilityIdentifier("cloud.\(provider.rawValue)")
            }
        }
    }
}

private struct CloudRow: View {
    let provider: CloudProvider
    @State private var drime = DrimeConnection.shared

    private var connected: Bool { provider == .drime && drime.shownAsConnected }
    private var state: String {
        guard provider.isAvailable else { return "Not available yet" }
        if connected { return drime.email ?? "Connected" }
        return drime.needsReconnect ? "Sign in again" : "Tap to connect"
    }

    var body: some View {
        HStack(spacing: 14) {
            CloudLogo(provider: provider)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: provider.name).foregroundStyle(Color.primary)
                Text(verbatim: state).font(.footnote).foregroundStyle(Color.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if connected {
                Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(.green).accessibilityLabel("Connected")
            } else if provider.isAvailable {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .opacity(provider.isAvailable ? 1 : 0.4)
        .contentShape(.rect)
    }
}

/// Connects Drime, then goes back to where it came from
struct ConnectDrimePage: View {
    var connected: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SetupPage(art: .symbol(CloudProvider.drime.symbol), title: "Connect Drime", message: "Your photos are backed up to your own Drime.",
                  titleID: "connect.title") {
            Section { DrimeConnectForm { connected(); dismiss() } }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
        } answers: {
            EmptyView()
        }
        .navigationBarTitleDisplayMode(.inline)
    }
}
