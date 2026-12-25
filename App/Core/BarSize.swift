import SwiftUI

/// Measures of the bars the app draws itself, taken from Photos (iOS 26). The system's own bars have them anyway, so
/// every bar in the app looks alike. `.buttonStyle(.glass)` adds 7 pt around a label: `inTop` and `inBottom` are the labels.
enum BarSize {
    /// Buttons at the top: 44 pt high, symbols as in a navigation bar
    static let top: CGFloat = 44
    static let inTop: CGFloat = 30
    /// Buttons at the bottom: 48 pt circles, 28 pt from the sides and from the bottom edge of the screen
    static let bottom: CGFloat = 48
    static let inBottom: CGFloat = 34
    static let side: CGFloat = 28
    /// A round `.glass` button takes 5 pt more room on each side than its circle
    static let slack: CGFloat = 5
    /// Padding above the safe area that puts a bar there (an iPhone with a Home button has none: 10 pt above the edge)
    @MainActor static var below: CGFloat { AppWindow.safeBottom == 0 ? 10 : side - AppWindow.safeBottom }
    static let symbol = Font.system(size: 22, weight: .medium)
    static let topSymbol = Font.system(size: 21, weight: .medium)
}
