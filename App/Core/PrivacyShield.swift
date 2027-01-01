import UIKit

/// Covers the whole app while it is not in front and Hidden or Recently Deleted is unlocked: the app switcher keeps a
/// picture of the last screen. A window of its own lies above everything – the photo viewer, slideshow, editor and
/// sheets are presented above the album's page, so a cover drawn by the page (`LockGate`) does not reach them.
@MainActor
enum PrivacyShield {
    private static var windows: [ObjectIdentifier: UIWindow] = [:]

    static func show() {
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            let key = ObjectIdentifier(scene)
            guard windows[key] == nil else { continue }
            let w = UIWindow(windowScene: scene)
            w.windowLevel = .alert + 1
            w.isUserInteractionEnabled = false
            let c = UIViewController()
            c.view.backgroundColor = .systemBackground
            w.rootViewController = c
            w.isHidden = false          // never the key window: the keyboard and Face ID stay where they are
            windows[key] = w
        }
    }

    static func hide() {
        for w in windows.values { w.isHidden = true }
        windows.removeAll()
    }
}
