import SwiftUI

/// Use a native spinner until a source reports a total. With a known fraction, keep
/// the same footprint and sweep clockwise from twelve o'clock, as in Photos.
struct LoadingIndicator: View {
    var value: Double? = nil
    var total: Double = 1
    var label: String? = nil
    var diameter: CGFloat = 38
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 8) {
            if let label { Text(label).font(.subheadline).multilineTextAlignment(.center) }
            if let value, value.isFinite, total > 0 {
                ProgressView(value: min(max(0, value), total), total: total)
                    .progressViewStyle(TransferProgressStyle(diameter: diameter))
                    .animation(reduceMotion ? nil : .linear(duration: 0.15), value: value)
            } else {
                ProgressView().progressViewStyle(.circular)
                    .controlSize(diameter > 28 ? .large : .regular)
                    .frame(width: diameter, height: diameter)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct TransferProgressStyle: ProgressViewStyle {
    let diameter: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        let fraction = configuration.fractionCompleted ?? 0
        ZStack {
            Circle().strokeBorder(lineWidth: diameter * 0.105)
            Circle().trim(from: 0, to: CGFloat(fraction))
                .stroke(lineWidth: diameter * 0.36)
                .frame(width: diameter * 0.36, height: diameter * 0.36)
                .rotationEffect(.degrees(-90))
        }
        .frame(width: diameter, height: diameter)
        .foregroundStyle(.secondary)
        .accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))
    }
}
