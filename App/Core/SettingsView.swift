import SwiftUI
import UIKit

/// Einstellungen der App (Mediathek-Menü → „Einstellungen“). Dieselben Abschnitte stehen auch im Konto-Bogen der
/// Sammlungen (AccountSheet). Bisher: Erscheinungsbild – Automatisch (wie das iPhone), Hell oder Dunkel – und
/// Darstellungsoptionen; gilt sofort für die ganze App.
/// Like the account sheet in Photos: no title, a floating glass ✕, large detent only.
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ViewOptionsSection()
                SupportSection()
            }
            .listStyle(.insetGrouped)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() } }
            }
        }
        .presentationDetents([.large])
    }
}

/// Look and playback in one short section (also in the account sheet): the same switches as in the library's menu.
struct ViewOptionsSection: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        Section(String(localized: "Darstellungsoptionen")) {
            Picker(String(localized: "Erscheinungsbild", table: "Theme"), selection: $app.theme) {
                ForEach(AppTheme.allCases) { Text($0.title).tag($0) }
            }
            .accessibilityIdentifier("view.theme")
            Toggle(String(localized: "Videos & Live Photos automatisch abspielen"), isOn: $app.autoplay)
                .accessibilityIdentifier("view.autoplay")
            Toggle(String(localized: "Original immer anzeigen (HDR)"), isOn: $app.alwaysOriginal)
        }
    }
}
