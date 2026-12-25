import SwiftUI

/// What is running, and what really happened lately while the app was closed. The switches are on `BackupPage`.
struct BackgroundPage: View {
    @State private var history = BackgroundHistory.shared

    var body: some View {
        List {
            Section("Now") { NowRow() }
            Section("Lately in the Background") {
                if history.entries.isEmpty { Text("Nothing yet").foregroundStyle(.secondary) }
                ForEach(history.entries.prefix(10)) { e in
                    LabeledContent {
                        Text(e.date, format: .dateTime.day().month().hour().minute())
                    } label: {
                        Text(e.title)
                        Text(e.result)
                    }
                }
            }
        }
        .navigationTitle("Recent Activity")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct NowRow: View {
    var body: some View {
        if let l = WorkStatus.current {
            VStack(alignment: .leading, spacing: 6) {
                Label(l.title, systemImage: l.symbol)
                if let f = l.fraction { ProgressView(value: min(max(f, 0), 1)) }
            }
        } else { Label("Nothing is running", systemImage: "checkmark.circle").foregroundStyle(.secondary) }
    }
}

private extension BackgroundHistory.Entry {
    var title: String {
        switch BackgroundHistory.Kind(rawValue: kind) {
        case .refresh: String(localized: "Short Wake-Up")
        case .night: String(localized: "Long Run")
        case .continued: String(localized: "Continued After Leaving")
        case .delivered: String(localized: "Sent by iOS")
        case .stopped: String(localized: "Stopped by iOS")
        case nil: kind
        }
    }
    var result: String {
        let n = saved ?? 0, items = n > 0 ? String(localized: "\(n) items") : String(localized: "Nothing new")
        guard let s = seconds, s > 0 else { return items }
        return items + " · " + Duration.seconds(s).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 1))
    }
}
