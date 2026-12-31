import UIKit

/// The mark at the top right of a tile (`BackupBadge`): a crossed-out cloud, or an arrow in a ring that fills up.
final class BackupMark: UIView {
    private let symbol = UIImageView()
    private let track = CAShapeLayer(), filled = CAShapeLayer()

    var badge: BackupBadge? {
        didSet { if badge != oldValue { draw() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isHidden = true
        for (part, light) in [(track, 0.3), (filled, 1)] {
            part.fillColor = nil
            part.strokeColor = UIColor.white.withAlphaComponent(light).cgColor
            part.lineWidth = 2.5
            part.lineCap = .round
            layer.addSublayer(part)
        }
        symbol.tintColor = .white
        symbol.contentMode = .scaleAspectFit
        symbol.layer.shadowOpacity = 0.55
        symbol.layer.shadowRadius = 2
        symbol.layer.shadowOffset = .zero
        addSubview(symbol)
    }
    required init?(coder: NSCoder) { nil }

    /// The side of the mark on a tile of this width
    static func side(on width: CGFloat) -> CGFloat { width < 80 ? 17 : 20 }

    override func layoutSubviews() {
        super.layoutSubviews()
        // the circle starts at twelve o'clock
        let circle = UIBezierPath(ovalIn: bounds), turn = CGAffineTransform(translationX: bounds.midX, y: bounds.midY).rotated(by: -.pi / 2).translatedBy(x: -bounds.midX, y: -bounds.midY)
        circle.apply(turn)
        track.path = circle.cgPath
        filled.path = circle.cgPath
        placeSymbol()
    }

    private func placeSymbol() {
        // the cloud fills the mark, the arrow stands inside the ring
        let share: CGFloat = if case .sending = badge { 0.48 } else { 0.8 }
        symbol.frame = bounds.insetBy(dx: bounds.width * (1 - share) / 2, dy: bounds.height * (1 - share) / 2)
    }

    private func draw() {
        isHidden = badge == nil
        var part: Double?
        if case .sending(let p) = badge { part = p }
        track.isHidden = part == nil
        filled.isHidden = part == nil
        guard badge != nil else { return }
        symbol.image = UIImage(systemName: part == nil ? "icloud.slash" : "arrow.up")
        placeSymbol()
        CATransaction.begin()
        CATransaction.setDisableActions(true)       // tiles are used again: a ring must not run back from another photo's
        filled.strokeEnd = max(0.03, part ?? 0)     // something shows from the start
        CATransaction.commit()
    }
}
