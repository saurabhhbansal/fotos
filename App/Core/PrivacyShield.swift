import UIKit

/// Covers the whole app while it is not in front and Hidden or Recently Deleted is unlocked: the app switcher keeps a
/// picture of the last screen. A window of its own lies above everything – the photo viewer, slideshow, editor and
/// sheets are presented above the album's page, so a cover drawn by the page (`LockGate`) does not reach them.
@MainActor
enum PrivacyShield {
    private static var window: UIWindow?

    static func show() {
        guard window == nil,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert + 1
        w.isUserInteractionEnabled = false
        let c = UIViewController()
        c.view.backgroundColor = .systemBackground
        w.rootViewController = c
        w.isHidden = false          // never the key window: the keyboard and Face ID stay where they are
        window = w
    }

    static func hide() {
        window?.isHidden = true
        window = nil
    }
}
