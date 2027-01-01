#if !APPSTORE      // there Apple brings the updates
import SwiftUI

/// Is there a newer version? Asks GitHub when the app is opened, without any data about the person or the iPhone. A finished
/// version hears of finished versions only, a beta of both. `AppUpdate` brings it in, if the owner wants that.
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
            let all = AppRelease.decode(d), found = AppRelease.newest(all, betas: AppInfo.beta != nil)
            UserDefaults.standard.set(found?.tag, forKey: Self.key)
            take(found)
            AppUpdate.shared.found(newer == nil ? nil : AppRelease.file(all, betas: AppInfo.beta != nil, from: AppInfo.repo))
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
    @State private var check = UpdateCheck.shared
    @State private var update = AppUpdate.shared

    private var line: String {
        switch update.phase {
        case .ready: "Ready to install. Everything in Fotos stays."
        case .downloading(let p): "Downloading… \(p.formatted(.percent.precision(.fractionLength(0))))"
        case .preparing: "Preparing…"
        default: "Install it over this version, everything stays."
        }
    }

    var body: some View {
        if let v = check.newer {
            Section {
                NavigationLink { UpdatePage() } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.down.circle.fill").font(.title).symbolRenderingMode(.palette).foregroundStyle(.white, .red)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: "Fotos \(v.name) Is Available").font(.headline).foregroundStyle(Color.primary)
                            Text(verbatim: line).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("account.update")
            }
        }
    }
}
#endif
