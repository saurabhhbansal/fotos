import UIKit

/// The haptics Apple's Photos plays, in one place. The generators are kept (and re-armed after each use), so the
/// first tap after opening a screen is as prompt as the next ones. iOS itself honours Settings → Sounds & Haptics.
@MainActor
enum Haptics {
    private static let select = UISelectionFeedbackGenerator()
    private static let lightTap = UIImpactFeedbackGenerator(style: .light)
    private static let mediumTap = UIImpactFeedbackGenerator(style: .medium)
    private static let softTap = UIImpactFeedbackGenerator(style: .soft)
    private static let rigidTap = UIImpactFeedbackGenerator(style: .rigid)
    private static let notify = UINotificationFeedbackGenerator()

    /// A value changed under the finger: another segment, tab, day, tile or filmstrip frame.
    static func selection() { select.selectionChanged(); select.prepare() }
    /// A small action took effect: favourite, pin, toggle in the viewer.
    static func light() { lightTap.impactOccurred(); lightTap.prepare() }
    /// Something was picked up or opened by holding: context menu, drag, reorder, Live Photo.
    static func medium() { mediumTap.impactOccurred(); mediumTap.prepare() }
    /// A gentle stop: end of a zoom, a sheet snapping into place.
    static func soft() { softTap.impactOccurred(); softTap.prepare() }
    /// A hard stop: a slider at its zero mark, the end of a trim handle.
    static func rigid() { rigidTap.impactOccurred(); rigidTap.prepare() }
    static func success() { notify.notificationOccurred(.success) }
    static func warning() { notify.notificationOccurred(.warning) }
    static func error() { notify.notificationOccurred(.error) }
}
