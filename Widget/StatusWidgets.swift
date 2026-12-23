import ActivityKit
import SwiftUI
import WidgetKit

struct GlanceEntry: TimelineEntry {
    let date: Date
    let glance: BackupGlance?
}

struct GlanceProvider: TimelineProvider {
    private static let sample = BackupGlance(state: .upToDate, title: String(localized: "Up to Date"), detail: "", left: 0, lastRun: Date(), saved: 1234)
    func placeholder(in context: Context) -> GlanceEntry { GlanceEntry(date: Date(), glance: Self.sample) }
    func getSnapshot(in context: Context, completion: @escaping (GlanceEntry) -> Void) {
        completion(GlanceEntry(date: Date(), glance: context.isPreview ? Self.sample : BackupGlance.load()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<GlanceEntry>) -> Void) {
        let now = Date(), g = BackupGlance.load()
        var entries = [GlanceEntry(date: now, glance: g)]
        // "Backing up" is only true while the app says so again and again: without news it is what is left that counts
        if var later = g, later.state == .working {
            later.state = (later.left ?? 0) > 0 ? .waiting : .upToDate
            later.title = (later.left ?? 0) > 0 ? String(localized: "\(later.left ?? 0) to Back Up") : String(localized: "Up to Date")
            later.detail = (later.left ?? 0) > 0 ? String(localized: "Open the app to continue") : ""
            entries.append(GlanceEntry(date: now.addingTimeInterval(15 * 60), glance: later))
        }
        completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(3600))))
    }
}

/// "Up to Date · 4,839 in Drime" on the Home Screen, the Lock Screen and in StandBy.
struct BackupWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "backup", provider: GlanceProvider()) { BackupWidgetView(entry: $0) }
            .configurationDisplayName(String(localized: "Backup"))
            .description(String(localized: "Whether your photos are safe in Drime."))
            .supportedFamilies([.systemSmall, .accessoryRectangular, .accessoryCircular, .accessoryInline])
    }
}

private struct BackupWidgetView: View {
    let entry: GlanceEntry
    @Environment(\.widgetFamily) private var family
    private var g: BackupGlance { entry.glance ?? BackupGlance(state: .off, title: String(localized: "Open the App"), detail: String(localized: "to see your backup here")) }

    private var symbol: String {
        switch g.state {
        case .upToDate: "checkmark.icloud.fill"
        case .working: "arrow.up.circle.fill"
        case .waiting: "clock.fill"
        case .paused: "pause.circle.fill"
        case .problem: "exclamationmark.triangle.fill"
        case .off: "icloud.slash.fill"
        }
    }
    private var color: Color {
        switch g.state {
        case .upToDate: .green
        case .working: .blue
        case .waiting, .problem: .orange
        case .paused, .off: .gray
        }
    }

    var body: some View {
        Group {
            switch family {
            case .accessoryInline: Label(g.title, systemImage: symbol)
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    VStack(spacing: 0) {
                        Image(systemName: symbol).font(.system(size: 20, weight: .semibold))
                        if let n = g.left, n > 0 { Text(n, format: .number.notation(.compactName)).font(.caption2.weight(.semibold)) }
                    }
                }
                .accessibilityLabel(g.title)
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 1) {
                    Label(g.title, systemImage: symbol).font(.headline).lineLimit(1)
                    if !g.detail.isEmpty { Text(g.detail).font(.caption).lineLimit(2) }
                    else if let d = g.lastRun { Text("Checked \(d, style: .relative) ago").font(.caption).lineLimit(1) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            default:
                VStack(alignment: .leading, spacing: 4) {
                    Image(systemName: symbol).font(.system(size: 34, weight: .medium)).foregroundStyle(color)
                    Spacer(minLength: 0)
                    Text(g.title).font(.headline).lineLimit(2).minimumScaleFactor(0.8)
                    if !g.detail.isEmpty { Text(g.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                    else if let n = g.saved, n > 0 { Text("\(n) in Drime").font(.caption).foregroundStyle(.secondary) }
                    if let d = g.lastRun { Text("Checked \(d, style: .relative) ago").font(.caption2).foregroundStyle(.tertiary).lineLimit(1) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .containerBackground(.background, for: .widget)
        .widgetURL(URL(string: "homeroll://backup/status"))
    }
}

/// Lock Screen and Dynamic Island while the app works on something longer.
struct WorkLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WorkAttributes.self) { c in
            HStack(spacing: 14) {
                Image(systemName: c.symbol).font(.system(size: 26, weight: .semibold)).foregroundStyle(c.tint).frame(width: 34)
                VStack(alignment: .leading, spacing: 4) {
                    Text(c.state.title).font(.headline).lineLimit(1)
                    if !c.detail.isEmpty { Text(c.detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(2) }
                    if let f = c.state.fraction { ProgressView(value: min(max(f, 0), 1)).tint(c.tint) }
                }
            }
            .padding(16)
            .widgetURL(URL(string: "homeroll://backup/status"))
        } dynamicIsland: { c in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: c.symbol).font(.title2.weight(.semibold)).foregroundStyle(c.tint).padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(c.state.title).font(.headline).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        if let f = c.state.fraction { ProgressView(value: min(max(f, 0), 1)).tint(c.tint) }
                        if !c.detail.isEmpty { Text(c.detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(2) }
                    }
                }
            } compactLeading: {
                Image(systemName: c.symbol).foregroundStyle(c.tint)
            } compactTrailing: {
                if let f = c.state.fraction { Text(f, format: .percent.precision(.fractionLength(0))).monospacedDigit() }
            } minimal: {
                Image(systemName: c.symbol).foregroundStyle(c.tint)
            }
            .widgetURL(URL(string: "homeroll://backup/status"))
        }
    }
}

private extension ActivityViewContext<WorkAttributes> {
    /// iOS has stopped the app without a word: no progress is claimed any more
    var held: Bool { state.paused || isStale }
    var symbol: String { held ? "pause.circle.fill" : state.symbol }
    var tint: Color { held ? .orange : .blue }
    var detail: String { held && !state.paused ? String(localized: "Open the app to continue") : state.detail }
}
