import SwiftUI

/// Everything about the app itself, behind the last row of the menu: version, what is new, problems and the log, who made it.
struct AboutPage: View {
    #if APPSTORE
    @State private var tips = TipJar.shared
    #else
    @State private var update = UpdateCheck.shared
    #endif
    @State private var log: URL?
    @State private var reporting = false

    var body: some View {
        List {
            Section { header }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)

            Section {
                NavigationLink("What’s New") { WhatsNewPage() }.accessibilityIdentifier("account.news")
                // new, and not tried on many devices yet: marked as the owner marks such things
                Button { reporting = true } label: { LabeledContent("Report a Problem…") { Text("Beta") } }
                    .foregroundStyle(Color.primary)
                    .accessibilityIdentifier("about.report")
                HStack {
                    if let log {
                        ShareLink(item: log, preview: SharePreview("Fotos Log")) { Text("Share Log") }
                            .buttonStyle(.borderless).accessibilityIdentifier("account.log")
                    } else { Text("Share Log").foregroundStyle(.secondary) }
                    InfoButton(topic: .log)
                    Spacer(minLength: 0)
                }
                #if APPSTORE
                // plain text: my page and the project's on GitHub lead to donations and to other ways of installing the app
                LabeledContent("Developer") { Text(verbatim: "Saurabh Bansal") }.accessibilityIdentifier("about.author")
                #else
                if let u = AgentConfig.url(AppInfo.author) {
                    Link(destination: u) { LabeledContent("Developer") { Text(verbatim: "Saurabh Bansal").foregroundStyle(Color.secondary) } }
                        .foregroundStyle(Color.primary)
                        .accessibilityIdentifier("about.author")
                }
                #endif
                Button { Contact.write() } label: { LabeledContent("Contact") { Text(verbatim: Contact.mail).foregroundStyle(Color.secondary) } }
                    .foregroundStyle(Color.primary)
                    .accessibilityIdentifier("about.contact")
                if let u = AgentConfig.url(AppInfo.privacy) {
                    Link("Privacy Policy", destination: u).foregroundStyle(Color.primary).accessibilityIdentifier("about.privacy")
                }
                NavigationLink("Acknowledgements") { AcknowledgementsPage() }.accessibilityIdentifier("about.thanks")
            } footer: {
                Text("© 2026 Saurabh Bansal. All rights reserved. Inspired by HomeRoll, and built on parts of its code. Not affiliated with Apple or Drime.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("About Fotos").navigationBarTitleDisplayMode(.inline)
        #if APPSTORE
        .task { await tips.load() }
        #else
        .onAppear { update.check() }
        #endif
        .sheet(isPresented: $reporting) { ReportPage(kind: .problem) }
        .task { log = await ProblemReport.make().file }
    }

    /// Laid out like the head of the menu (`AccountSheet.header`): the picture 90 pt, the name 28 pt bold, below it what is smaller
    private var header: some View {
        VStack(spacing: 0) {
            Image("FotosIcon").resizable().scaledToFit().frame(width: 90, height: 90).accessibilityHidden(true)
            Text(verbatim: "Fotos").font(.system(size: 28, weight: .bold)).padding(.top, 14)
            Group {
                #if APPSTORE
                Text(verbatim: "Version \(AppInfo.version) (\(AppInfo.build))").foregroundStyle(.secondary)
                #else
                if let newer = update.newer {
                    Text(verbatim: "Version \(AppInfo.version) – \(newer.name) is available").foregroundStyle(.red)
                } else {
                    Text(verbatim: "Version \(AppInfo.version) (\(AppInfo.build))").foregroundStyle(.secondary)
                }
                #endif
            }
            .font(.subheadline).padding(.top, 5)
            buttons
                .frame(maxWidth: 420)
                .padding(.top, 20)
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 8)
    }

    #if APPSTORE
    /// Only while the App Store has the tips: a button that leads nowhere is worse than none.
    @ViewBuilder private var buttons: some View {
        if !tips.products.isEmpty {
            NavigationLink { TipPage() } label: {
                Label { Text("Support") } icon: { Image(systemName: "heart.fill").foregroundStyle(Self.green) }
                    .font(.headline).foregroundStyle(Color.primary).lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.large)
            .accessibilityIdentifier("settings.support")
        }
    }
    #else
    private var buttons: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                glass("Support", AgentConfig.donate, "settings.support") {
                    Image(systemName: "heart.fill").foregroundStyle(Self.green)
                }
                glass("GitHub", AppInfo.repo, "about.star") {
                    Image("GitHubMark").resizable().scaledToFit().frame(width: 20, height: 20)
                }
                .accessibilityLabel("Star on GitHub")
            }
        }
    }
    #endif

    /// The green of the heart on the website, there also in two shades: #1A8A34 on white, #58D271 on black
    private static let green = Color(uiColor: UIColor { t in
        t.userInterfaceStyle == .dark ? UIColor(red: 88 / 255, green: 210 / 255, blue: 113 / 255, alpha: 1)
                                      : UIColor(red: 26 / 255, green: 138 / 255, blue: 52 / 255, alpha: 1)
    })

    #if !APPSTORE
    /// One of the two buttons in a row, in the system's glass
    @ViewBuilder private func glass(_ title: LocalizedStringKey, _ address: String, _ id: String, @ViewBuilder icon: () -> some View) -> some View {
        if let u = AgentConfig.url(address) {
            Link(destination: u) {
                Label { Text(title) } icon: { icon() }
                    .font(.headline).foregroundStyle(Color.primary).lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.large)
            .accessibilityIdentifier(id)
        }
    }
    #endif
}
