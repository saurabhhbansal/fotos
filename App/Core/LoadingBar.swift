import SwiftUI

/// A native progress view. Leave the value unset while the operation has no known total.
struct LoadingBar: View {
    var value: Double? = nil
    var total: Double = 1
    var label: String? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 8) {
            if let label { Text(label).font(.subheadline).multilineTextAlignment(.center) }
            ProgressView(value: value, total: max(1, total))
                .progressViewStyle(.linear)
                .frame(maxWidth: 260)
                .animation(reduceMotion ? nil : .linear(duration: 0.15), value: value)
        }
        .accessibilityElement(children: .combine)
    }
}
