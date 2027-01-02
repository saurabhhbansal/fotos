import SwiftUI

/// A provider's logo on a tile, as app icons stand in a list
struct CloudLogo: View {
    let provider: CloudProvider
    @ScaledMetric private var side: CGFloat

    init(provider: CloudProvider, size: CGFloat = 40) {
        self.provider = provider
        _side = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    var body: some View {
        Group {
            if let logo = UIImage(named: provider.logo) {
                // on white, as the companies ask, in either look
                Image(uiImage: logo).resizable().scaledToFit().padding(side * 0.18).frame(width: side, height: side).background(.white)
            } else {
                Image(systemName: provider.symbol).font(.system(size: side * 0.44))
                    .foregroundStyle(provider.isAvailable ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .frame(width: side, height: side).background(Color.raised)
            }
        }
        .clipShape(.rect(cornerRadius: side * 0.24))
        .accessibilityHidden(true)
    }
}

/// The providers as rows of a list, each with its logo, its name and how it stands
struct CloudList: View {
    /// Connectable here besides Drime: the clouds the library is copied to (`Clouds`)
    var also: Set<CloudProvider> = []
    /// A provider that can be connected was tapped
    let open: (CloudProvider) -> Void

    var body: some View {
        Section {
            ForEach(CloudProvider.listed) { provider in
                // what can't be connected is no button: a disabled one would fade its logo, which the companies don't allow
                if provider.isAvailable || also.contains(provider) {
                    Button { open(provider) } label: { CloudRow(provider: provider, available: true) }.accessibilityIdentifier("cloud.\(provider.rawValue)")
                } else {
                    CloudRow(provider: provider, available: false).accessibilityElement(children: .combine).accessibilityIdentifier("cloud.\(provider.rawValue)")
                }
            }
        }
    }
}

private struct CloudRow: View {
    let provider: CloudProvider
    let available: Bool
    @State private var drime = DrimeConnection.shared
    @State private var clouds = Clouds.shared

    private var other: Clouds.Connection? { clouds.connection(provider.rawValue) }
    private var connected: Bool { provider == .drime ? drime.shownAsConnected : other != nil && other?.trouble != "signedOut" }
    private var state: String {
        guard available else { return "Not available yet" }
        if connected { return (provider == .drime ? drime.email : other?.account) ?? "Connected" }
        return (provider == .drime ? drime.needsReconnect : other != nil) ? "Sign in again" : "Tap to connect"
    }

    var body: some View {
        HStack(spacing: 14) {
            CloudLogo(provider: provider)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: provider.name).foregroundStyle(available ? Color.primary : Color.secondary)
                Text(verbatim: state).font(.footnote).foregroundStyle(available ? Color.secondary : Color(.tertiaryLabel))
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if connected {
                Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(.green).accessibilityLabel("Connected")
            } else if available {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .contentShape(.rect)
    }
}

/// Connects Drime, then goes back to where it came from
struct ConnectDrimePage: View {
    var connected: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SetupPage(art: .cloud(.drime), title: "Connect Drime", message: "Your photos are backed up to your own Drime.",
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
