import UIKit

extension UIViewController {
    /// The page on top of everything opened from here; one that is on its way out doesn't count.
    var inFront: UIViewController {
        guard let next = presentedViewController, !next.isBeingDismissed else { return self }
        return next.inFront
    }
}
