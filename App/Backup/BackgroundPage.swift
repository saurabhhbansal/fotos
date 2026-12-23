import SwiftUI

/// What runs while the app is closed: the switches, whether iOS plays along, and what really happened lately.
struct BackgroundPage: View {
    @State private var work = LongWork.shared
    @State private var history = BackgroundHistory.shared
    @State private var notify = Notices.enabled
    @State private var refused = false
    @State private var refresh = UIApplication.shared.backgroundRefreshStatus
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    var body: some View {
        @Bindable var work = work
        List {
            Section("Now") { NowRow() }
            Section {
                Toggle("Continue in Background", isOn: $work.enabled).accessibilityIdentifier("background.continue")
                Toggle("Notifications", isOn: $notify).accessibilityIdentifier("background.notify")
            } footer: {
                Text("A backup or hiding many photos goes on when you leave the app, with its progress on the Lock Screen. You are notified when it is finished or needs you.")
            }
            Section {
                LabeledContent("Background App Refresh", value: refresh == .available ? String(localized: "On") : String(localized: "Off"))
                LabeledContent("Low Power Mode", value: lowPower ? String(localized: "On") : String(localized: "Off"))
                LabeledContent("Continue in Background", value: work.works.map { $0 ? String(localized: "Works") : String(localized: "Refused by iOS") } ?? String(localized: "Not Used Yet"))
                if refresh != .available {
                    Button("Open Settings") { if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) } }
                }
            } header: { Text("On This iPhone") } footer: {
                Text("iOS decides when an app may work in the background: often at night, on Wi-Fi and on the charger, and more often for apps you open every day. Don’t swipe the app away in the app switcher, that stops everything until you open it again.")
            }
            Section("Lately in the Background") {
                if history.entries.isEmpty { Text("Nothing yet").foregroundStyle(.secondary) }
                ForEach(history.entries.prefix(15)) { e in
                    LabeledContent {
                        Text(e.date, format: .dateTime.day().month().hour().minute())
                    } label: {
                        Text(e.title)
                        Text(e.result)
                    }
                }
            }
        }
        .navigationTitle("Background Activity")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refresh = UIApplication.shared.backgroundRefreshStatus; lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onChange(of: notify) { _, on in
            guard on != Notices.enabled else { return }
            Task {
                let ok = await Notices.set(on)
                if on, !ok { notify = false; refused = true }
            }
        }
        .alert("Notifications Are Off", isPresented: $refused) {
            Button("Open Settings") { if let u = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(u) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Allow them for this app in Settings.") }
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
