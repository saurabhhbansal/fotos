#if !APPSTORE      // there Apple brings the updates
import SwiftUI

/// Is there a newer version? Asks GitHub when the app is opened, without any data about the person or the iPhone. A finished
/// version hears of finished versions only, a beta of both. The app cannot install anything itself: it only says so.
@MainActor @Observable
final class UpdateCheck {
    static let shared = UpdateCheck()

    /// The newer version, until it is installed
    private(set) var newer: AppVersion?

    private static let key = "update.newest"
    @ObservationIgnored private var asked = Date.distantPast
    @ObservationIgnored private var asking = false

    private init() { take(AppVersion(UserDefaults.standard.string(forKey: Self.key) ?? "")) }

    /// Once per start, and again when the app comes back after some hours
    func check() {
        #if DEBUG && targetEnvironment(simulator)
        if let v = ProcessInfo.processInfo.environment["HR_NEWER"] { newer = AppVersion(v) }
        return
        #else
        guard !asking, Date().timeIntervalSince(asked) > 6 * 3600, let url = URL(string: AppInfo.releases) else { return }
        asking = true
        Task {
            defer { asking = false }
            var r = URLRequest(url: url, cachePolicy: .reloadRevalidatingCacheData, timeoutInterval: 20)
            r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            guard let (d, resp) = try? await URLSession.shared.data(for: r), (resp as? HTTPURLResponse)?.statusCode == 200 else { return }
            asked = Date()
            let found = AppRelease.newest(AppRelease.decode(d), betas: AppInfo.beta != nil)
            UserDefaults.standard.set(found.map { v in v.parts.map(String.init).joined(separator: ".") + (v.beta.map { "-beta.\($0)" } ?? "") }, forKey: Self.key)
            take(found)
        }
        #endif
    }

    private func take(_ found: AppVersion?) {
        guard let found, let mine = AppInfo.current, mine < found else { newer = nil; return }
        newer = found
    }
}

/// In the menu behind the profile picture, above everything else, while there is a newer version
struct UpdateBanner: View {
    @State private var update = UpdateCheck.shared
    @Environment(\.openURL) private var openURL

    var body: some View {
        if let v = update.newer {
            Section {
                Button { if let u = AgentConfig.url(AppInfo.getPage) { openURL(u) } } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.down.circle.fill").font(.title).symbolRenderingMode(.palette).foregroundStyle(.white, .red)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Update Available").font(.headline).foregroundStyle(Color.primary)
                            Text(verbatim: "Fotos \(v.name) is ready. Install it over this version, everything stays.")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("account.update")
            }
        }
    }
}
#endif
