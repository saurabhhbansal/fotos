import SwiftUI

/// A question before the app uses data for something new: what is used for what, where it goes, and two answers of the same size.
/// Without an answer nothing happens, and the page can't be swiped away: that would be no answer.
struct ConsentPage<Extra: View>: View {
    let icon: String
    let title: String
    let points: [InfoTopic.Point]
    var yes = "Allow", no = "Don’t Allow"
    /// Start of the identifiers: `<id>.yes`, `<id>.no`
    let id: String
    let answer: (Bool) -> Void
    @ViewBuilder var extra: Extra
    @ScaledMetric(relativeTo: .headline) private var column = 40.0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Image(systemName: icon).font(.system(size: 44)).foregroundStyle(.tint).accessibilityHidden(true)
                Text(verbatim: L(title)).font(.title2.bold()).accessibilityAddTraits(.isHeader).accessibilityIdentifier("\(id).title")
                ForEach(points, id: \.self) { p in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: UIDevice.current.userInterfaceIdiom == .pad ? p.symbol.replacing("iphone", with: "ipad") : p.symbol)
                            .font(.title3).foregroundStyle(.tint).frame(width: column).accessibilityHidden(true)
                        Text(verbatim: L(p.text)).font(.body).fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
                extra
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 30).padding(.top, 40).padding(.bottom, 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaBar(edge: .bottom) {
            VStack(spacing: 10) {
                Button { answer(true) } label: { Text(verbatim: L(yes)).font(.headline).frame(maxWidth: .infinity, minHeight: 38) }
                    .buttonStyle(.glassProminent).accessibilityIdentifier("\(id).yes")
                Button { answer(false) } label: { Text(verbatim: L(no)).font(.headline).frame(maxWidth: .infinity, minHeight: 38) }
                    .buttonStyle(.glass).accessibilityIdentifier("\(id).no")
            }
            .buttonBorderShape(.capsule)
            .padding(.horizontal, 30).padding(.bottom, 4)
        }
        .presentationDetents([.large])
        .interactiveDismissDisabled()
    }
}

extension ConsentPage where Extra == EmptyView {
    init(icon: String, title: String, points: [InfoTopic.Point], yes: String = "Allow", no: String = "Don’t Allow", id: String, answer: @escaping (Bool) -> Void) {
        self.init(icon: icon, title: title, points: points, yes: yes, no: no, id: id, answer: answer) { EmptyView() }
    }
}
