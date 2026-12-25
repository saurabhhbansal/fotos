import SwiftUI

/// Everything about the app itself, behind the last row of the menu: version, what is new, the log, who made it.
struct AboutPage: View {
    @State private var update = UpdateCheck.shared
    @State private var log: URL?

    var body: some View {
        List {
            Section {
                VStack(spacing: 4) {
                    Text(verbatim: "Fotos").font(.system(size: 34, weight: .bold))
                    if let newer = update.newer {
                        Text(verbatim: "Version \(AppInfo.version) – \(newer.name) is available").foregroundStyle(.red)
                    } else {
                        Text(verbatim: "Version \(AppInfo.version) (\(AppInfo.build))").foregroundStyle(.secondary)
                    }
                    if let u = AgentConfig.url(AppInfo.author) {
                        Link(destination: u) { Text(verbatim: "by Saurabh Bansal") }.padding(.top, 2)
                            .accessibilityIdentifier("about.author")
                    }
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())

            Section {
                HStack(spacing: 12) {
                    big("Support", "heart.fill", .pink, AgentConfig.donate, "settings.support")
                    big("Star on GitHub", "star.fill", .yellow, AppInfo.repo, "about.star")
                }
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())

            Section {
                NavigationLink("What’s New") { WhatsNewPage() }.accessibilityIdentifier("account.news")
                HStack {
                    if let log {
                        ShareLink(item: log, preview: SharePreview("Fotos Log")) { Text("Share Log") }
                            .buttonStyle(.borderless).accessibilityIdentifier("account.log")
                    } else { Text("Share Log").foregroundStyle(.secondary) }
                    InfoButton(topic: .log)
                    Spacer(minLength: 0)
                }
            } footer: {
                Text("Free and open source (GPL-3.0). Inspired by HomeRoll, and built on parts of its code. Not affiliated with Apple or Drime.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("About Fotos").navigationBarTitleDisplayMode(.inline)
        .onAppear { update.check() }
        .task { log = await ProblemReport.make() }
    }

    /// Two of them in one row
    @ViewBuilder private func big(_ title: LocalizedStringKey, _ icon: String, _ color: Color, _ address: String, _ id: String) -> some View {
        if let u = AgentConfig.url(address) {
            Link(destination: u) {
                Label { Text(title).foregroundStyle(Color.primary) } icon: { Image(systemName: icon).foregroundStyle(color) }
                    .font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(Color(.secondarySystemGroupedBackground), in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(id)
        }
    }
}
