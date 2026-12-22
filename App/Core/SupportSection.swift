import SwiftUI

/// One quiet row at the very end of the settings. Only there once an address is set; it unlocks nothing.
struct SupportSection: View {
    var body: some View {
        if let u = AgentConfig.url(AgentConfig.donate) {
            Section {
                Link("Support the Developer", destination: u)
                    .accessibilityIdentifier("settings.support")
            } footer: {
                Text("A donation is voluntary and doesn’t unlock anything.")
            }
        }
    }
}
