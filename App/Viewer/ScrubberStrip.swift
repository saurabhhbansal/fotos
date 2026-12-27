import SwiftUI
import UIKit

/// Browse adjacent assets. The independent playback slider handles seeking within a video.
struct ScrubberStrip: UIViewRepresentable {
    let assets: [Asset]
    @Binding var selection: String
    /// Wischt der Nutzer gerade durch die Fotoliste (dann keine teure Arbeit je Foto)?
    var onScrubbing: (Bool) -> Void = { _ in }

    func makeUIView(context: Context) -> ScrubberView {
        let v = ScrubberView()
        v.onSelect = { id in if selection != id { selection = id } }
        v.onScrubbing = onScrubbing
        return v
    }

    func updateUIView(_ v: ScrubberView, context: Context) {
        v.onSelect = { id in if selection != id { selection = id } }
        v.onScrubbing = onScrubbing
        v.update(assets: assets, selection: selection)
    }
}

final class ScrubberView: UIView, UIScrollViewDelegate {
    var onSelect: (String) -> Void = { _ in }
    var onScrubbing: (Bool) -> Void = { _ in }

    private enum Mode { case settled, library }
    private var mode = Mode.settled

    private let scroll = UIScrollView()
    private var pool: [Int: SlitView] = [:]
    private var spare: [SlitView] = []

    private var assets: [Asset] = []
    private var index = 0                // aktuelles Foto
    private var expanded: Int?          // breit gezeigtes Foto (in Ruhe = index)

    // Maße wie Fotos (iOS 26, gemessen): Streifen 20 × 30 pt, 3 pt Abstand, Ecken 3 pt
    private let height: CGFloat = 30
    private let slit: CGFloat = 20
    private let gap: CGFloat = 3
    private let pad: CGFloat = 9.7           // 12.7 pt to its neighbours
    private var pitch: CGFloat { slit + gap }

    override init(frame: CGRect) {
        super.init(frame: frame)
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true
        scroll.decelerationRate = .normal
        scroll.delegate = self
        scroll.clipsToBounds = false
        addSubview(scroll)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap(_:))))
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Geometrie

    private var expandedWidth: CGFloat {
        guard let e = expanded, assets.indices.contains(e) else { return slit }
        let a = assets[e]
        return max(height * 0.75, min(height * 1.6, height * CGFloat(a.ratio)))
    }
    /// Mehrbreite durch das breite Foto (inkl. Rand links/rechts)
    private var extra: CGFloat { expanded == nil ? 0 : expandedWidth + 2 * pad - slit }

    private func minX(_ i: Int) -> CGFloat {
        guard let e = expanded else { return CGFloat(i) * pitch }
        if i < e { return CGFloat(i) * pitch }
        if i == e { return CGFloat(i) * pitch + pad }
        return CGFloat(i) * pitch + extra
    }
    private func width(_ i: Int) -> CGFloat { i == expanded ? expandedWidth : slit }
    private func center(_ i: Int) -> CGFloat { minX(i) + width(i) / 2 }

    /// Foto unter der Stelle x (Inhaltskoordinate)
    private func item(at x: CGFloat) -> Int {
        guard !assets.isEmpty else { return 0 }
        var i: Int
        if let e = expanded {
            let start = CGFloat(e) * pitch, end = start + expandedWidth + 2 * pad
            if x < start { i = Int(((x + gap / 2) / pitch).rounded(.down)) }
            else if x <= end { i = e }
            else { i = e + 1 + Int(((x - end - gap / 2) / pitch).rounded(.down)) }
        } else {
            i = Int(((x + gap / 2) / pitch).rounded(.down))
        }
        return max(0, min(assets.count - 1, i))
    }
    /// Inhaltskoordinate unter der Bildschirmmitte
    private var focus: CGFloat { scroll.contentOffset.x + scroll.bounds.width / 2 }
    private func offset(centering x: CGFloat) -> CGFloat { x - scroll.bounds.width / 2 }

    // MARK: Aufbau

    override func layoutSubviews() {
        super.layoutSubviews()
        let old = scroll.frame
        scroll.frame = bounds
        if old.width != bounds.width {
            scroll.contentInset = UIEdgeInsets(top: 0, left: bounds.width / 2, bottom: 0, right: bounds.width / 2)
            relayout(keep: false)
        }
    }

    func update(assets new: [Asset], selection: String) {
        let changed = new.count != assets.count || new.first?.id != assets.first?.id || new.last?.id != assets.last?.id
        assets = new
        guard let i = assets.firstIndex(where: { $0.id == selection }) else { return }
        if changed { pool.values.forEach { $0.removeFromSuperview(); spare.append($0) }; pool.removeAll() }
        let selectionChanged = i != index
        index = i
        switch mode {
        case .library: break
        case .settled:
            if selectionChanged || changed || expanded != i {
                // von außen gewechselt (Wischen im großen Bild, Tippen): breit machen und zur Mitte gleiten
                expanded = i
                relayout(keep: false, animated: !changed && window != nil)
            } else {
                tileVisible()
            }
        }
    }

    /// Inhalt neu vermessen; `keep`: das Foto unter der Mitte bleibt dort (Wechsel breit ↔ schmal beim Ziehen).
    private func relayout(keep: Bool, animated: Bool = false) {
        guard !assets.isEmpty, scroll.bounds.width > 0 else { return }
        scroll.contentSize = CGSize(width: CGFloat(assets.count) * pitch - gap + extra, height: height)
        let target = center(index)
        let apply = {
            self.scroll.contentOffset = CGPoint(x: self.offset(centering: target), y: 0)
            self.tileVisible(force: true)
        }
        if animated { UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState], animations: apply) }
        else { apply() }
        _ = keep
    }

    /// Nur die sichtbaren Streifen anlegen bzw. wiederverwenden.
    private func tileVisible(force: Bool = false) {
        guard !assets.isEmpty else { return }
        let visible = CGRect(x: scroll.contentOffset.x - 40, y: 0, width: scroll.bounds.width + 80, height: height)
        let first = item(at: visible.minX), last = item(at: visible.maxX)
        for (i, v) in pool where i < first || i > last {
            v.removeFromSuperview(); v.reset(); spare.append(v); pool[i] = nil
        }
        for i in first...last {
            let v = pool[i] ?? {
                let n = spare.popLast() ?? SlitView()
                scroll.addSubview(n); pool[i] = n
                n.show(assets[i])
                return n
            }()
            if v.assetID != assets[i].id { v.show(assets[i]) }
            v.frame = CGRect(x: minX(i), y: 0, width: width(i), height: height)
            _ = force
        }
    }

    // MARK: Ziehen

    func scrollViewWillBeginDragging(_ s: UIScrollView) {
        mode = .library
        onScrubbing(true)
        let i = item(at: focus)
        let within = (focus - minX(i)) / max(1, width(i))   // relative Lage im breiten Foto
        expanded = nil
        scroll.contentSize = CGSize(width: CGFloat(assets.count) * pitch - gap, height: height)
        scroll.contentOffset.x = offset(centering: minX(i) + slit * max(0, min(1, within)))
        tileVisible(force: true)
    }

    func scrollViewDidScroll(_ s: UIScrollView) {
        switch mode {
        case .settled: tileVisible()
        case .library:
            tileVisible()
            let i = item(at: focus)
            if i != index, assets.indices.contains(i) {
                index = i
                Haptics.selection()
                onSelect(assets[i].id)
            }
        }
    }

    func scrollViewWillEndDragging(_ s: UIScrollView, withVelocity v: CGPoint, targetContentOffset t: UnsafeMutablePointer<CGPoint>) {
        switch mode {
        case .library:
            // auf ein Foto einrasten (Mitte des Streifens unter der Mitte)
            let i = item(at: t.pointee.x + s.bounds.width / 2)
            t.pointee.x = offset(centering: center(i))
        case .settled: break
        }
    }

    func scrollViewDidEndDragging(_ s: UIScrollView, willDecelerate d: Bool) { if !d { settle() } }
    func scrollViewDidEndDecelerating(_ s: UIScrollView) { settle() }

    private func settle() {
        switch mode {
        case .library:
            mode = .settled
            let i = item(at: focus)
            if assets.indices.contains(i) {     // the last one may have been deleted while the strip was moving
                index = i
                onSelect(assets[i].id)
                expanded = i
                relayout(keep: false, animated: true)
            }
            onScrubbing(false)
        case .settled: break
        }
    }

    @objc private func tap(_ g: UITapGestureRecognizer) {
        let x = g.location(in: scroll).x
        let i = item(at: x)
        guard assets.indices.contains(i), i != index else { return }
        index = i
        Haptics.selection()
        onSelect(assets[i].id)
        expanded = i
        relayout(keep: false, animated: true)
    }
}

private final class SlitView: UIView {
    private let image = UIImageView()
    private(set) var assetID = ""
    private var task: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.13, alpha: 1)
        clipsToBounds = true
        layer.cornerRadius = 3
        layer.cornerCurve = .continuous
        image.contentMode = .scaleAspectFill
        image.clipsToBounds = true
        addSubview(image)
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ a: Asset) {
        task?.cancel()
        assetID = a.id
        let cache = ImageCache.shared, key = "\(a.id)-\(ImmichClient.Size.thumbnail.rawValue)"
        if let img = cache.get(key) { image.image = img; return }
        image.image = cache.placeholder(a.id)
        let id = a.id
        task = Task { [weak self] in
            let img = await cache.load(id, .thumbnail)
            guard let self, !Task.isCancelled, self.assetID == id, let img else { return }
            self.image.image = img
        }
    }

    func reset() { task?.cancel(); task = nil; assetID = ""; image.image = nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        image.frame = bounds
    }
}
