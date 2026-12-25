import SwiftUI

/// The short list of what is new, in words for everyone: Resources/whats-new.json, the newest version first. Every version
/// that is released gets an entry (scripts/check-whats-new.py looks after it); the full list is in the release's notes.
struct WhatsNew: Decodable, Identifiable {
    struct Item: Decodable, Hashable { let icon, title, text: String }
    let build: Int
    let name: String
    let items: [Item]
    var id: Int { build }

    static let all: [WhatsNew] = {
        guard let url = Bundle.main.url(forResource: "whats-new", withExtension: "json"), let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([WhatsNew].self, from: data)) ?? []
    }()

    private static let key = "whatsnew.seen"
    private static var build: Int { Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0 }

    /// What to show after an update: once per version, and not to someone who has just installed the app.
    static func afterUpdate(newHere: Bool) -> WhatsNew? {
        let seen = UserDefaults.standard.integer(forKey: key)
        guard !newHere else { markSeen(); return nil }
        #if DEBUG && targetEnvironment(simulator)
        guard ProcessInfo.processInfo.environment["HR_WHATS_NEW"] != nil else { return nil }       // not in the way of the other tests
        #endif
        guard let newest = all.first, newest.build > seen, newest.build <= build else { return nil }
        return newest
    }
    static func markSeen() { UserDefaults.standard.set(build, forKey: key) }
}

/// The page Photos shows after an update. Measured on iOS 26 (402 pt wide): 38 at the sides, the title 78.7 below the edge of
/// the sheet, texts from 96, 16 between them, the button 52 high and 38 above the bottom.
struct WhatsNewSheet: View {
    let news: WhatsNew
    @Environment(\.dismiss) private var dismiss
    @ScaledMetric(relativeTo: .title2) private var above = 78.7

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                Text("What’s New in Fotos").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("whatsnew.title")
                WhatsNewItems(items: news.items)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 38).padding(.top, above).padding(.bottom, 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom) {
            Button { dismiss() } label: { Text("Continue").font(.headline).frame(maxWidth: .infinity, minHeight: 38) }
                .buttonStyle(.glassProminent).buttonBorderShape(.capsule)
                .padding(.horizontal, 38).padding(.bottom, 4)
                .accessibilityIdentifier("whatsnew.continue")
        }
        .presentationDetents([.large])
        .onAppear { WhatsNew.markSeen() }
    }
}

struct WhatsNewItems: View {
    let items: [WhatsNew.Item]
    @ScaledMetric(relativeTo: .headline) private var symbol = 27.0
    @ScaledMetric(relativeTo: .headline) private var column = 48.0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(items, id: \.self) { item in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: item.icon).font(.system(size: symbol)).foregroundStyle(.tint)
                        .frame(width: column).padding(.top, 3).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: item.title).font(.headline)
                        Text(verbatim: item.text).font(.body).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// Behind the profile picture: the last versions, one below the other
struct WhatsNewPage: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 40) {
                ForEach(WhatsNew.all) { v in
                    VStack(alignment: .leading, spacing: 20) {
                        Text(verbatim: v.name).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        WhatsNewItems(items: v.items)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 28).padding(.vertical, 20)
        }
        .navigationTitle("What’s New").navigationBarTitleDisplayMode(.inline)
    }
}
