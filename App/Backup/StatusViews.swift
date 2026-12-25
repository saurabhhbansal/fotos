import SwiftUI

/// What a background job is doing right now, as the pages under the profile picture show it.
enum ActivityState: Equatable {
    case working(String)
    case waiting(String)
    case paused(String)
    case done(String)
    case problem(String)
    case off

    var badge: String {
        switch self {
        case .working: String(localized: "Running")
        case .waiting: String(localized: "Waiting")
        case .paused: String(localized: "Paused")
        case .done: String(localized: "Up to Date")
        case .problem: String(localized: "Problem")
        case .off: String(localized: "Off")
        }
    }
    var detail: String {
        switch self {
        case .working(let s), .waiting(let s), .paused(let s), .done(let s), .problem(let s): s
        case .off: String(localized: "Turned off")
        }
    }
    var color: Color {
        switch self {
        case .working: .blue
        case .waiting: .orange
        case .paused, .off: .gray
        case .done: .green
        case .problem: .red
        }
    }
    var symbol: String {
        switch self {
        case .working: "arrow.triangle.2.circlepath"
        case .waiting: "hourglass"
        case .paused: "pause.fill"
        case .done: "checkmark"
        case .problem: "exclamationmark"
        case .off: "minus"
        }
    }
    var isWorking: Bool { if case .working = self { true } else { false } }
}

/// One job at a glance: coloured state icon (spinning while it runs), name, state badge, why it waits or how fast it
/// goes, and a bar when the amount is known.
struct ActivityStatusRow: View {
    let title: String
    let state: ActivityState
    var progress: (done: Int, total: Int)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(state.color.opacity(0.18))
                Image(systemName: state.symbol)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(state.color)
                    .symbolEffect(.rotate, options: .repeat(.continuous), isActive: state.isWorking && !reduceMotion)
            }
            .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(title).font(.headline)
                    Spacer(minLength: 4)
                    Text(state.badge)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(state.color)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(state.color.opacity(0.15), in: .capsule)
                }
                Text(state.detail)
                    .font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let p = progress, p.total > 0 {
                    ProgressView(value: Double(min(p.done, p.total)), total: Double(p.total))
                        .tint(state.color)
                        .animation(.smooth, value: p.done)
                    Text(String(localized: "\(p.done.formatted()) of \(p.total.formatted())"))
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// Items per minute over the last minute, from counts sampled now and then.
@MainActor
final class RateMeter {
    private var samples: [(time: Date, count: Int)] = []

    func add(_ count: Int) {
        let now = Date()
        if let last = samples.last, count < last.count { samples.removeAll() }   // a new run started
        samples.append((now, count))
        samples.removeAll { now.timeIntervalSince($0.time) > 60 }
    }

    /// nil until there are ≥ 10 s of samples.
    var perMinute: Int? {
        guard let first = samples.first, let last = samples.last else { return nil }
        let dt = last.time.timeIntervalSince(first.time)
        guard dt >= 10 else { return nil }
        return Int((Double(last.count - first.count) / dt * 60).rounded())
    }

    /// "42 per minute · about 5 min left", or "Slowed down" when nothing moved for a while.
    func describe(remaining: Int) -> String? {
        guard let r = perMinute else { return nil }
        if r <= 0 { return String(localized: "No progress in the last minute") }
        let minutes = Int((Double(remaining) / Double(r)).rounded(.up))
        let left = minutes < 1 ? String(localized: "less than a minute left")
            : minutes < 120 ? String(localized: "about \(minutes) min left")
            : String(localized: "about \((minutes + 30) / 60) h left")
        return String(localized: "\(r.formatted()) per minute · \(left)")
    }
}
