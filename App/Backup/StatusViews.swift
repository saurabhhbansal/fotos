import SwiftUI

/// What a background job is doing right now, as the Backup & Offline page shows it.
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

/// ⓘ in a section header: the explanation opens in a popover instead of a paragraph under every section.
struct InfoButton: View {
    let topic: HelpTopic
    @State private var shown = false

    var body: some View {
        Button { shown = true } label: {
            Image(systemName: "info.circle").font(.body).imageScale(.medium)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(String(localized: "About \(topic.title)"))
        .popover(isPresented: $shown) {
            ViewThatFits(in: .vertical) {
                explanation.fixedSize(horizontal: false, vertical: true)
                ScrollView { explanation }.scrollBounceBehavior(.basedOnSize)
            }
            .frame(idealWidth: 320, maxWidth: 360)
            .presentationCompactAdaptation(.popover)
        }
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(topic.title, systemImage: topic.symbol).font(.headline)
            Text(topic.text).font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
    }
}

/// Section header with an ⓘ at its end.
struct HeaderWithInfo: View {
    let title: String
    let topic: HelpTopic
    var body: some View {
        HStack {
            Text(title)
            Spacer()
            InfoButton(topic: topic).textCase(nil)
        }
    }
}

/// The explanations of the Backup & Offline page, shown by ⓘ and together on the Help page at the bottom.
enum HelpTopic: String, CaseIterable, Identifiable {
    case status, backup, drime, storage, previews, analysis, performance
    var id: String { rawValue }

    var title: String {
        switch self {
        case .status: String(localized: "What the States Mean")
        case .backup: String(localized: "Backup")
        case .drime: "Drime"
        case .storage: String(localized: "iPhone Storage")
        case .previews: String(localized: "Offline Previews")
        case .analysis: String(localized: "On-Device Search")
        case .performance: String(localized: "Performance Log")
        }
    }
    var symbol: String {
        switch self {
        case .status: "circle.dotted.circle"
        case .backup: "icloud.and.arrow.up"
        case .drime: "externaldrive.connected.to.line.below"
        case .storage: "internaldrive"
        case .previews: "photo.stack"
        case .analysis: "sparkle.magnifyingglass"
        case .performance: "waveform.path.ecg"
        }
    }
    var text: String {
        switch self {
        case .status:
            String(localized: "Running (blue, turning): working right now – the speed and time left show once it has run for a few seconds. Waiting (orange): ready to go on, held back by something it names – Wi-Fi, the charger, Low Power Mode, or you scrolling (previews pause then so the grid stays smooth). Paused (grey): you paused it. Up to Date (green): nothing left to do. Problem (red): it stopped; the message says why.")
        case .backup:
            String(localized: "New photos and videos are backed up while the app is open, and by iOS in the background – best at night on Wi-Fi and power. A longer backup goes on when you leave the app and shows its progress on the Lock Screen (Background Activity). Low Power Mode pauses background backup. Nothing is deleted from this iPhone unless you choose Free Up Space.")
        case .drime:
            String(localized: "Photos in Drime is the space your photos and videos take there (originals, Live Photo videos and edits), not your other files in Drime. Your phone’s previews are counted separately, under Offline Previews. Backup checks Drime for existing files automatically.")
        case .storage:
            String(localized: "Optimize iPhone Storage checks in the background which originals Drime holds. Check All Eligible Items runs a fresh check using your filters. Both keep originals in Drime and ask for confirmation before removing anything from Photos. A compressed copy (≈ 2048 px, videos 720p) takes each original’s place in Photos, so Apple’s Photos and other apps’ photo pickers still show it; nothing is removed whose copy could not be made. If iCloud Photos is on, removal syncs to your other Apple devices – and with “Optimize iPhone Storage” iOS may offload the copies too: choose “Download and Keep Originals” (Settings → Photos).")
        case .previews:
            String(localized: "Previews are only needed for photos that are not on this iPhone: iOS draws the others from their originals, or from the compressed copies in Photos. Small previews fill the grid. A large preview is saved when you open a photo that is only in Drime, so it shows full screen at once the next time and without a connection. Large previews clean themselves up: the ones not seen for longest go when the limit is reached, and any whose photo is back on this iPhone. “Keep Large Previews Offline” keeps them all.")
        case .analysis:
            String(localized: "Search finds what is in your photos – things, places, text, receipts, documents, pets – using the iPhone’s Neural Engine. Nothing leaves the iPhone except a copy of the results in your Drime, so your other devices skip the work. The full library is analysed while the iPhone is charging; on battery only recent photos are. It pauses in Low Power Mode and when the iPhone is hot.")
        case .performance:
            String(localized: "The app notes when it hangs or stutters while scrolling – without photos or names. Send the log when something is slow.")
        }
    }
}

/// All explanations on one page (bottom of Backup & Offline).
struct HelpPage: View {
    var body: some View {
        List(HelpTopic.allCases) { t in
            VStack(alignment: .leading, spacing: 8) {
                Label(t.title, systemImage: t.symbol).font(.headline)
                Text(t.text).font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)
        }
        .navigationTitle(String(localized: "Help"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
