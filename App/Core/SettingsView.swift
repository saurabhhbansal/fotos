import SwiftUI

/// The settings on their own, where Hidden sends people to. Like the account sheet in Photos: no title, a floating glass ✕, large
/// detent only.
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form { ViewOptionsSection() }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() } }
                }
        }
        .presentationDetents([.large])
    }
}

/// The same as a page of the menu behind the profile picture
struct ViewOptionsPage: View {
    var body: some View {
        List { ViewOptionsSection(titled: false) }
            .listStyle(.insetGrouped)
            .navigationTitle("View Options")
            .navigationBarTitleDisplayMode(.inline)
    }
}

/// Look and playback in one short section: the same switches as in the library's menu.
struct ViewOptionsSection: View {
    var titled = true
    @Environment(AppModel.self) private var app

    var body: some View {
        let app = Bindable(app)
        Section {
            Picker("Appearance", selection: app.look) {
                ForEach(AppLook.allCases) { look in Text(look.name) }
            }
            .accessibilityIdentifier("view.theme")
            InfoToggle(title: "Autoplay Videos & Live Photos", topic: .autoplay, id: "view.autoplay", isOn: app.autoplay)
            InfoToggle(title: "Always Show Original (HDR)", topic: .original, id: "view.original", isOn: app.alwaysOriginal)
        } header: {
            if titled { Text("View Options") }
        }
    }
}
