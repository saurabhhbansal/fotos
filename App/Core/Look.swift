import SwiftUI

/// Light, dark, or whatever the device is set to. The raw values are stored.
enum AppLook: String, CaseIterable, Identifiable {
    case auto, light, dark

    static let key = "app.theme"
    static var saved: AppLook { UserDefaults.standard.string(forKey: key).flatMap(AppLook.init) ?? .auto }

    var id: Self { self }
    var name: LocalizedStringKey {
        switch self {
        case .auto: "Automatic"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
    var style: UIUserInterfaceStyle { self == .auto ? .unspecified : self == .light ? .light : .dark }
    /// nil: not decided by the app
    var scheme: ColorScheme? { ColorScheme(style) }

    /// Tells UIKit as well. `preferredColorScheme` alone does not let go of a fixed look again once "Automatic" is chosen,
    /// and pages that are open keep the old one.
    @MainActor fileprivate func reachWindows() async {
        var windows: [UIWindow] = []
        for wait in 0..<10 {
            if wait > 0 { try? await Task.sleep(for: .milliseconds(200)) }     // the first window comes a little after the start
            guard !Task.isCancelled else { return }
            windows = UIApplication.shared.connectedScenes.flatMap { ($0 as? UIWindowScene)?.windows ?? [] }
            if !windows.isEmpty { break }
        }
        for window in windows {
            window.overrideUserInterfaceStyle = style
            dress(window.rootViewController)
        }
    }
    /// A page and everything opened on top of it
    @MainActor private func dress(_ page: UIViewController?) {
        guard let page else { return }
        page.overrideUserInterfaceStyle = style
        dress(page.presentedViewController)
    }
}

extension View {
    /// The look of the whole app; belongs at its root.
    func wears(_ look: AppLook) -> some View {
        preferredColorScheme(look.scheme).task(id: look) { await look.reachWindows() }
    }
}

/// The app's surfaces, from the back to the front. They follow the look.
extension Color {
    static let page = Color(.systemBackground)
    /// Cards, fields, and tiles without a picture
    static let card = Color(.systemGray6)
    /// What lies on a card, or has to stand out from one
    static let raised = Color(.systemGray5)
    static let edge = Color(.systemGray4)
}
