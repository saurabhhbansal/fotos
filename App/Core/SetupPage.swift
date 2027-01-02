import SwiftUI

/// The picture on top of a `SetupPage`: a symbol, one of the app's images, or a cloud's mark
enum SetupArt { case symbol(String), image(String), cloud(CloudProvider) }

/// A page that is seen once or rarely (the first start, a question, something that happened): what it is about in the middle on
/// top, below it rows in the cards of the settings, and the answers at the bottom, where they stay while the rows scroll.
struct SetupPage<Rows: View, Answers: View>: View {
    let art: SetupArt
    let title: String
    var message: String? = nil
    /// Accessibility identifier of the title
    let titleID: String
    @ViewBuilder var rows: Rows
    @ViewBuilder var answers: Answers

    var body: some View {
        List {
            Section { SetupHeader(art: art, title: title, message: message, titleID: titleID) }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
            rows
        }
        .listStyle(.insetGrouped)
        .scrollBounceBehavior(.basedOnSize)
        // rows that scroll under the answers would show through their glass
        .scrollEdgeEffectStyle(.hard, for: .bottom)
        .safeAreaBar(edge: .bottom) {
            VStack(spacing: 10) { answers }
                .buttonBorderShape(.capsule)
                .frame(maxWidth: 420)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 30).padding(.bottom, 4)
        }
    }
}

/// The picture, the title and a sentence about it
private struct SetupHeader: View {
    let art: SetupArt
    let title: String
    let message: String?
    let titleID: String

    var body: some View {
        VStack(spacing: 14) {
            picture.accessibilityHidden(true)
            Text(verbatim: title).font(.title.bold()).accessibilityAddTraits(.isHeader).accessibilityIdentifier(titleID)
            if let message { Text(verbatim: message).font(.body).foregroundStyle(.secondary) }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 4)
    }

    @ViewBuilder private var picture: some View {
        switch art {
        case .symbol(let name): Image(systemName: name).font(.system(size: 56)).foregroundStyle(.tint).frame(height: 72)
        case .image(let name): Image(name).resizable().scaledToFit().frame(width: 90, height: 90)
        case .cloud(let provider): CloudLogo(provider: provider, size: 80)
        }
    }
}

/// One of the answers at the bottom of a `SetupPage`: the main one filled, the others in plain glass, all equally big.
struct AnswerButton: View {
    let title: String
    var prominent = true
    let action: () -> Void

    var body: some View {
        if prominent { button.buttonStyle(.glassProminent) } else { button.buttonStyle(.glass) }
    }

    private var button: some View {
        Button(action: action) { Text(verbatim: title).font(.headline).frame(maxWidth: .infinity, minHeight: 38) }
    }
}

/// A sentence with a symbol in front of it, as a row
struct PointRow: View {
    let symbol: String
    let text: String
    @ScaledMetric(relativeTo: .body) private var column = 32.0

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: UIDevice.current.userInterfaceIdiom == .pad ? symbol.replacing("iphone", with: "ipad") : symbol)
                .font(.title3).foregroundStyle(.tint).frame(width: column).accessibilityHidden(true)
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
