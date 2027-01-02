import SwiftUI
import UIKit
import UniformTypeIdentifiers
import AVFoundation

/// Zoom-Stufen der Mediathek wie Apple Fotos: 1 · 3 · 5 · Monate (15) · Jahre (23).
enum GridZoom {
    static let steps = [1, 3, 5, 15, 23]
    /// Ab hier Monat/Jahr als Kapsel, Tippen zoomt statt zu öffnen.
    static let dense = 15
    static func normalized(_ c: Int) -> Int { steps.min { abs($0 - c) < abs($1 - c) } ?? 3 }
    /// Beim Zoomen mit zwei Fingern feuert sonst der Tipp auf die Kachel unter den Fingern (Foto öffnet sich).
    @MainActor static var tapsBlockedUntil = Date.distantPast
    @MainActor static var tapsAllowed: Bool { Date() > tapsBlockedUntil }
}

/// Steuert das Raster von außen (Springen zu einem Objekt, Rahmen für den Zoom-Übergang).
@MainActor
final class GridController {
    fileprivate weak var view: GridCollectionView?
    /// Weich ans Ende (Neuestes) scrollen.
    func scrollToEnd() {
        guard let v = view, v.bounds.height > 0 else { return }
        let y = max(-v.contentInset.top, v.contentSize.height + v.contentInset.bottom - v.bounds.height)
        v.setContentOffset(v.contentOffset, animated: false)      // a fling under way would carry on afterwards
        // from years away: start a few screens before the end, so the tiles that rush past are ready
        let start = y - 6 * v.bounds.height
        if v.contentOffset.y < start { v.contentOffset.y = start }
        v.setContentOffset(CGPoint(x: 0, y: y), animated: true)
    }
    /// Springen, sobald das Raster seine Größe kennt (vorher ist scrollToItem wirkungslos).
    func scroll(to index: Int, anchor: UnitPoint) {
        guard let v = view else { return }
        v.holdsEnd = false
        v.pending = (index, anchor)
        v.setNeedsLayout()
    }
    /// Rahmen der Kachel im Raster-Ausschnitt; liegt sie außerhalb, wird sie (ohne Animation) ins Bild geholt –
    /// wie Apple: nach dem Weiterwischen in der Einzelansicht zoomt das Foto an seinen Platz zurück.
    func frame(of index: Int, reveal: Bool) -> CGRect? {
        guard let v = view else { return nil }
        v.layoutIfNeeded()   // turned a moment ago: first the tiles of the new width
        guard index < v.numberOfItems(inSection: 0),
              let f = v.collectionViewLayout.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame else { return nil }
        // a collection's header scrolls away with the photos: only the bar above it covers tiles
        let top = v.contentInset.top - v.headerHeight
        let visible = CGRect(x: 0, y: v.contentOffset.y + top + 100, width: v.bounds.width,
                             height: v.bounds.height - top - v.contentInset.bottom - 160)
        if reveal, !visible.contains(f) {
            let maxY = max(-v.contentInset.top, v.contentSize.height + v.contentInset.bottom - v.bounds.height)
            v.holdsEnd = false
            v.contentOffset.y = min(maxY, max(-v.contentInset.top, f.midY - v.bounds.height / 2))
            v.layoutIfNeeded()
        }
        return v.convert(f, to: nil)   // in the window: beside a sidebar the grid starts further right
    }
    /// The grid is as high as its window (not a sheet): photos can fly from and to its tiles.
    var fillsWindow: Bool { view.map { v in v.window?.bounds.height == v.bounds.height } ?? false }
}

/// Führt einen gemerkten Sprung erst aus, wenn Breite und Inhalt da sind.
final class GridCollectionView: UICollectionView {
    var pending: (Int, UnitPoint)?
    /// Fußzeile unter dem letzten Objekt (Mediathek: Anzahl + Backup-Stand), liegt im unteren Abstand
    var footer: UIView?
    var footerHeight: CGFloat = 0
    /// Above the first item (collections: key photo with the title), inside the top inset; grows with a pull down.
    var header: UIView?
    var headerHeight: CGFloat = 0
    /// The tiles stand: whoever shows what is at the top looks again. (A jump reports its scrolling before there are any tiles.)
    var laidOut: (() -> Void)?

    /// Where the grid stood after the last layout. Another width (turned, unfolded, sidebar, window resized) means other
    /// columns: the same offset would be thousands of photos away, so the photo in the middle stays there.
    private enum Stand { case top, end, item(Int) }
    private var stood: (width: CGFloat, stand: Stand)?
    /// The photo that was kept in place at the last change of width, and where the grid came to stand for it. A small library
    /// may end at an edge then: turned back without scrolling, it is still that photo.
    private var kept: (item: Int, y: CGFloat)?

    /// Opened at the newest photo and not touched yet: then it stays there, whatever arrives meanwhile. Heights only known
    /// once the months are loaded (one photo per row) or an inset set late left it a photo above the end, its tabs folded.
    /// Fingers, the scroll indicator, the status bar, VoiceOver and `scroll(to:)` end this.
    var holdsEnd = false { didSet { if holdsEnd { changed() } } }
    private var heldAt: CGFloat?
    /// When its photos, their heights or the insets last changed, and how often it was put back since
    private var changedAt: CFTimeInterval = 0
    private var putBack = 0
    func changed() { changedAt = CACurrentMediaTime(); putBack = 0 }
    private func holdEnd() {
        guard holdsEnd, pending == nil, bounds.width > 0, bounds.height > 0, contentSize.height > 0 else { return }
        let end = max(-contentInset.top, contentSize.height + contentInset.bottom - bounds.height)
        if let heldAt, abs(heldAt - end) >= 1 { changed() }
        heldAt = end
        let away = end - contentOffset.y
        guard abs(away) > 1 else { return }
        // UIKit moves the photos itself after a reload, also a moment later. Without any such change somebody went
        // elsewhere (the arrow keys of a keyboard).
        let since = CACurrentMediaTime() - changedAt
        guard since < 3, putBack < 200 else {
            holdsEnd = false
            Log.note("grid: left the end by \(Int(away)) pt, \(Int(since * 1000)) ms after a change, put back \(putBack)×")
            return
        }
        putBack += 1
        // not `contentOffset.y = end`: UIKit scrolls to where it wants to be for a third of a second, this ends that as well
        setContentOffset(CGPoint(x: contentOffset.x, y: end), animated: false)
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        holdsEnd = false
        return super.accessibilityScroll(direction)
    }

    private func remember() {
        guard bounds.width > 0, bounds.height > 0, let layout = collectionViewLayout as? GridLayout, contentSize.height > 0 else { return }
        let y = contentOffset.y, end = contentSize.height + contentInset.bottom - bounds.height
        if let k = kept {
            if !isTracking, !isDecelerating, abs(y - k.y) < 40 { stood = (bounds.width, .item(k.item)); return }
            kept = nil
        }
        if y <= 1 - contentInset.top { stood = (bounds.width, .top); return }
        if y >= end - 1 { stood = (bounds.width, .end); return }
        let middle = y + bounds.height / 2
        guard let row = layout.items(in: CGRect(x: 0, y: middle, width: bounds.width, height: 1)) else { stood = (bounds.width, .end); return }
        // still in the middle row: keep the photo, or it would drift with every step of a resize
        if case .item(let i)? = stood?.stand, row.contains(i) { stood = (bounds.width, .item(i)); return }
        stood = (bounds.width, .item((row.lowerBound + row.upperBound) / 2))
    }

    override func layoutSubviews() {
        var turned: Int?
        if let s = stood, bounds.width > 0, s.width != bounds.width, pending == nil {
            let n = numberOfItems(inSection: 0)
            kept = nil
            switch s.stand {
            case .top: break   // the inset follows the header by itself
            case .end: if n > 0 { pending = (n - 1, .bottom) }
            case .item(let i): if n > 0 { turned = min(i, n - 1); pending = (min(i, n - 1), .center) }
            }
        }
        super.layoutSubviews()
        defer { remember() }
        if let f = footer { f.frame = CGRect(x: 0, y: contentSize.height + 6, width: bounds.width, height: footerHeight) }
        if let h = header {
            let y = min(-headerHeight, contentOffset.y)
            let f = CGRect(x: 0, y: y, width: bounds.width, height: -y)
            if h.frame != f { h.frame = f }
        }
        defer { holdEnd(); laidOut?() }
        guard let (index, anchor) = pending, bounds.width > 0 else { return }
        let n = numberOfItems(inSection: 0)
        guard n > 0 else { return }
        pending = nil
        let pos: UICollectionView.ScrollPosition = anchor == .top ? .top : anchor == .bottom ? .bottom : .centeredVertically
        scrollToItem(at: IndexPath(item: min(index, n - 1), section: 0), at: pos, animated: false)
        kept = turned.map { ($0, contentOffset.y) }
    }
}

/// A small grid drawn by SwiftUI: `columns` on an iPhone, as many more in a wide window as the big grids show there.
struct FitGrid<Content: View>: View {
    let columns: Int
    var spacing: CGFloat = 2
    @ViewBuilder let content: () -> Content
    @State private var width = AppWindow.bounds.width

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: GridLayout.effective(columns, width: width)),
                  spacing: spacing, content: content)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

/// Raster-Layout wie Apples Kachel-Engine: rechnet nur, was sichtbar ist. (UICollectionViewFlowLayout fragt bei
/// jedem Neuladen die Größe aller 80 000 Kacheln ab – bei jedem nachkommenden Monat und jedem Zoomschritt.)
final class GridLayout: UICollectionViewLayout {
    /// The step of the zoom
    var columns = 3
    /// Some photos four times as large (`Mosaic`), at the usual step only
    var mosaic = false
    private var pattern: Mosaic? { mosaic && columns == 3 && across >= 3 ? Mosaic(cols: across, count: n) : nil }
    func isLarge(_ i: Int) -> Bool { pattern?.place(i).span == 2 }
    /// The first item that begins in the row at this height
    func top(at y: CGFloat) -> Int? {
        let all = items(in: CGRect(x: 0, y: y, width: 1, height: 1))
        guard let pattern, pitch > 0 else { return all?.lowerBound }
        return all?.first { pattern.place($0).row == Int(y / pitch) } ?? all?.lowerBound
    }
    /// The tiles across that fit the width, worked out from `columns`
    private(set) var across = 3
    /// `columns` is meant for an iPhone. Where there is more room, as many tiles stand side by side as keep about that size;
    /// one photo per row stays one.
    static func effective(_ columns: Int, width: CGFloat) -> Int {
        if columns < 2 || width <= 500 { return columns }
        // iPad: 5 across and 7 in landscape at the usual step, as in Photos; the same number beside the sidebar
        let window = AppWindow.bounds.size
        if UIDevice.current.userInterfaceIdiom == .pad, window.width >= 700, width > window.width * 0.6 {
            return max(columns, Int((CGFloat(columns) * (window.width > window.height ? 7 : 5) / 3).rounded()))
        }
        let tile = 430 / CGFloat(columns)      // on the widest iPhone
        return max(columns, Int((width / tile).rounded()))
    }
    /// Seitenverhältnis je Objekt – nur für die 1-Spalten-Stufe (Fotos in voller Breite, unterschiedlich hoch).
    var ratio: (Int) -> CGFloat = { _ in 1 }
    private var spacing: CGFloat { columns >= 5 ? 1 : 2 }   // Photos: 1 pt between tiles from 5 columns on
    private var n = 0, width: CGFloat = 0, pitch: CGFloat = 1, scale: CGFloat = 3
    private var xs: [(CGFloat, CGFloat)] = []      // Spalte → (x, Breite)
    private var tops: [CGFloat] = []               // 1 Spalte: Oberkante je Objekt, zuletzt das Ende

    private func px(_ v: CGFloat) -> CGFloat { (v * scale).rounded() / scale }

    override func prepare() {
        guard let cv = collectionView else { return }
        n = cv.numberOfSections > 0 ? cv.numberOfItems(inSection: 0) : 0
        width = cv.bounds.width
        scale = cv.traitCollection.displayScale > 0 ? cv.traitCollection.displayScale : 3
        across = Self.effective(columns, width: width)
        let c = CGFloat(across)
        // Kacheln füllen die Breite exakt (kein Restspalt rechts), Kanten auf ganze Pixel
        xs = (0..<across).map { k in
            let x0 = px(CGFloat(k) * (width + spacing) / c), x1 = px(CGFloat(k + 1) * (width + spacing) / c - spacing)
            return (x0, x1 - x0)
        }
        pitch = max(1, px((width + spacing) / c))
        if columns == 1 {
            var y: CGFloat = 0
            tops = []; tops.reserveCapacity(n + 1)
            for i in 0..<n { tops.append(y); y += px(width / max(0.3, ratio(i))) + spacing }
            tops.append(y)
        } else { tops = [] }
    }

    override var collectionViewContentSize: CGSize {
        let h = columns == 1 ? (tops.last ?? 0) : CGFloat(pattern?.rows ?? (n + across - 1) / across) * pitch
        return CGSize(width: width, height: max(0, h - spacing))
    }

    private func frame(_ i: Int) -> CGRect {
        if columns == 1, i + 1 < tops.count { return CGRect(x: 0, y: tops[i], width: width, height: tops[i + 1] - tops[i] - spacing) }
        if let p = pattern?.place(i), p.col + p.span <= xs.count {
            let last = xs[p.col + p.span - 1]
            return CGRect(x: xs[p.col].0, y: CGFloat(p.row) * pitch, width: last.0 + last.1 - xs[p.col].0, height: CGFloat(p.span) * pitch - spacing)
        }
        let place = i.quotientAndRemainder(dividingBy: across), y = CGFloat(place.quotient) * pitch
        guard xs.indices.contains(place.remainder) else { return CGRect(x: 0, y: y, width: width, height: pitch - spacing) }
        let column = xs[place.remainder]
        return CGRect(x: column.0, y: y, width: column.1, height: pitch - spacing)
    }

    private func attributes(_ i: Int) -> UICollectionViewLayoutAttributes {
        let a = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: i, section: 0))
        a.frame = frame(i)
        return a
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        items(in: rect)?.map(attributes) ?? []
    }

    /// The items whose rows reach into `rect`, worked out from the numbers alone (asked on every scrolled frame).
    func items(in rect: CGRect) -> ClosedRange<Int>? {
        guard n > 0, rect.maxY > 0 else { return nil }
        if columns == 1 {
            guard tops.count == n + 1 else { return nil }
            // erstes Objekt, das ins Rechteck reicht (binäre Suche über die Oberkanten)
            var lo = 0, hi = n - 1
            while lo < hi { let m = (lo + hi + 1) / 2; if tops[m] <= rect.minY { lo = m } else { hi = m - 1 } }
            var last = lo
            while last + 1 < n, tops[last + 1] < rect.maxY { last += 1 }
            return lo...last
        } else {
            let first = max(0, Int(rect.minY / pitch)), lastRow = max(0, Int(rect.maxY / pitch))
            if let pattern { return pattern.items(first...max(first, lastRow)) }
            let start = first * across
            return start < n ? start...max(start, min(n, (lastRow + 1) * across) - 1) : nil
        }
    }

    override func layoutAttributesForItem(at ip: IndexPath) -> UICollectionViewLayoutAttributes? {
        ip.item < n ? attributes(ip.item) : nil
    }

    override func shouldInvalidateLayout(forBoundsChange b: CGRect) -> Bool { b.width != width }

    // MARK: Photos coming and going

    /// While the change is animated: where the grid is to stand once it is done
    var staying: ((GridLayout) -> CGFloat?)?
    /// Where the tiles that go are now (the layout only knows the new places once they are gone)
    var leaving: [IndexPath: UICollectionViewLayoutAttributes] = [:]
    private var arriving: Set<IndexPath> = []

    override func targetContentOffset(forProposedContentOffset offset: CGPoint) -> CGPoint {
        guard let v = collectionView, let y = staying?(self) else { return offset }
        let top = -v.contentInset.top, end = max(top, collectionViewContentSize.height + v.contentInset.bottom - v.bounds.height)
        return CGPoint(x: offset.x, y: min(end, max(top, y)))
    }

    override func prepare(forCollectionViewUpdates updates: [UICollectionViewUpdateItem]) {
        super.prepare(forCollectionViewUpdates: updates)
        arriving = Set(updates.compactMap { $0.updateAction == .insert ? $0.indexPathAfterUpdate : nil })
    }

    override func finalizeCollectionViewUpdates() {
        super.finalizeCollectionViewUpdates()
        arriving = []; leaving = [:]
    }

    override func initialLayoutAttributesForAppearingItem(at ip: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard arriving.contains(ip) else { return super.initialLayoutAttributesForAppearingItem(at: ip) }
        return faded(attributes(ip.item))
    }

    override func finalLayoutAttributesForDisappearingItem(at ip: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard let old = leaving[ip] else { return super.finalLayoutAttributesForDisappearingItem(at: ip) }
        return faded(old)
    }

    /// A tile on its way in or out: small and clear, as in Photos
    private func faded(_ a: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        a.alpha = 0
        a.transform = CGAffineTransform(scaleX: 0.5, y: 0.5)
        a.zIndex = -1
        return a
    }
}

/// Kachel der Stufen 1/3/5: reines UIKit wie bei Apple (keine SwiftUI-Ansicht, kein Knopf, kein Kontextmenü je Kachel).
final class AssetCell: UICollectionViewCell {
    let image = UIImageView()
    private let duration = UILabel()
    private let heart = UIImageView(image: UIImage(systemName: "heart.fill"))
    private let shared = UIImageView(image: UIImage(systemName: "person.2.fill"))
    private let dim = UIView()
    private let check = UIImageView()
    private let flash = UIView()
    private let backup = BackupMark()
    /// The tiny picture of the item (MicroThumbs), below `image`: there in the first frame, whatever comes later
    private let under = CALayer()
    private(set) var id = ""
    private var asset: Asset?
    private var size: ImmichClient.Size = .thumbnail
    private var fit = false
    private var fromOther = false
    private var ticket: ImageLoader.Ticket?
    /// `image` shows the picture in the size asked for (else: nothing, or a smaller version)
    private(set) var sharp = false
    private var failures = 0
    private var retry: DispatchWorkItem?
    /// Automatisches Abspielen im Raster (Videos/Live Photos, stumm) – wie Apple in großen Zoomstufen
    private var film: QuietFilm?
    private(set) var playing = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .systemGray6
        contentView.clipsToBounds = true
        under.contentsGravity = .resizeAspectFill
        under.masksToBounds = true
        under.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        contentView.layer.addSublayer(under)
        image.clipsToBounds = true
        for b in [heart, shared] as [UIView] + [duration] {
            b.layer.shadowColor = UIColor.black.cgColor; b.layer.shadowOpacity = 0.55; b.layer.shadowRadius = 2; b.layer.shadowOffset = .zero
        }
        heart.tintColor = .white; heart.contentMode = .scaleAspectFit
        shared.tintColor = .white; shared.contentMode = .scaleAspectFit
        duration.font = .systemFont(ofSize: 12, weight: .semibold); duration.textColor = .white
        dim.backgroundColor = UIColor(white: 0, alpha: 0.25)
        flash.backgroundColor = UIColor(white: 1, alpha: 0.35)
        check.image = UIImage(systemName: "checkmark.circle.fill")?
            .applyingSymbolConfiguration(.init(pointSize: 22, weight: .semibold))?
            .applyingSymbolConfiguration(.init(paletteColors: [.white, .systemBlue]))
        check.backgroundColor = .white
        check.layer.shadowColor = UIColor.black.cgColor; check.layer.shadowOpacity = 0.4; check.layer.shadowRadius = 2; check.layer.shadowOffset = .zero
        for v in [image, dim, duration, heart, shared, check, flash, backup] { contentView.addSubview(v) }
        // by selector: goes away with the cell (a block would stay registered for good); always posted on the main thread
        NotificationCenter.default.addObserver(self, selector: #selector(readBadge), name: .backupBadgesChanged, object: nil)
        isAccessibilityElement = true
        accessibilityTraits = .image
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = contentView.bounds
        image.frame = b; dim.frame = b; flash.frame = b
        if fit, let r = asset?.ratio, r > 0 {        // whole picture in the tile: the tiny one takes its place
            let w = r >= 1 ? b.width : b.width * r, h = r >= 1 ? b.height / r : b.height
            under.frame = CGRect(x: (b.width - w) / 2, y: (b.height - h) / 2, width: w, height: h)
        } else { under.frame = b }
        film?.layer.frame = b
        duration.sizeToFit()
        duration.frame.origin = CGPoint(x: b.maxX - duration.bounds.width - 5, y: b.maxY - duration.bounds.height - 4)
        let s: CGFloat = b.width < 80 ? 10 : 12
        heart.frame = CGRect(x: 5, y: b.maxY - s - 5, width: s, height: s)
        shared.frame = CGRect(x: b.maxX - s * 1.4 - 5, y: 5, width: s * 1.4, height: s)
        let diameter: CGFloat = b.width < 100 ? 16 : 22
        check.layer.cornerRadius = diameter / 2
        check.frame = CGRect(x: b.maxX - diameter - 6, y: b.maxY - diameter - 6, width: diameter, height: diameter)
        let mark = BackupMark.side(on: b.width)
        backup.frame = CGRect(x: b.maxX - mark - 3, y: 3, width: mark, height: mark)
    }

    @objc private func readBadge() { backup.badge = BackupBadges.shared[id] }

    override func prepareForReuse() {
        super.prepareForReuse()
        // Laden abbrechen: weggescrollte Kacheln belegen sonst die Verbindungen zum Server
        stopLoading()
        stopPlayback()
        image.image = nil; under.contents = nil; id = ""; asset = nil; sharp = false
    }

    /// Stumm in Schleife abspielen (Video bzw. Live-Teil eines Live Photos), Vorschau bleibt darunter.
    func startPlayback(videoID: String) {
        guard !playing else { return }
        playing = true
        let want = id
        Task { [weak self] in
            guard let av = await MediaSource.shared.playable(videoID), let self, self.playing, self.id == want,
                  self.film == nil else { return }
            let f = QuietFilm(av)
            f.layer.frame = self.contentView.bounds
            self.contentView.layer.insertSublayer(f.layer, above: self.image.layer)
            self.film = f
        }
    }
    func stopPlayback() {
        guard playing else { return }
        film?.stop(); film = nil; playing = false
    }

    /// `later`: the grid rushes past – the small picture will do, `ensure()` fetches the sharp one when it slows down.
    func show(_ a: Asset, size: ImmichClient.Size, fit: Bool, selected: Bool?, highlighted: Bool, sharedFromOther: Bool,
              away: Bool = false, later: Bool = false) {
        let other = id != a.id || self.size != size
        if other || asset != a || self.fit != fit || fromOther != sharedFromOther {
            id = a.id; asset = a; self.size = size; self.fit = fit; fromOther = sharedFromOther
            image.contentMode = fit ? .scaleAspectFit : .scaleAspectFill
            duration.text = a.isVideo ? Fmt.duration(a.durationMs) : nil
            heart.isHidden = !a.isFavorite
            shared.isHidden = !sharedFromOther
            readBadge()
            setNeedsLayout()
        }
        update(selected: selected, highlighted: highlighted, away: away)
        if other { loadImage(later: later) } else if !later { ensure() }
    }

    // Worked out only when VoiceOver (or a test) asks: two date formats and a lookup per tile are too much while scrolling
    override var accessibilityLabel: String? {
        get {
            guard let a = asset else { return nil }
            return (a.isVideo ? String(localized: "Video, ") : String(localized: "Foto, ")) + Fmt.dayLongMonthYear.string(from: a.date)
        }
        set {}
    }
    #if DEBUG && targetEnvironment(simulator)
    /// For the smoke test: is the tile still waiting for its picture?
    override var accessibilityIdentifier: String? {
        get { id == PhotoIndex.cloudID(-1) ? "fixture.cloudPhoto" : sharp ? "tile.sharp" : "tile.loading" }
        set {}
    }
    #endif

    /// `away`: the photo is open in the viewer. Its place stays empty until it flies back.
    func update(selected: Bool?, highlighted: Bool, away: Bool = false) {
        contentView.alpha = away ? 0 : 1
        dim.isHidden = selected != true
        check.isHidden = selected != true
        duration.isHidden = selected == true || duration.text == nil
        flash.isHidden = !highlighted
        accessibilityTraits = selected == true ? [.image, .selected] : .image
    }

    // MARK: Picture

    private func stopLoading() {
        ticket?.cancel(); ticket = nil
        retry?.cancel(); retry = nil
        failures = 0
    }

    /// Memory → tiny picture in this frame → sharp one from Photos or Drime. `keep`: the picture shown stays until the
    /// new one is there (after an edit).
    func loadImage(later: Bool = false, keep: Bool = false) {
        stopLoading()
        sharp = false
        let c = ImageCache.shared
        if let i = c.get("\(id)-\(size.rawValue)") { set(i, sharp: true); return }
        if !keep || image.image == nil {
            let small = (size != .thumbnail ? c.get("\(id)-thumbnail") : nil) ?? c.get("\(id)-launch")
            image.image = small
            under.contents = small == nil ? MicroThumbs.shared.image(id)?.cgImage : nil
        }
        if later, image.image != nil || under.contents != nil { return }
        ask()
    }

    /// Asks for the sharp picture if it is neither shown nor on its way. `afresh`: also after giving up.
    func ensure(afresh: Bool = false) {
        guard !id.isEmpty, !sharp, ticket == nil else { return }
        if afresh { retry?.cancel(); retry = nil; failures = 0 }
        guard retry == nil, failures < 5 else { return }
        if let i = ImageCache.shared.get("\(id)-\(size.rawValue)") { set(i, sharp: true) } else { ask() }
    }

    /// The picture this tile had before the grid was filled again: it stays until the sharp one is there.
    func stay(_ img: UIImage) { if image.image == nil { image.image = img; under.contents = nil } }

    private func ask() {
        guard ImageCache.shared.canLoad(id) else { return }
        let want = id, size = self.size
        ticket = ImageLoader.shared.load(want, size) { [weak self] img, final in
            guard let self, self.id == want, self.size == size, !self.sharp else { return }
            if final { self.ticket = nil }
            // (what is shown already – a tile of the last use, the picture before an edit – is better than the small one)
            if let img { if final || self.image.image == nil { self.set(img, sharp: final) } }
            else if final { self.askAgain() }
        }
    }

    private func set(_ img: UIImage, sharp: Bool) {
        // a tile that was empty fades in; one that showed a small picture just gets sharp, like Photos
        if image.image == nil, under.contents == nil, window != nil {
            let fade = CATransition(); fade.type = .fade; fade.duration = 0.12
            image.layer.add(fade, forKey: "fade")
        }
        image.image = img
        self.sharp = sharp
        if sharp { under.contents = nil; failures = 0 }
    }

    /// Could not be loaded (no connection, iCloud): again after 1, 2, 4, 8 s, then when something changes.
    private func askAgain() {
        failures += 1
        guard failures < 5 else { return }
        let w = DispatchWorkItem { [weak self] in
            self?.retry = nil
            self?.ensure()
        }
        retry = w
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(1 << (failures - 1)), execute: w)
    }
}

/// Kachel der dichten Stufen: nur ein Bild. At 15 or 23 columns the tiny picture is as sharp as the tile, so nothing
/// else is loaded – only for an item that has none yet.
final class DenseCell: UICollectionViewCell {
    let image = UIImageView()
    private(set) var id = ""
    private var ticket: ImageLoader.Ticket?
    private var load = false
    override init(frame: CGRect) {
        super.init(frame: frame)
        image.contentMode = .scaleAspectFill; image.clipsToBounds = true
        image.backgroundColor = .systemGray6
        contentView.addSubview(image)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() { super.layoutSubviews(); image.frame = contentView.bounds }
    override func prepareForReuse() {
        super.prepareForReuse()
        ticket?.cancel(); ticket = nil
        image.image = nil; id = ""
    }

    func show(_ item: GridItemRef, load: Bool) {
        guard case .asset(let a, _) = item else { image.image = nil; id = ""; return }
        ticket?.cancel(); ticket = nil
        id = a.id; self.load = load
        image.image = MicroThumbs.shared.image(a.id) ?? ImageCache.shared.get("\(a.id)-thumbnail")
        ensure()
    }

    func ensure() {
        // the densest step (≈ 1 000 tiles) never asks Drime
        guard !id.isEmpty, image.image == nil, ticket == nil, load || MediaSource.shared.item(id)?.isLocal == true else { return }
        let want = id
        ticket = ImageLoader.shared.load(want, .thumbnail) { [weak self] img, final in
            guard let self, self.id == want else { return }
            if final { self.ticket = nil }
            if let img { self.image.image = img }
        }
    }
}

/// „Alle“-Raster auf UICollectionView – wie Apple Fotos: eigenes Layout, wiederverwendete UIKit-Kacheln,
/// Vorschaubilder für die nächsten Bildschirme vorab geladen; 80 000 Objekte kosten SwiftUI nichts.
struct PhotoGrid: UIViewRepresentable {
    let items: [GridItemRef]
    let columns: Int
    let topInset: CGFloat
    /// Total clearance when the grid extends under the floating Library controls.
    var bottomInset: CGFloat? = nil
    /// The system's own fade under its bar (not where the app draws one)
    var topFade = true
    let controller: GridController
    /// Seitenverhältnisraster (ganzes Bild in der Kachel)
    let fit: Bool
    /// Collections: some photos large
    var mosaic = false
    /// nil = keine Auswahl aktiv, sonst die ausgewählten IDs
    let selection: Set<String>?
    let highlight: String?
    /// The item that is open in the viewer, away from its tile
    var awayID: String? = nil
    /// Eigenes Konto (Kennzeichen „geteilt“ für Fotos anderer)
    let me: String
    /// Oberstes sichtbares Objekt (für Datum/Monat/Jahr in der Überschrift)
    let onTop: (Int) -> Void
    /// Zelle wird gezeigt (Platzhalter → Monat laden, Wächter füttern)
    let onShow: (GridItemRef) -> Void
    /// Neue Spaltenzahl nach dem Zusammen-/Auseinanderziehen oder Tippen in einer dichten Stufe
    let onColumns: (Int) -> Void
    /// Tippen auf ein Objekt (Index in `items`, Rahmen der Kachel für den Zoom-Übergang)
    let onOpen: (Int, CGRect) -> Void
    /// In der Auswahl: Objekt an/aus
    let onToggle: (String) -> Void
    /// Wisch-Auswahl: neue Auswahl als Ganzes
    let onSelect: (Set<String>) -> Void
    /// Langes Drücken: Menü wie in Fotos
    let menu: (Asset) -> UIMenu
    /// The system's bar lies over the photos at the right (iPhone Duo): the scroll indicator stays beside it
    var trailingBar: CGFloat = 0
    /// Videos und Live Photos in der 1-Spalten-Stufe automatisch (stumm) abspielen
    var autoplay = true
    /// Neueste oben (Sammlungen): beim Öffnen oben statt beim Neuesten unten beginnen
    var startAtTop = false
    /// Normale iOS-Scrollleiste: lässt sich greifen und ziehen → schnell durch große Mediatheken (Idee: Fork vands2013)
    var showsScrollIndicator = false
    /// Month and year of an item, for the bubble beside the scroll indicator (`MonthBubble`). nil: no bubble
    var month: ((Int) -> String?)? = nil
    /// First and last visible item, and the state of the floating Library controls.
    var onRange: ((Int, Int, LibraryScrollState) -> Void)? = nil
    /// SwiftUI-Fußzeile unter dem letzten Objekt (wie Apples Mediathek-Fußzeile)
    var footer: AnyView? = nil
    var footerHeight: CGFloat = 92
    /// Collections: the big header above the photos (`topInset` = its height); it scrolls with them
    var header: AnyView? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> GridCollectionView {
        let layout = GridLayout()
        let v = GridCollectionView(frame: .zero, collectionViewLayout: layout)
        v.backgroundColor = .clear
        v.showsVerticalScrollIndicator = showsScrollIndicator || month != nil   // the native, flickable indicator
        if let footer {
            let h = UIHostingController(rootView: footer)
            h.view.backgroundColor = .clear
            h.safeAreaRegions = []
            v.addSubview(h.view)
            v.footer = h.view; v.footerHeight = footerHeight
            context.coordinator.footerHost = h
        }
        if let header {
            let h = UIHostingController(rootView: header)
            h.view.backgroundColor = .clear
            h.safeAreaRegions = []
            v.addSubview(h.view)
            v.header = h.view; v.headerHeight = topInset
            context.coordinator.headerHost = h
        }
        v.contentInsetAdjustmentBehavior = .never
        // The grid supplies the entire track inset, including the header and bottom controls.
        if month != nil { v.automaticallyAdjustsScrollIndicatorInsets = false }
        v.alwaysBounceVertical = true
        let c = context.coordinator
        c.view = v; c.layout = layout; controller.view = v
        if month != nil {
            let bubble = MonthBubble(on: v)
            bubble.held = { [weak c] in c?.indicatorHeld($0) }
            bubble.text = { [weak c] in
                guard let c, let top = c.topIndex() else { return nil }
                return c.parent.month?(top)
            }
            c.bubble = bubble
        }
        v.laidOut = { [weak c] in
            c?.checkTop()
            c?.checkRange()   // after visible cells settle, including initial layout and size changes
            c?.bubble?.follow()
        }
        c.columns = columns; layout.columns = columns; layout.mosaic = mosaic
        layout.ratio = { [weak c] i in
            guard let c, i < c.parent.items.count else { return 1 }
            return c.parent.items[i].rowRatio
        }
        c.registration = UICollectionView.CellRegistration<AssetCell, Int> { [weak c] cell, _, i in
            guard let c, i < c.parent.items.count else { return }
            c.configure(cell, c.parent.items[i], at: i)
        }
        c.placeholderRegistration = UICollectionView.CellRegistration<UICollectionViewCell, Int> { cell, _, _ in
            cell.contentView.backgroundColor = UIColor.systemGray6
        }
        c.denseRegistration = UICollectionView.CellRegistration<DenseCell, Int> { [weak c] cell, _, i in
            guard let c, i < c.parent.items.count else { return }
            cell.show(c.parent.items[i], load: c.columns < GridZoom.steps.last!)
        }
        v.dataSource = c; v.delegate = c; v.prefetchDataSource = c
        v.dragDelegate = c; v.dragInteractionEnabled = true
        let pinch = UIPinchGestureRecognizer(target: c, action: #selector(Coordinator.pinch(_:)))
        pinch.delegate = c          // neben dem Scrollen erkennen (sonst nimmt das Wischen beide Finger)
        v.addGestureRecognizer(pinch)
        // Wisch-Auswahl wie bei Apple: in der Auswahl waagerecht über Kacheln ziehen
        let swipe = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.swipeSelect(_:)))
        swipe.delegate = c; swipe.maximumNumberOfTouches = 1
        v.addGestureRecognizer(swipe)
        c.swipe = swipe
        c.parent = self
        c.observeThumbs()
        return v
    }

    func updateUIView(_ v: GridCollectionView, context: Context) {
        let c = context.coordinator
        let old: PhotoGrid = c.parent
        c.parent = self
        controller.view = v
        if v.topEdgeEffect.isHidden == topFade { v.topEdgeEffect.isHidden = !topFade }
        if old.autoplay != autoplay { c.updateAutoplay() }
        if let footer, let h = c.footerHost { h.rootView = footer }
        let clearance = bottomInset ?? (96 + (v.window?.safeAreaInsets.bottom ?? 34))
        let bottom = clearance + (c.footerHost != nil ? footerHeight + 6 : 0)
        if v.contentInset.top != topInset || v.contentInset.bottom != bottom || v.verticalScrollIndicatorInsets.right != trailingBar {
            let atTop = v.contentOffset.y <= 1 - v.contentInset.top
            v.contentInset = UIEdgeInsets(top: topInset, left: 0, bottom: bottom, right: 0)
            v.verticalScrollIndicatorInsets = UIEdgeInsets(top: topInset, left: 0, bottom: bottom, right: trailingBar)
            if v.holdsEnd { v.changed(); v.setNeedsLayout() }
            if c.headerHost != nil {
                v.headerHeight = topInset
                if atTop { v.contentOffset.y = -topInset }
                v.setNeedsLayout()
            }
        }
        if let header, let h = c.headerHost { h.rootView = header }
        // Same number of items: the tiles stay where they are, and cells look their item up when they are made. So only
        // visible tiles whose item changed are replaced (a month arriving, usually far away) – reloading everything
        // for each of 100 months made the first seconds stutter.
        let untouched = Self.sameStorage(old.items, items)
        // one photo per row: the heights follow the photos, so a change of any of them moves the rows
        let moved = !untouched && columns == 1 && zip(old.items, items).contains { $0.rowRatio != $1.rowRatio }
        let sameCount = old.items.count == items.count && !moved
        let changedVisible = sameCount && !untouched ? v.indexPathsForVisibleItems.filter {
            $0.item < items.count && old.items[$0.item].id != items[$0.item].id
        } : []
        // some photos gone or new: their tiles fade, the others slide to their places
        let diff = !untouched && columns == c.columns && old.mosaic == mosaic && old.fit == fit && c.mayAnimate(from: old.items.count)
            ? Self.changes(from: old.items, to: items) : nil
        if let diff {
            c.animate(diff, startAtTop: startAtTop)
        } else if columns != c.columns {
            // von außen geändert (Menü „Vergrößern/Verkleinern“) – ohne Fingerposition: Mitte halten (asked before the layout changes)
            let anchor = c.centerIndex()
            c.layout?.mosaic = mosaic
            c.apply(columns: columns, anchorIndex: anchor, anchorY: v.bounds.height / 2)
        } else if old.mosaic != mosaic {
            let anchor = v.contentOffset.y <= 1 - topInset ? nil : c.centerIndex()
            c.layout?.mosaic = mosaic
            c.keepPictures()
            c.apply(columns: columns, anchorIndex: anchor, anchorY: v.bounds.height / 2)
        } else if !sameCount || old.fit != fit {
            // Abstand zum Ende halten (man schaut meist auf das Neueste unten); Neueste oben: Position oben halten
            let fromBottom = v.contentSize.height - v.contentOffset.y
            c.keepPictures()
            v.changed()
            v.reloadData()
            if c.didInitialScroll, v.contentSize.height > 0, !startAtTop {
                v.layoutIfNeeded()
                if !v.holdsEnd { v.contentOffset.y = max(-topInset, v.contentSize.height - fromBottom) }
            }
        } else if !changedVisible.isEmpty {
            v.changed()
            UIView.performWithoutAnimation { v.reloadItems(at: changedVisible) }
            c.refreshVisible(content: true)
        } else if sameCount, columns >= GridZoom.dense {
            // nothing on a dense tile but its picture
        } else if old.selection != selection || old.highlight != highlight || old.awayID != awayID {
            // Auswahl/Markierung: nur die sichtbaren Kacheln umschalten
            c.refreshVisible()
        } else {
            // gleiche Objekte, evtl. geändert (Favorit): sichtbare Kacheln neu belegen, Bild bleibt
            c.refreshVisible(content: true)
        }
        if items.isEmpty { c.didInitialScroll = false }      // geleert (z. B. Kontowechsel) → danach wieder ans Ende
        if !c.didInitialScroll, !items.isEmpty {
            c.didInitialScroll = true
            if v.pending == nil { controller.scroll(to: startAtTop ? 0 : items.count - 1, anchor: startAtTop ? .top : .bottom); v.holdsEnd = !startAtTop }
        }
    }

    /// Photos that went or came. A month that arrives where grey tiles stood is none of that: it just appears.
    private static func changes(from old: [GridItemRef], to new: [GridItemRef]) -> GridDiff? {
        guard let diff = GridDiff.between(old, new, id: \.id),
              !diff.removed.contains(where: { if case .placeholder = old[$0] { true } else { false } }) else { return nil }
        return diff
    }

    /// The very same array (most updates: a header text or the selection changed)?
    private static func sameStorage(_ a: [GridItemRef], _ b: [GridItemRef]) -> Bool {
        a.count == b.count && a.withUnsafeBufferPointer { x in b.withUnsafeBufferPointer { y in x.baseAddress == y.baseAddress } }
    }

    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate,
                             UICollectionViewDataSourcePrefetching, UIGestureRecognizerDelegate, UICollectionViewDragDelegate {
        var footerHost: UIHostingController<AnyView>?
        var headerHost: UIHostingController<AnyView>?
        var bubble: MonthBubble?
        /// The scroll indicator in the hand is a scroll like any other: videos stop, and loading for offline waits.
        func indicatorHeld(_ held: Bool) {
            guard held else { return motionEnded() }
            OfflineSync.shared.userBusy(true)
            guard let v = view else { return }
            v.holdsEnd = false
            for case let tile as AssetCell in v.visibleCells { tile.stopPlayback() }
        }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool {
            g !== swipe && o !== swipe
        }
        /// On a page that grew out of its tile (collections have a header) the system closes the page with a pinch and
        /// a swipe back too: over the photos a pinch changes their size and a swipe selects – these come first.
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy o: UIGestureRecognizer) -> Bool {
            guard headerHost != nil, let v = view, let other = o.view, other !== v, v.isDescendant(of: other) else { return false }
            if g === swipe { return parent.selection != nil }
            return g is UIPinchGestureRecognizer && !(o is UIPanGestureRecognizer || o is UITapGestureRecognizer || o is UILongPressGestureRecognizer)
        }
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard g === swipe, let pan = swipe, let v = view else { return true }
            // nur in der Auswahl und nur, wenn der Finger eher waagerecht startet (senkrecht = scrollen)
            guard parent.selection != nil, columns < GridZoom.dense else { return false }
            let vel = pan.velocity(in: v)
            return abs(vel.x) > abs(vel.y) * 1.2
        }
        weak var swipe: UIPanGestureRecognizer?
        var parent: PhotoGrid!
        weak var view: GridCollectionView?
        weak var layout: GridLayout?
        var registration: UICollectionView.CellRegistration<AssetCell, Int>!
        var placeholderRegistration: UICollectionView.CellRegistration<UICollectionViewCell, Int>!
        var denseRegistration: UICollectionView.CellRegistration<DenseCell, Int>!
        var didInitialScroll = false
        /// Tatsächlich angezeigte Spaltenzahl (kann während des Zoomens von `parent.columns` abweichen)
        var columns = 3
        private var lastTop = -1

        /// Back in front, or connected again: every tile without its picture asks for it, also those that had given up.
        @objc private func retryVisible(_ note: Notification) { ensureVisible(afresh: true) }
        func ensureVisible(afresh: Bool = false) {
            for cell in view?.visibleCells ?? [] {
                if let c = cell as? AssetCell { c.ensure(afresh: afresh) } else { (cell as? DenseCell)?.ensure() }
            }
        }
        func observeThumbs() {
            let nc = NotificationCenter.default
            nc.addObserver(self, selector: #selector(retryVisible(_:)), name: .retryPictures, object: nil)
            nc.addObserver(self, selector: #selector(leftScreen(_:)), name: UIApplication.didEnterBackgroundNotification, object: nil)
            nc.addObserver(self, selector: #selector(thumbChanged(_:)), name: .thumbChanged, object: nil)
        }
        @objc private func leftScreen(_ note: Notification) { ThumbPrefetcher.shared.stop() }
        /// Neue Vorschau für ein Objekt → nur dessen sichtbare Kachel lädt neu.
        @objc private func thumbChanged(_ n: Notification) {
            guard let id = n.object as? String else { return }
            for case let cell as AssetCell in view?.visibleCells ?? [] where cell.id == id { cell.loadImage(keep: true) }
        }

        /// A large tile's sharp picture of a photo that is only in Drime is its original: on Wi-Fi, or if it is here already
        private func largeOK(_ id: String) -> Bool {
            guard case .cloud? = PhotoIndex.shared.anyItem(id)?.source else { return true }
            return Connectivity.shared.previewNetworkOK || OfflineStore.shared.has(.preview, id) || ImageCache.shared.get("\(id)-\(ImmichClient.Size.preview.rawValue)") != nil
        }

        func configure(_ cell: AssetCell, _ item: GridItemRef, at i: Int) {
            guard case .asset(let a, _) = item else { return }
            let p = parent!
            cell.show(a, size: columns == 1 || layout?.isLarge(i) == true && largeOK(a.id) ? .preview : .thumbnail, fit: p.fit && columns > 1,
                      selected: p.selection.map { $0.contains(a.id) }, highlighted: p.highlight == a.id,
                      sharedFromOther: !p.me.isEmpty && a.ownerId != nil && a.ownerId != p.me, away: p.awayID == a.id,
                      later: rushing)
            if !kept.isEmpty, let img = kept[a.id] { cell.stay(img) }
        }

        /// What the tiles on screen show, while the grid is filled again. When iOS had emptied the picture memory, one
        /// photo more (each new one in a shared album) made every tile go grey for a moment.
        private var kept: [String: UIImage] = [:]
        private var keepRound = 0
        func keepPictures() {
            guard columns < GridZoom.dense else { return }
            for case let cell as AssetCell in view?.visibleCells ?? [] where !cell.id.isEmpty {
                if let img = cell.image.image { kept[cell.id] = img }
            }
            keepRound += 1
            let round = keepRound
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                if let self, self.keepRound == round { self.kept = [:] }
            }
        }

        /// Only a grid that is on screen and shows what it was last given can be changed in place.
        func mayAnimate(from count: Int) -> Bool {
            guard let v = view, v.window != nil, v.pending == nil, didInitialScroll, columns < GridZoom.dense, count > 0,
                  !UIAccessibility.isReduceMotionEnabled else { return false }
            return v.numberOfItems(inSection: 0) == count
        }

        /// `parent.items` are the new photos already, the layout still has the old places. At the newest end the grid stays there; at the top too; anywhere else
        /// the first photo on screen that stays keeps its place.
        func animate(_ diff: GridDiff, startAtTop: Bool) {
            guard let v = view, let layout else { return }
            let top = -v.contentInset.top, end = max(top, v.contentSize.height + v.contentInset.bottom - v.bounds.height)
            let y = v.contentOffset.y
            if !startAtTop, v.holdsEnd || y >= end - 1 {
                layout.staying = { _ in .greatestFiniteMagnitude }
            } else if y <= top + 1 {
                layout.staying = { _ in -.greatestFiniteMagnitude }
            } else if let (index, onScreen) = v.indexPathsForVisibleItems.sorted().lazy.compactMap({ ip -> (Int, CGFloat)? in
                guard let new = diff.place(of: ip.item), let f = layout.layoutAttributesForItem(at: ip)?.frame else { return nil }
                return (new, f.minY - y)
            }).first(where: { $0.1 >= 0 }) {
                layout.staying = { l in l.layoutAttributesForItem(at: IndexPath(item: index, section: 0)).map { $0.frame.minY - onScreen } }
            }
            let gone = diff.removed.map { IndexPath(item: $0, section: 0) }
            layout.leaving = Dictionary(uniqueKeysWithValues: gone.compactMap { ip in
                layout.layoutAttributesForItem(at: ip).map { (ip, $0) }
            })
            v.changed()
            UIView.animate(withDuration: 0.32, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
                v.performBatchUpdates {
                    v.deleteItems(at: gone)
                    v.insertItems(at: diff.inserted.map { IndexPath(item: $0, section: 0) })
                } completion: { _ in layout.staying = nil }
            }
            lastTop = -1; lastRange = nil; loadedAt = -.greatestFiniteMagnitude
            refreshVisible(content: true)
        }

        /// Sichtbare Kacheln an den Zustand angleichen (ohne reloadData – das würde die Bilder neu setzen).
        func refreshVisible(content: Bool = false) {
            guard let v = view, columns < GridZoom.dense else { return }
            for ip in v.indexPathsForVisibleItems where ip.item < parent.items.count {
                guard let cell = v.cellForItem(at: ip) as? AssetCell, case .asset(let a, _) = parent.items[ip.item] else { continue }
                if content { configure(cell, parent.items[ip.item], at: ip.item) }
                else {
                    let marked = parent.highlight == a.id, away = parent.awayID == a.id
                    cell.update(selected: parent.selection?.contains(a.id), highlighted: marked, away: away)
                }
            }
        }

        func collectionView(_ cv: UICollectionView, numberOfItemsInSection s: Int) -> Int { parent.items.count }

        func collectionView(_ cv: UICollectionView, cellForItemAt ip: IndexPath) -> UICollectionViewCell {
            if columns >= GridZoom.dense { return cv.dequeueConfiguredReusableCell(using: denseRegistration, for: ip, item: ip.item) }
            if ip.item < parent.items.count, case .placeholder = parent.items[ip.item] {
                return cv.dequeueConfiguredReusableCell(using: placeholderRegistration, for: ip, item: ip.item)
            }
            return cv.dequeueConfiguredReusableCell(using: registration, for: ip, item: ip.item)
        }

        func collectionView(_ cv: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt ip: IndexPath) {
            guard ip.item < parent.items.count else { return }
            let item = parent.items[ip.item]
            parent.onShow(item)
            // UIKit makes cells ahead of time and shows them without asking again: by now the item may be another one,
            // or its picture may have failed to load.
            guard case .asset(let a, _) = item else { return }
            if let c = cell as? DenseCell {
                if c.id != a.id { c.show(item, load: columns < GridZoom.steps.last!) } else { c.ensure() }
                return
            }
            guard columns < GridZoom.dense else { return }
            if let c = cell as? AssetCell {
                if c.id != a.id { configure(c, item, at: ip.item) } else if !rushing { c.ensure() }
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, let v = self.view, ip.item < v.numberOfItems(inSection: 0),
                          let now = v.cellForItem(at: ip), !(now is AssetCell), self.columns < GridZoom.dense else { return }
                    UIView.performWithoutAnimation { v.reloadItems(at: [ip]) }
                }
            }
        }

        /// Tippen: in den dichten Stufen dorthin zoomen (wie Apple), sonst öffnen bzw. auswählen.
        func collectionView(_ cv: UICollectionView, didSelectItemAt ip: IndexPath) {
            cv.deselectItem(at: ip, animated: false)
            guard GridZoom.tapsAllowed, let v = view, let attr = cv.layoutAttributesForItem(at: ip),
                  ip.item < parent.items.count else { return }
            if columns >= GridZoom.dense {
                let target = columns == GridZoom.steps.last! ? GridZoom.dense : 5
                let y = attr.frame.midY - cv.contentOffset.y
                animate(to: target, anchorIndex: ip.item, anchorY: y, from: v.snapshotView(afterScreenUpdates: false), scale: 1)
                return
            }
            guard case .asset(let a, _) = parent.items[ip.item] else { return }
            if parent.selection != nil { Haptics.selection(); parent.onToggle(a.id) }
            else { parent.onOpen(ip.item, cv.convert(attr.frame, to: nil)) }
        }

        // MARK: Kontextmenü (langes Drücken) – UIKit statt SwiftUI-.contextMenu an jeder Kachel

        func collectionView(_ cv: UICollectionView, contextMenuConfigurationForItemsAt ips: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
            guard parent.selection == nil, columns < GridZoom.dense, let ip = ips.first, ip.item < parent.items.count,
                  case .asset(let a, _) = parent.items[ip.item] else { return nil }
            let menu = parent.menu
            return UIContextMenuConfiguration(identifier: a.id as NSString, previewProvider: { PreviewController(asset: a) },
                                              actionProvider: { _ in menu(a) })
        }

        /// Tippen auf die große Vorschau öffnet das Foto (wie Apple).
        func collectionView(_ cv: UICollectionView, willPerformPreviewActionForMenuWith config: UIContextMenuConfiguration,
                            animator: UIContextMenuInteractionCommitAnimating) {
            guard let id = config.identifier as? String,
                  let i = parent.items.firstIndex(where: { if case .asset(let a, _) = $0 { return a.id == id }; return false }),
                  let attr = cv.layoutAttributesForItem(at: IndexPath(item: i, section: 0)) else { return }
            animator.preferredCommitStyle = .dismiss
            animator.addCompletion { [weak self] in
                guard let self,
                      let cur = self.parent.items.firstIndex(where: { if case .asset(let a, _) = $0 { return a.id == id }; return false }) else { return }
                let frame = cv.layoutAttributesForItem(at: IndexPath(item: cur, section: 0))?.frame ?? attr.frame
                self.parent.onOpen(cur, cv.convert(frame, to: nil))
            }
        }

        /// Months about to scroll in (the pictures are up to `loadAround`).
        func collectionView(_ cv: UICollectionView, prefetchItemsAt ips: [IndexPath]) {
            guard columns < GridZoom.steps.last! else { return }
            for ip in ips where ip.item < parent.items.count {
                if case .placeholder = parent.items[ip.item] { parent.onShow(parent.items[ip.item]) }
            }
        }

        func scrollViewShouldScrollToTop(_ sv: UIScrollView) -> Bool { view?.holdsEnd = false; return true }

        func scrollViewWillBeginDragging(_ sv: UIScrollView) {
            view?.holdsEnd = false
            dragStart = sv.contentOffset.y
            view?.visibleCells.forEach { ($0 as? AssetCell)?.stopPlayback() }
            PerfLog.motionBegan("Scrolling, \(columns) columns")
            OfflineSync.shared.userBusy(true)
            MicroThumbs.shared.hold(true)
        }
        func scrollViewDidEndDragging(_ sv: UIScrollView, willDecelerate d: Bool) {
            checkRange() // A slow release can have no further layout callbacks.
            if !d { motionEnded() }
        }
        func scrollViewDidEndDecelerating(_ sv: UIScrollView) { motionEnded() }
        func scrollViewDidEndScrollingAnimation(_ sv: UIScrollView) { motionEnded() }
        private func motionEnded() {
            PerfLog.motionEnded(); OfflineSync.shared.userBusy(false); MicroThumbs.shared.hold(false)
            slowedDown()
            updateAutoplay()
        }

        /// Apple spielt in großen Stufen das Video/Live Photo ab, das gerade am meisten im Bild ist.
        func updateAutoplay() {
            guard let v = view else { return }
            let cells = v.visibleCells.compactMap { $0 as? AssetCell }
            guard parent.autoplay, columns == 1, !v.isDragging, !v.isDecelerating else { cells.forEach { $0.stopPlayback() }; return }
            let mid = v.contentOffset.y + v.bounds.height / 2
            var best: (AssetCell, String, CGFloat)?
            for c in cells {
                guard let ip = v.indexPath(for: c), ip.item < parent.items.count, case .asset(let a, _) = parent.items[ip.item] else { continue }
                let vid = a.isVideo ? a.id : a.livePhotoVideoId
                guard let vid else { continue }
                let d = abs(c.frame.midY - mid)
                if best == nil || d < best!.2 { best = (c, vid, d) }
            }
            for c in cells where c !== best?.0 { c.stopPlayback() }
            if let (c, vid, d) = best, d < v.bounds.height * 0.4 { c.startPlayback(videoID: vid) }
        }

        /// Wie Apple: beim Loslassen steht fest, wo der Schwung endet → genau dort zuerst vorladen
        /// (UIKits eigenes Vorausladen kennt nur die nächsten Reihen in Scrollrichtung).
        func scrollViewWillEndDragging(_ sv: UIScrollView, withVelocity vel: CGPoint, targetContentOffset t: UnsafeMutablePointer<CGPoint>) {
            guard columns < GridZoom.steps.last!, let v = view, abs(vel.y) > 0.5 else { return }
            let h = v.bounds.height
            let target = CGRect(x: 0, y: t.pointee.y - h * 0.25, width: v.bounds.width, height: h * 1.5)
            let items = parent.items
            let ids = (v.collectionViewLayout.layoutAttributesForElements(in: target) ?? []).compactMap { a -> String? in
                guard a.indexPath.item < items.count, case .asset(let x, _) = items[a.indexPath.item] else { return nil }
                return x.id
            }
            // was nicht am Ziel liegt, wartet: laufende Vorab-Downloads für den überflogenen Bereich abbrechen
            ThumbPrefetcher.shared.window(ids, size: columns == 1 ? .preview : .thumbnail)
        }

        // MARK: Ziehen & Ablegen (in andere Apps, z. B. Nachrichten, Notizen, Mail)

        func collectionView(_ cv: UICollectionView, itemsForBeginning session: UIDragSession, at ip: IndexPath) -> [UIDragItem] {
            guard columns < GridZoom.dense, ip.item < parent.items.count, case .asset(let a, _) = parent.items[ip.item] else { return [] }
            // in der Auswahl: alle ausgewählten mitnehmen (wie Apple)
            if let sel = parent.selection, sel.contains(a.id) {
                let all = parent.items.compactMap { i -> Asset? in if case .asset(let x, _) = i, sel.contains(x.id) { x } else { nil } }
                return all.prefix(50).map(dragItem)
            }
            return [dragItem(a)]
        }

        func collectionView(_ cv: UICollectionView, itemsForAddingTo session: UIDragSession, at ip: IndexPath, point: CGPoint) -> [UIDragItem] {
            guard ip.item < parent.items.count, case .asset(let a, _) = parent.items[ip.item] else { return [] }
            return [dragItem(a)]
        }

        /// Original (mit Bearbeitung) erst laden, wenn die Ziel-App es wirklich haben will.
        private func dragItem(_ a: Asset) -> UIDragItem {
            let p = NSItemProvider()
            let type = a.isVideo ? UTType.mpeg4Movie : UTType.jpeg
            p.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { done in
                Task {
                    let api = ImmichClient.shared
                    let url = a.isVideo ? api.originalURL(a.id) : api.thumbnailURL(a.id, .fullsize)
                    if let url, let d = try? await api.data(url) { done(d, nil) } else { done(nil, URLError(.cannotLoadFromNetwork)) }
                }
                return nil
            }
            // nur innerhalb der App: Asset-ID für das Ablegen auf einem Album (Sammlungen → Alben)
            p.registerObject("fotos-asset:\(a.id)" as NSString, visibility: .ownProcess)
            let item = UIDragItem(itemProvider: p)
            item.localObject = a.id
            if let img = ImageCache.shared.get("\(a.id)-thumbnail") {
                item.previewProvider = {
                    let v = UIImageView(image: img); v.frame = CGRect(x: 0, y: 0, width: 120, height: 120 / max(0.5, a.ratio))
                    v.contentMode = .scaleAspectFill; v.clipsToBounds = true; v.layer.cornerRadius = 8
                    return UIDragPreview(view: v)
                }
            }
            return item
        }

        // MARK: Wisch-Auswahl

        private var swipeStart: Int?, swipeLast: Int?
        private var swipeSelecting = true
        private var swipeBase: Set<String> = []
        private var autoScroll: CADisplayLink?
        private var swipePoint = CGPoint.zero

        @objc func swipeSelect(_ g: UIPanGestureRecognizer) {
            guard let v = view else { return }
            swipePoint = g.location(in: v)
            switch g.state {
            case .began:
                // Scrollen anhalten, solange gewischt wird
                v.panGestureRecognizer.isEnabled = false
                guard let i = v.indexPathForItem(at: swipePoint)?.item, i < parent.items.count,
                      case .asset(let a, _) = parent.items[i] else { return }
                swipeBase = parent.selection ?? []
                swipeSelecting = !swipeBase.contains(a.id)      // erste Kachel bestimmt: auswählen oder abwählen
                swipeStart = i; swipeLast = nil
                extendSwipe()
                let l = CADisplayLink(target: self, selector: #selector(autoScrollTick))
                l.add(to: .main, forMode: .common); autoScroll = l
            case .changed:
                extendSwipe()
            default:
                autoScroll?.invalidate(); autoScroll = nil
                swipeStart = nil; swipeLast = nil
                v.panGestureRecognizer.isEnabled = true
            }
        }

        /// Alles zwischen erster und aktueller Kachel (in Reihenfolge, auch über Zeilen) bekommt den Zustand der ersten.
        private func extendSwipe() {
            guard let v = view, let s = swipeStart else { return }
            let p = CGPoint(x: min(max(swipePoint.x, 1), v.bounds.width - 1), y: swipePoint.y)
            guard let i = v.indexPathForItem(at: p)?.item, i != swipeLast else { return }
            swipeLast = i
            var sel = swipeBase
            let items = parent.items
            for k in min(s, i)...max(s, i) where k < items.count {
                if case .asset(let a, _) = items[k] { if swipeSelecting { sel.insert(a.id) } else { sel.remove(a.id) } }
            }
            Haptics.selection()
            parent.onSelect(sel)
        }

        /// Finger am oberen/unteren Rand → Raster scrollt mit (schneller, je näher am Rand).
        @objc private func autoScrollTick() {
            // the link holds this object: a grid that went away under the finger must not keep it running
            guard let v = view, v.window != nil else { autoScroll?.invalidate(); autoScroll = nil; return }
            let y = swipePoint.y - v.contentOffset.y, edge: CGFloat = 90
            let top = v.contentInset.top - v.headerHeight + 120, bottom = v.bounds.height - v.contentInset.bottom
            var dy: CGFloat = 0
            if y < top + edge { dy = -(top + edge - y) / edge * 14 }
            else if y > bottom - edge { dy = (y - (bottom - edge)) / edge * 14 }
            guard dy != 0 else { return }
            let maxY = max(-v.contentInset.top, v.contentSize.height + v.contentInset.bottom - v.bounds.height)
            let newY = min(maxY, max(-v.contentInset.top, v.contentOffset.y + dy))
            swipePoint.y += newY - v.contentOffset.y
            v.holdsEnd = false
            v.contentOffset.y = newY
            extendSwipe()
        }

        func scrollViewDidScroll(_ sv: UIScrollView) {
            measureSpeed(sv)
            checkTop()
            bubble?.scrolled()
            loadAround()
        }

        // MARK: Pictures while scrolling

        /// So fast that a tile is gone before a sharp picture could arrive (≈ 6 screens a second): tiles show their small
        /// picture only, like Photos, and nothing queues up in front of the ones where the grid comes to rest.
        private(set) var rushing = false
        private var lastY: CGFloat = 0
        private var lastTime: CFTimeInterval = 0

        private func measureSpeed(_ sv: UIScrollView) {
            let now = CACurrentMediaTime(), dt = now - lastTime
            guard dt > 0.003 else { return }
            let speed = abs(sv.contentOffset.y - lastY) / CGFloat(dt)
            lastY = sv.contentOffset.y; lastTime = now
            let fast = dt < 0.2 && speed > (rushing ? 3500 : 5000)
            if fast {
                rushing = true
                // the last event of a fast movement may come at any speed (scroll indicator, jump)
                NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(slowedDown), object: nil)
                perform(#selector(slowedDown), with: nil, afterDelay: 0.12, inModes: [.common])
            } else if rushing { slowedDown() }
        }

        @objc private func slowedDown() {
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(slowedDown), object: nil)
            guard rushing else { return }
            rushing = false
            ensureVisible()
            loadedAt = -.greatestFiniteMagnitude
            loadAround()
        }

        /// Loads the screens around the visible one ahead of time: three in the direction of travel, one behind
        /// (memory keeps more). Not while rushing – where that ends is known at release (`willEndDragging`).
        private var loadedAt: CGFloat = -.greatestFiniteMagnitude
        /// Direction of travel; the Library opens at its end, so the first way to go is up
        private var down = false
        private func loadAround() {
            guard !rushing, let v = view, let layout, columns < GridZoom.dense else { return }
            let h = max(v.bounds.height, 1), y = v.contentOffset.y
            guard abs(y - loadedAt) > h / 3 else { return }
            if loadedAt > -.greatestFiniteMagnitude { self.down = y >= loadedAt }
            loadedAt = y
            let down = self.down
            func ids(_ from: CGFloat, _ to: CGFloat) -> [String] {
                let rect = CGRect(x: 0, y: y + from * h, width: v.bounds.width, height: (to - from) * h)
                guard let r = layout.items(in: rect) else { return [] }
                return r.compactMap { i in
                    guard i < parent.items.count, case .asset(let a, _) = parent.items[i] else { return nil }
                    return a.id
                }
            }
            // nearest first; full-width photos are big, so fewer of them
            let far: CGFloat = columns == 1 ? 2 : 4
            let ahead = down ? ids(1, far) : ids(1 - far, 0).reversed()
            let behind = down ? ids(-1, 0).reversed() : ids(1, 2)
            ThumbPrefetcher.shared.window(ahead + behind, size: columns == 1 ? .preview : .thumbnail)
        }

        private var lastRange: (Int, Int, LibraryScrollState)?
        private var dragStart: CGFloat?
        private var scrollState = LibraryScrollState()

        /// Visible rows below the header and above the tab bar; "at the end" with a little hysteresis so a
        /// bounce at the bottom does not flip the bar back and forth.
        func checkRange() {
            guard let report = parent.onRange, let v = view, v.bounds.height > 0 else { return }
            let maxY = v.contentSize.height + v.contentInset.bottom - v.bounds.height
            scrollState.update(distance: maxY - v.contentOffset.y, travel: maxY + v.contentInset.top,
                               pull: (dragStart ?? maxY) - v.contentOffset.y, height: v.bounds.height,
                               dragging: v.isDragging)
            if scrollState.atEnd { dragStart = nil }
            let top = v.contentOffset.y + parent.topInset, bottom = v.contentOffset.y + v.bounds.height - (parent.bottomInset ?? 100)
            guard bottom - top > 2, let layout,
                  let visible = layout.items(in: CGRect(x: 0, y: top + 1, width: 1, height: bottom - top - 2)) else { return }
            let lo = visible.lowerBound, hi = visible.upperBound
            let r = (lo, hi, scrollState)
            if let lastRange, lastRange == r { return }
            lastRange = r
            report(lo, hi, scrollState)
        }

        func checkTop() {
            if let top = topIndex(), top != lastTop { lastTop = top; parent.onTop(top) }
        }

        func topIndex() -> Int? {
            guard let v = view else { return nil }
            // the row right below the title
            let y = max(0, v.contentOffset.y + 120)
            return layout?.top(at: y)
                ?? v.indexPathsForVisibleItems.map(\.item).min()
        }

        func centerIndex() -> Int? {
            guard let v = view else { return nil }
            if let i = v.indexPathForItem(at: CGPoint(x: v.bounds.midX, y: v.contentOffset.y + v.bounds.height / 2))?.item { return i }
            let vis = v.indexPathsForVisibleItems.map(\.item).sorted()
            return vis.isEmpty ? nil : vis[vis.count / 2]
        }

        // MARK: Zoomen

        private var pinchAnchor: (index: Int, point: CGPoint)?
        /// Standbild des Rasters, das den Fingern folgt (das Raster selbst nie transformieren: SwiftUI setzt
        /// dessen Rahmen neu, dann stimmen Breite und Spalten nicht mehr).
        private var pinchSnap: UIView?

        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            guard let v = view, let host = v.superview else { return }
            let c = CGPoint(x: v.bounds.midX, y: v.bounds.height / 2)
            func around(_ p: CGPoint, _ s: CGFloat) -> CGAffineTransform {
                CGAffineTransform(translationX: p.x - c.x, y: p.y - c.y).scaledBy(x: s, y: s).translatedBy(x: c.x - p.x, y: c.y - p.y)
            }
            GridZoom.tapsBlockedUntil = Date().addingTimeInterval(0.6)
            switch g.state {
            case .began:
                PerfLog.motionBegan("Zooming from \(columns) columns")
                v.holdsEnd = false
                // Wischen abbrechen: sonst läuft sein Schwung nach dem Zoomen weiter und schiebt das Raster weg
                v.panGestureRecognizer.isEnabled = false; v.panGestureRecognizer.isEnabled = true
                let p = g.location(in: v)
                let idx = v.indexPathForItem(at: p)?.item ?? centerIndex() ?? 0
                pinchAnchor = (idx, CGPoint(x: p.x, y: p.y - v.contentOffset.y))
                if let snap = v.snapshotView(afterScreenUpdates: false) {
                    snap.frame = v.frame
                    host.insertSubview(snap, aboveSubview: v)
                    pinchSnap = snap
                    v.alpha = 0
                }
            case .changed:
                guard let a = pinchAnchor else { return }
                pinchSnap?.transform = around(a.point, max(0.25, min(4, g.scale)))
            case .ended, .cancelled, .failed:
                guard let a = pinchAnchor else { return }
                pinchAnchor = nil
                let snap = pinchSnap; pinchSnap = nil
                let steps = GridZoom.steps
                let i = steps.firstIndex(of: columns) ?? 1
                let s = g.scale
                // a pinch the system took away (a call, another gesture) changes nothing
                let next = g.state != .ended ? i : s > 1.12 ? max(0, i - (s > 2.2 ? 2 : 1)) : s < 0.88 ? min(steps.count - 1, i + (s < 0.45 ? 2 : 1)) : i
                if next == i {
                    UIView.animate(withDuration: 0.2) { snap?.transform = .identity } completion: { _ in
                        v.alpha = 1; snap?.removeFromSuperview(); PerfLog.motionEnded()
                    }
                    return
                }
                let new = steps[next]
                let ratio = CGFloat(columns) / CGFloat(new)          // > 1 = hineinzoomen
                Haptics.soft()          // the grid snaps to its new step
                parent.onColumns(new)          // zuerst: Überschrift/Kapsel richten sich nach der neuen Stufe
                apply(columns: new, anchorIndex: a.index, anchorY: a.point.y)
                UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseOut]) {
                    snap?.transform = around(a.point, ratio); snap?.alpha = 0; v.alpha = 1
                } completion: { _ in snap?.removeFromSuperview(); PerfLog.motionEnded() }
            default: break
            }
        }

        /// Neue Spaltenzahl einsetzen; das Objekt `anchorIndex` bleibt auf Höhe `anchorY` (Bildschirm).
        func apply(columns new: Int, anchorIndex: Int?, anchorY: CGFloat) {
            guard let v = view else { return }
            v.setContentOffset(v.contentOffset, animated: false)     // laufende Scroll-Animation/Schwung stoppen
            columns = new
            layout?.columns = new
            // NICHT reconfigureItems: das startet bei geänderter Gesamthöhe eine *animierte* Positionskorrektur,
            // die nach unserem Sprung weiterläuft und das Raster wegschiebt (nach 2019 bzw. ganz nach oben).
            UIView.performWithoutAnimation {
                v.collectionViewLayout.invalidateLayout()
                v.reloadData()
                v.layoutIfNeeded()
            }
            if let anchorIndex, anchorIndex < v.numberOfItems(inSection: 0),
               let f = v.layoutAttributesForItem(at: IndexPath(item: anchorIndex, section: 0))?.frame {
                let maxY = max(-v.contentInset.top, v.contentSize.height + v.contentInset.bottom - v.bounds.height)
                v.contentOffset.y = min(maxY, max(-v.contentInset.top, f.midY - anchorY))
            }
            lastTop = -1
            loadedAt = -.greatestFiniteMagnitude
            if let t = topIndex() { lastTop = t; parent.onTop(t) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.updateAutoplay() }
        }

        /// Übergang beim Tippen in einer dichten Stufe: Standbild zoomt und blendet aus, das neue Raster blendet ein.
        func animate(to new: Int, anchorIndex: Int, anchorY: CGFloat, from snap: UIView?, scale: CGFloat) {
            guard let v = view else { return }
            let ratio = CGFloat(columns) / CGFloat(new)
            let c = CGPoint(x: v.bounds.midX, y: v.bounds.height / 2), p = CGPoint(x: v.bounds.midX, y: anchorY)
            if let snap, let host = v.superview { snap.frame = v.frame; host.insertSubview(snap, aboveSubview: v) }
            parent.onColumns(new)
            apply(columns: new, anchorIndex: anchorIndex, anchorY: anchorY)
            guard let snap else { return }
            v.alpha = 0
            UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseOut]) {
                snap.transform = CGAffineTransform(translationX: p.x - c.x, y: p.y - c.y)
                    .scaledBy(x: ratio, y: ratio).translatedBy(x: c.x - p.x, y: c.y - p.y)
                snap.alpha = 0; v.alpha = 1
            } completion: { _ in snap.removeFromSuperview() }
        }
    }
}

/// A film without sound over a picture: in the grid's large steps and in the preview of a long press.
@MainActor
final class QuietFilm {
    let layer: AVPlayerLayer
    private var looper: AVPlayerLooper?
    private var end: NSObjectProtocol?

    /// `once`: a Live Photo's recording, played to its end, then the photo again
    init(_ av: AVURLAsset, once: Bool = false) {
        let p = AVQueuePlayer(); p.isMuted = true; p.preventsDisplaySleepDuringVideoPlayback = false
        layer = AVPlayerLayer(player: p); layer.videoGravity = .resizeAspectFill
        let item = AVPlayerItem(asset: av)
        if once {
            p.insert(item, after: nil)
            end = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop() }
            }
            PlaybackAudioSession.quiet { [weak p] in p?.play() }
            return
        }
        looper = AVPlayerLooper(player: p, templateItem: item)
        PlaybackAudioSession.quiet { [weak p] in p?.play() }
        // Zeitlupen wie in der Einzelansicht verlangsamt (Erkennung lädt nur die Spur-Infos)
        Task { [weak self] in
            guard let s = await SlowMo.detect(av), let comp = try? await s.composition(av, audio: false) else { return }
            guard let self, self.layer.player === p else { return }
            // eigener Player: ein zweiter Looper auf demselben Player wirft eine Ausnahme
            self.looper?.disableLooping(); p.pause(); p.removeAllItems()
            let q = AVQueuePlayer(); q.isMuted = true; q.preventsDisplaySleepDuringVideoPlayback = false
            self.looper = AVPlayerLooper(player: q, templateItem: AVPlayerItem(asset: comp))
            self.layer.player = q
            q.play()
        }
    }

    func stop() {
        if let end { NotificationCenter.default.removeObserver(end) }
        end = nil
        layer.player?.pause(); layer.player = nil; looper = nil
        layer.removeFromSuperlayer()
    }
}

/// The preview for menus made in SwiftUI
struct AssetPreview: UIViewControllerRepresentable {
    let asset: Asset
    func makeUIViewController(context: Context) -> PreviewController { PreviewController(asset: asset) }
    func updateUIViewController(_ c: PreviewController, context: Context) {}
}

/// Große Vorschau beim langen Drücken (Seitenverhältnis des Fotos, scharf nachgeladen).
/// As in Photos a video plays in it, and a Live Photo's recording once: without sound, until the menu closes.
final class PreviewController: UIViewController {
    private let asset: Asset
    private let image = UIImageView()
    private var film: QuietFilm?
    private var loading: Task<Void, Never>?
    private var seen = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !seen else { return }
        seen = true
        guard let id = asset.isVideo ? asset.id : asset.livePhotoVideoId else { return }
        loading = Task { [weak self] in
            guard let av = await MediaSource.shared.playable(id), let self, self.seen, self.film == nil else { return }
            let f = QuietFilm(av, once: !self.asset.isVideo)
            f.layer.frame = self.view.bounds
            self.view.layer.addSublayer(f.layer)
            self.film = f
        }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        seen = false
        loading?.cancel(); loading = nil   // nothing more is fetched for a menu that is closed
        film?.stop(); film = nil
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        film?.layer.frame = view.bounds
    }

    init(asset: Asset) {
        self.asset = asset
        super.init(nibName: nil, bundle: nil)
        let w: CGFloat = 360, r = CGFloat(max(0.5, min(2, asset.ratio)))
        preferredContentSize = CGSize(width: w, height: (w / r).rounded())
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGray6
        image.contentMode = .scaleAspectFill; image.clipsToBounds = true
        image.frame = view.bounds; image.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(image)
        let c = ImageCache.shared, id = asset.id
        image.image = c.get("\(id)-preview") ?? c.get("\(id)-thumbnail") ?? c.placeholder(id)
        Task { @MainActor [weak self] in
            if let img = await c.load(id, .preview) { self?.image.image = img }
        }
    }
}
