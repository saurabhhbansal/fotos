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
    /// Rows of their own below the points
    @ViewBuilder var extra: Extra

    var body: some View {
        SetupPage(art: .symbol(icon), title: L(title), titleID: "\(id).title") {
            Section {
                ForEach(points, id: \.self) { PointRow(symbol: $0.symbol, text: L($0.text)) }
            }
            extra
        } answers: {
            AnswerButton(title: L(yes)) { answer(true) }.accessibilityIdentifier("\(id).yes")
            AnswerButton(title: L(no), prominent: false) { answer(false) }.accessibilityIdentifier("\(id).no")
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
