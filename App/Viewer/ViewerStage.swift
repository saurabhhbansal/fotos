import SwiftUI
import UIKit

/// The moving parts of the viewer, in UIKit: pages, the flight out of and into the grid tile, the info that slides up
/// and the pull down that closes. ViewerView (SwiftUI) draws the bars above it.
///
/// Why not SwiftUI: every point of finger movement used to run ViewerView.body, which walked all pages (up to 1 001)
/// and measured each of them. Here a finger movement sets one layer transform, and everything that moves by itself is
/// a Core Animation spring in the render server – it stays fluid while the main thread is still building bars, pages
/// or the player – and can be caught at any moment from where it is on the screen.
@MainActor @Observable
final class ViewerStage {
    /// The opening flight has arrived. Everything expensive (original, analysis, neighbour pages, info) waits for it.
    fileprivate(set) var landed = false
    /// The info is open or heading there
    fileprivate(set) var infoOpen = false
    /// The info is on its way (finger or spring)
    fileprivate(set) var infoMoving = false
    /// The photo is being pulled down to close
    fileprivate(set) var dragging = false
    fileprivate(set) var closing = false
    var infoVisible: Bool { infoOpen || infoMoving }

    @ObservationIgnored fileprivate weak var view: StageController?

    /// The pages are moving under the finger or on their own
    var paging: Bool { view?.paging ?? false }
    func setInfo(_ open: Bool) { view?.setInfo(open) }
    func close() { view?.close(velocity: .zero) }
    /// Without a flight (the last photo was deleted, …)
    func fadeOut() { view?.fadeOut() }
}

struct StageConfig {
    var assets: [Asset]
    var selection: String
    /// A new revision rebuilds the page of an edited photo
    var revisions: [String: Int]
    var geometry: InfoGeometry
    /// The same for another photo (the neighbours make room for the info beside them, too)
    var place: (Asset) -> InfoGeometry
    /// The page behind the viewer turns with it, so the photo finds its tile in every position
    var turns: Bool
    /// Info can be opened for the photo on screen
    var hasInfo: Bool
    /// The editor is open: no gestures
    var locked: Bool
    /// The filmstrip is being dragged: a light still instead of pages
    var scrubbing: Bool
    /// Tile the first photo flies out of
    var opening: CGRect?
    var page: (Asset) -> AnyView
    var info: () -> AnyView
    /// Tile to fly back to
    var tile: () -> CGRect?
    var onOpening: () -> Void
    var onSelect: (String) -> Void
    var onSettle: (String) -> Void
    var onPull: () -> Void
    var onClosing: () -> Void
    var onClosed: () -> Void
}

struct ViewerStageView: UIViewControllerRepresentable {
    let stage: ViewerStage
    let config: StageConfig

    func makeUIViewController(context: Context) -> StageController { StageController(stage: stage, config: config) }
    func updateUIViewController(_ c: StageController, context: Context) { c.apply(config, context.transaction) }
}

/// Pages side by side. Takes only sideways drags, so a vertical one always belongs to the stage.
private final class PagerScrollView: UIScrollView {
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if ViewerZoom.holding { return false }
        if g === panGestureRecognizer, !ViewerZoom.zoomed {
            let v = panGestureRecognizer.velocity(in: self)
            if abs(v.y) > abs(v.x) { return false }
        }
        return super.gestureRecognizerShouldBegin(g)
    }
}

final class StageController: UIViewController, UIGestureRecognizerDelegate, UIScrollViewDelegate {
    private let stage: ViewerStage
    private var config: StageConfig

    // Back to front: black, pages, info, flying photo
    private let black = UIView()
    private let pageLayer = UIView()
    private let scroll = PagerScrollView()
    private let infoLayer = UIView()
    private let flying = UIImageView()

    private struct HostedPage { let host: UIHostingController<AnyView>; var index: Int }
    private var pages: [String: HostedPage] = [:]
    private var index = 0
    private let gap: CGFloat = 20
    private var pageWidth: CGFloat { view.bounds.width + gap }
    private var laidOut: CGSize = .zero
    /// Offsets set by code are not a page turn
    private var adjusting = false

    private var infoHost: UIHostingController<AnyView>?
    private var infoID = ""
    private var mountInfoLater: Task<Void, Never>?

    /// 0 info closed … 1 open (where the layers are or are heading)
    private var progress: CGFloat = 0
    /// Pull towards closing
    private var pull = PageFit()

    private enum Flight { case none, opening, closing }
    private var flight = Flight.none
    /// Outdated completions carry an old token
    private var token = 0
    private var infoToken = 0

    private enum Mode { case info(base: CGFloat), dismiss(DismissDrag) }
    private var mode: Mode?
    private let pan = UIPanGestureRecognizer()
    /// Back, as everywhere in iOS: in from the edge of the screen
    private let edgePan = UIScreenEdgePanGestureRecognizer()
    private let infoTap = UITapGestureRecognizer()

    private var stillTask: Task<Void, Never>?

    init(stage: ViewerStage, config: StageConfig) {
        self.stage = stage
        self.config = config
        super.init(nibName: nil, bundle: nil)
        stage.view = self
    }
    required init?(coder: NSCoder) { fatalError() }

    var paging: Bool { scroll.isDragging || scroll.isDecelerating }

    // MARK: Building

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        black.backgroundColor = .black
        black.alpha = 0
        scroll.isPagingEnabled = true
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.scrollsToTop = false
        scroll.delegate = self
        pageLayer.addSubview(scroll)
        pageLayer.alpha = 0
        infoLayer.backgroundColor = .black
        infoLayer.isHidden = true
        flying.contentMode = .scaleAspectFill
        flying.clipsToBounds = true
        flying.isHidden = true
        for v in [black, pageLayer, infoLayer, flying] { view.addSubview(v) }

        pan.addTarget(self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        view.addGestureRecognizer(pan)
        edgePan.edges = .left
        edgePan.addTarget(self, action: #selector(panned(_:)))
        edgePan.delegate = self
        view.addGestureRecognizer(edgePan)
        // turning pages waits until the edge has decided (it does so with the first points of a touch at the edge)
        scroll.panGestureRecognizer.require(toFail: edgePan)
        pan.require(toFail: edgePan)
        infoTap.addTarget(self, action: #selector(tappedAboveInfo))
        infoTap.delegate = self
        view.addGestureRecognizer(infoTap)
        index = config.assets.firstIndex { $0.id == config.selection } ?? 0
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        guard size != laidOut, size.width > 0, size.height > 0 else { return }
        let first = laidOut == .zero
        laidOut = size
        layout()
        if first { appear() }
    }

    /// Frames of everything; positions during a movement come from the transforms only.
    private func layout() {
        let b = CGRect(origin: .zero, size: laidOut)
        black.frame = b
        pageLayer.bounds = b
        pageLayer.center = CGPoint(x: b.midX, y: b.midY)
        placePages()
        placeInfo()
        applyTransforms()
        buildPages()
    }

    private func placePages() {
        adjusting = true
        scroll.frame = CGRect(x: 0, y: 0, width: pageWidth, height: laidOut.height)
        scroll.contentSize = CGSize(width: pageWidth * CGFloat(config.assets.count), height: laidOut.height)
        scroll.contentOffset = CGPoint(x: pageWidth * CGFloat(index), y: 0)
        for p in pages.values { place(p.host.view, at: p.index) }
        adjusting = false
    }

    /// (a page beside its info is scaled: its frame must not be set)
    private func place(_ v: UIView, at i: Int) {
        let f = frame(of: i)
        v.bounds = CGRect(origin: .zero, size: f.size)
        v.center = CGPoint(x: f.midX, y: f.midY)
        v.transform = pageTransform(i)
    }
    /// Beside the info every page makes room by itself, so one can go on leafing; else all of them move together.
    private func pageTransform(_ i: Int) -> CGAffineTransform {
        guard progress != 0, config.geometry.side != nil, config.assets.indices.contains(i) else { return .identity }
        return affine((i == index ? config.geometry : config.place(config.assets[i])).page(progress))
    }

    private func frame(of i: Int) -> CGRect { CGRect(x: pageWidth * CGFloat(i), y: 0, width: laidOut.width, height: laidOut.height) }

    private func key(_ a: Asset) -> String { "\(a.id)#\(config.revisions[a.id] ?? 0)" }

    /// The page on screen and, once the opening flight is over, its neighbours.
    private func buildPages() {
        guard laidOut.width > 0, !config.scrubbing, config.assets.indices.contains(index) else { return }
        let reach = stage.landed && !stage.closing ? 1 : 0
        let range = max(0, index - reach)...min(config.assets.count - 1, index + reach)
        let wanted = Dictionary(range.map { (key(config.assets[$0]), $0) }, uniquingKeysWith: { a, _ in a })
        for (k, p) in pages where wanted[k] == nil {
            p.host.willMove(toParent: nil)
            p.host.view.removeFromSuperview()
            p.host.removeFromParent()
            pages[k] = nil
        }
        for (k, i) in wanted {
            if pages[k] != nil {
                if pages[k]?.index != i { pages[k]?.index = i; if let v = pages[k]?.host.view { place(v, at: i) } }
                continue
            }
            let host = UIHostingController(rootView: config.page(config.assets[i]))
            host.view.backgroundColor = .clear
            host.safeAreaRegions = []
            addChild(host)
            place(host.view, at: i)
            scroll.addSubview(host.view)
            host.didMove(toParent: self)
            pages[k] = HostedPage(host: host, index: i)
        }
    }

    /// New input from ViewerView (rare: another photo, bars on or off, an edit …)
    func apply(_ new: StageConfig, _ transaction: Transaction) {
        let old = config
        config = new
        guard laidOut.width > 0 else { return }
        let listChanged = old.assets.count != new.assets.count || !old.assets.elementsEqual(new.assets) { $0.id == $1.id }
        let removed = old.assets.count > new.assets.count
        if listChanged || (new.selection != old.selection && !paging) {
            let i = new.assets.firstIndex { $0.id == new.selection } ?? min(index, max(0, new.assets.count - 1))
            if listChanged || i != index {
                index = i
                // while the strip is dragged the still shows it; its page is built when the strip rests
                if !new.scrubbing {
                    // the next photo cross-fades in after a delete
                    if removed, stage.landed {
                        UIView.transition(with: scroll, duration: 0.22, options: .transitionCrossDissolve) {
                            self.buildPages()
                            self.placePages()
                        }
                    } else {
                        buildPages()
                        placePages()
                    }
                    if stage.landed { prepareInfo() }
                }
            }
        }
        for (k, p) in pages {
            guard new.assets.indices.contains(p.index), key(new.assets[p.index]) == k else { continue }
            let root = new.page(new.assets[p.index])
            withTransaction(transaction) { p.host.rootView = root }
        }
        buildPages()
        if let infoHost, infoID == new.selection {
            infoHost.rootView = new.info()
        } else if infoHost != nil, stage.infoVisible {
            mountInfo()
        }
        if old.geometry != new.geometry {
            if flight == .opening, !flying.isHidden { retarget() }
            else if mode == nil, flight == .none {
                placeInfo()
                applyTransforms()
                pageLayer.isUserInteractionEnabled = !stage.infoOpen || new.geometry.side != nil
                // turned to where there is no room for the info
                if stage.infoOpen, !roomForInfo { setInfo(false) }
            }
        }
        if old.scrubbing != new.scrubbing { new.scrubbing ? showStill() : hideStill() }
        else if new.scrubbing, old.selection != new.selection { showStill() }
    }

    // MARK: Paging

    /// A caption being typed is saved when its field is left – before the photo changes.
    func scrollViewWillBeginDragging(_ s: UIScrollView) { if stage.infoOpen { view.endEditing(true) } }

    func scrollViewDidScroll(_ s: UIScrollView) {
        guard !adjusting, paging, pageWidth > 0, !config.assets.isEmpty else { return }
        let i = min(config.assets.count - 1, max(0, Int((s.contentOffset.x / pageWidth).rounded())))
        guard i != index else { return }
        index = i
        buildPages()
        config.onSelect(config.assets[i].id)
    }
    func scrollViewDidEndDecelerating(_ s: UIScrollView) { settle() }
    func scrollViewDidEndDragging(_ s: UIScrollView, willDecelerate d: Bool) { if !d { settle() } }

    private func settle() {
        guard config.assets.indices.contains(index) else { return }
        config.onSettle(config.assets[index].id)
        prepareInfo()
    }

    // MARK: Still picture while the filmstrip is dragged

    private func showStill() {
        guard config.assets.indices.contains(index) else { return }
        let id = config.selection, cache = ImageCache.shared
        stillTask?.cancel()
        if flight == .opening { token += 1; flight = .none; black.alpha = 1; stage.landed = true }
        flying.layer.removeAllAnimations()
        if stage.infoOpen { view.endEditing(true) }
        // beside the open info the photo is smaller
        flying.frame = config.geometry.page(progress).apply(config.geometry.rest, in: laidOut)
        flying.isHidden = false
        pageLayer.alpha = 0
        if let img = Self.picture(id) { flying.image = img } else { flying.image = cache.placeholder(id) }
        guard cache.get("\(id)-preview") == nil else { return }
        stillTask = Task { [weak self] in
            if cache.get("\(id)-thumbnail") == nil, let t = await cache.load(id, .thumbnail), !Task.isCancelled { self?.flying.image = t }
            // the sharp picture only when the strip slows down
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let img = await cache.load(id, .preview), !Task.isCancelled else { return }
            self?.flying.image = img
        }
    }

    private func hideStill() {
        stillTask?.cancel()
        buildPages()
        placePages()
        pageLayer.alpha = 1
        // the page has drawn its first frame by then: no black in between
        let t = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.token == t, self.flight == .none, !self.config.scrubbing else { return }
            self.flying.isHidden = true
            self.flying.image = nil
        }
        prepareInfo()
    }

    /// Best picture in memory, never a decode on the main thread
    static func picture(_ id: String) -> UIImage? {
        OriginalImages.shared.cached(id) ?? ImageCache.shared.get("\(id)-preview") ?? ImageCache.shared.get("\(id)-thumbnail")
    }

    // MARK: Opening and closing

    private static let springTime = 0.3
    /// A spring without bounce is within a point of its target after 1.35 × its duration
    private static let arrival = 0.4

    private func appear() {
        if let tile = config.opening, let img = Self.picture(config.selection), !UIAccessibility.isReduceMotionEnabled {
            // the first frame shows the photo in its tile; the flight starts in the next turn of the run loop and
            // runs in the render server while the bars are being built
            flight = .opening
            flying.image = img
            flying.frame = tile
            flying.isHidden = false
            DispatchQueue.main.async { [weak self] in self?.takeOff() }
        } else {
            token += 1
            UIView.animate(withDuration: 0.22) { self.black.alpha = 1; self.pageLayer.alpha = 1 }
            config.onOpening()
            let t = token
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in if self?.token == t { self?.land() } }
        }
    }

    private func takeOff() {
        guard flight == .opening else { return }
        token += 1
        let t = token
        UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) { self.black.alpha = 1 }
        fly(to: config.geometry.rest, speed: 0)
        config.onOpening()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.arrival) { [weak self] in
            guard let self, self.token == t, self.flight == .opening else { return }
            self.flight = .none
            self.land()
        }
    }

    private func fly(to target: CGRect, speed: CGFloat) {
        UIView.animate(springDuration: Self.springTime, bounce: 0, initialSpringVelocity: speed, delay: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState]) { self.flying.frame = target }
    }

    /// The bars are measured now and the place between them differs by a few points
    private func retarget() {
        guard token > 0, flying.frame != config.geometry.rest else { return }
        fly(to: config.geometry.rest, speed: 0)
    }

    /// The photo is at its place: the page takes over, the expensive things may start.
    private func land() {
        pageLayer.alpha = 1
        stage.landed = true
        let t = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.token == t, self.flight == .none else { return }
            if !self.config.scrubbing { self.flying.isHidden = true; self.flying.image = nil }
            self.buildPages()
            self.settle()
        }
    }

    /// The photo as it is on the screen now (zoomed, pulled or above the info)
    private func pictureFrame() -> CGRect {
        if ViewerZoom.zoomed, let v = ViewerZoom.current?.canvas, v.isDescendant(of: pageLayer), v.bounds.width > 0 {
            return v.convert(v.bounds, to: view)
        }
        let info = config.geometry.page(progress)
        return PageFit(scale: ViewerZoom.pinch).then(info).then(pull).apply(config.geometry.rest, in: laidOut)
    }

    /// Photos (back): the bars go in one frame, black fades, the photo flies back into its tile and takes the
    /// finger's speed along.
    func close(velocity: CGPoint) {
        guard !stage.closing else { return }
        config.onPull()
        guard let target = config.tile(), let img = Self.picture(config.selection), config.turns || laidOut.height > laidOut.width,
              !UIAccessibility.isReduceMotionEnabled else { fadeOut(); return }
        stage.closing = true
        let from = flight == .opening ? (flying.layer.presentation()?.frame ?? flying.frame) : pictureFrame()
        config.onClosing()
        token += 1
        flight = .closing
        flying.layer.removeAllAnimations()
        flying.image = img
        flying.frame = from
        flying.isHidden = false
        pageLayer.alpha = 0
        let speed = SpringSpeed.unit(velocity, from: CGPoint(x: from.midX, y: from.midY), to: CGPoint(x: target.midX, y: target.midY))
        UIView.animate(withDuration: 0.14, delay: 0, options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]) {
            self.black.alpha = 0
            self.infoLayer.alpha = 0
        }
        fly(to: target, speed: speed)
        let t = token
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.arrival) { [weak self] in
            guard let self, self.token == t else { return }
            self.config.onClosed()
        }
    }

    /// No tile to fly to: the photo shrinks a little and fades.
    func fadeOut() {
        guard !stage.closing else { return }
        stage.closing = true
        config.onClosing()
        token += 1
        flight = .none
        let t = token
        pull = pull.then(PageFit(scale: 0.92))
        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            self.black.alpha = 0; self.pageLayer.alpha = 0; self.infoLayer.alpha = 0; self.flying.alpha = 0
            self.applyTransforms()
        } completion: { [weak self] _ in
            guard let self, self.token == t else { return }
            self.config.onClosed()
        }
    }

    // MARK: Info

    private func placeInfo() {
        let f = config.geometry.infoFrame
        infoLayer.bounds = CGRect(origin: .zero, size: f.size)
        infoLayer.center = CGPoint(x: f.midX, y: f.midY)
        infoHost?.view.frame = infoLayer.bounds
        let card = config.geometry.card != nil
        infoLayer.layer.cornerRadius = card ? 26 : 0
        infoLayer.layer.cornerCurve = .continuous
        infoLayer.layer.borderWidth = card ? 0.5 : 0
        infoLayer.layer.borderColor = UIColor(white: 1, alpha: 0.18).cgColor
        infoLayer.clipsToBounds = card
    }

    private func affine(_ f: PageFit) -> CGAffineTransform {
        CGAffineTransform(a: f.scale, b: 0, c: 0, d: f.scale, tx: f.offset.width, ty: f.offset.height)
    }

    private func applyTransforms() {
        let g = config.geometry, beside = g.side != nil, o = g.infoOffset(progress)
        pageLayer.transform = affine(beside ? pull : g.page(progress).then(pull))
        for p in pages.values { p.host.view.transform = pageTransform(p.index) }
        infoLayer.transform = CGAffineTransform(translationX: o.width, y: o.height)
        if g.card != nil { infoLayer.alpha = min(1, max(0, progress)) }
    }

    /// The info is built while nothing moves, so the first swipe finds it ready.
    private func prepareInfo() {
        mountInfoLater?.cancel()
        guard config.hasInfo, infoID != config.selection || infoHost == nil else { return }
        mountInfoLater = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self, self.mode == nil, self.flight == .none, !self.stage.closing,
                  !self.paging, !self.config.scrubbing else { return }
            self.mountInfo()
        }
    }

    private func mountInfo() {
        mountInfoLater?.cancel()
        mountInfoLater = nil
        guard infoHost == nil || infoID != config.selection else { return }
        infoID = config.selection
        let root = config.info()
        if let infoHost { infoHost.rootView = root; return }
        let host = UIHostingController(rootView: root)
        host.view.backgroundColor = .black
        host.safeAreaRegions = []
        addChild(host)
        host.view.frame = infoLayer.bounds
        infoLayer.addSubview(host.view)
        host.didMove(toParent: self)
        infoHost = host
    }

    private func beginInfo() {
        mountInfo()
        placeInfo()
        infoLayer.isHidden = false
        infoLayer.alpha = config.geometry.card == nil ? 1 : min(1, max(0, progress))
        if !stage.infoMoving { stage.infoMoving = true }
    }

    func setInfo(_ open: Bool, velocity vy: CGFloat = 0) {
        guard stage.landed, !stage.closing, open == false || config.hasInfo, roomForInfo || !open else { return }
        catchInfo()
        beginInfo()
        if !open { view.endEditing(true) }
        let target: CGFloat = open ? 1 : 0
        let speed = SpringSpeed.unit(vy, over: (progress - target) * config.geometry.travel)
        progress = target
        if stage.infoOpen != open { stage.infoOpen = open }
        pageLayer.isUserInteractionEnabled = !open || config.geometry.side != nil
        infoToken += 1
        let t = infoToken
        // Photos: ≈ 300–350 ms up, ≈ 250 ms down, no overshoot
        UIView.animate(springDuration: open ? 0.34 : 0.28, bounce: 0, initialSpringVelocity: speed, delay: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState]) { self.applyTransforms() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) { [weak self] in
            guard let self, self.infoToken == t, self.mode == nil else { return }
            self.stage.infoMoving = false
            if self.progress == 0 { self.infoLayer.isHidden = true }
        }
    }

    /// Stop a running spring where it is on the screen.
    private func catchInfo() {
        infoToken += 1
        // (without a running spring the model is right; the presentation would be a frame behind the finger)
        guard !infoLayer.isHidden, infoLayer.layer.animationKeys()?.isEmpty == false,
              let t = infoLayer.layer.presentation()?.affineTransform() else { return }
        progress = config.geometry.progress(infoOffset: CGSize(width: t.tx, height: t.ty))
        pageLayer.layer.removeAllAnimations()
        for p in pages.values { p.host.view.layer.removeAllAnimations() }
        infoLayer.layer.removeAllAnimations()
        applyTransforms()
    }

    @objc private func tappedAboveInfo() { setInfo(false) }

    /// The scroll view of the info, if the touch is in it
    private func infoScroll() -> UIScrollView? {
        var level = infoHost.map { [$0.view!] } ?? []
        while !level.isEmpty {
            if let scroll = level.lazy.compactMap({ $0 as? UIScrollView }).first { return scroll }
            level = level.flatMap(\.subviews)
        }
        return nil
    }

    private func inInfo(_ p: CGPoint) -> Bool {
        let o = config.geometry.infoOffset(progress)
        return config.geometry.infoFrame.offsetBy(dx: o.width, dy: o.height).contains(p)
    }
    /// On an iPhone on its side there is no room for it
    private var roomForInfo: Bool { config.geometry.side != nil || laidOut.height > laidOut.width }

    // MARK: Gestures

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === infoTap { return stage.infoOpen && !stage.closing && config.geometry.side == nil && !inInfo(g.location(in: view)) }
        if g === edgePan {
            return !config.locked && !config.scrubbing && mode == nil && !ViewerZoom.holding && !ViewerZoom.zoomed
                && !stage.closing && stage.landed && (config.turns || laidOut.height > laidOut.width)
        }
        guard g === pan, !config.locked, !config.scrubbing, mode == nil, !ViewerZoom.holding else { return false }
        let v = pan.velocity(in: view), p = pan.location(in: view)
        guard abs(v.y) > abs(v.x) else { return false }
        if flight != .none { return v.y > 0 || flight == .closing }
        guard !stage.closing, stage.landed else { return false }
        if stage.infoVisible {
            // beside the info a zoomed photo is moved, not the info
            guard inInfo(p) else { return !(config.geometry.side != nil && ViewerZoom.zoomed) }
            if config.geometry.side != nil { return false }
            // in the info: pull it down like a sheet once it is scrolled to its top
            guard v.y > 0, let s = infoScroll() else { return false }
            return s.contentOffset.y <= -s.adjustedContentInset.top + 0.5
        }
        if ViewerZoom.zoomed { return false }
        return v.y > 0 || (config.hasInfo && roomForInfo)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool {
        (g === pan || g === edgePan) && !(o.view is UIScrollView)
    }

    /// The info's own scrolling waits until it is clear that the info isn't being pulled down.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy o: UIGestureRecognizer) -> Bool {
        guard g === pan, let v = o.view as? UIScrollView, let info = infoHost?.view else { return false }
        return o === v.panGestureRecognizer && v.isDescendant(of: info)
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            let v = g.velocity(in: view)
            // start from the finger's place now, not from where it came down: no jump of ten points
            g.setTranslation(.zero, in: view)
            if g === edgePan {
                beginPull(at: g.location(in: view), edge: true)
            } else if flight == .none, stage.infoVisible || v.y < 0 {
                catchInfo()
                beginInfo()
                view.endEditing(true)
                mode = .info(base: min(1, max(0, progress)))
            } else {
                beginPull(at: g.location(in: view))
            }
        case .changed: moved(g)
        case .ended, .cancelled, .failed: released(g)
        default: break
        }
    }

    private func beginPull(at p: CGPoint, edge: Bool = false) {
        if flight != .none { catchFlight() }
        config.onPull()
        if !stage.dragging { stage.dragging = true }
        if stage.infoVisible {   // from the edge with the info open: the photo leaves from above it, the info goes
            catchInfo()
            UIView.animate(withDuration: 0.15) { self.infoLayer.alpha = 0 }
        }
        mode = .dismiss(DismissDrag(screen: laidOut, start: p, base: pull, edge: edge))
    }

    /// The photo is caught in mid-flight: the page takes its place and follows the finger.
    private func catchFlight() {
        let f = flying.layer.presentation()?.frame ?? flying.frame
        token += 1
        flight = .none
        flying.layer.removeAllAnimations()
        black.layer.removeAllAnimations()
        flying.isHidden = true
        pull = PageFit.placing(config.geometry.rest, at: f, in: laidOut)
        progress = 0
        infoLayer.isHidden = true
        stage.infoOpen = false; stage.infoMoving = false
        pageLayer.isUserInteractionEnabled = true
        applyTransforms()
        pageLayer.alpha = 1
        stage.closing = false
        stage.landed = true
    }

    private func moved(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: view), move = CGSize(width: t.x, height: t.y)
        switch mode {
        case .info(let base)?:
            progress = config.geometry.progress(from: base, dragged: t.y)
            applyTransforms()
        case .dismiss(let d)?:
            pull = d.transform(move)
            applyTransforms()
            black.alpha = d.black(move)
        case nil: break
        }
    }

    private func released(_ g: UIPanGestureRecognizer) {
        let m = mode
        mode = nil
        let v = g.velocity(in: view), t = g.translation(in: view)
        switch m {
        case .info?:
            let open = g.state == .ended ? config.geometry.opens(at: progress, velocity: v.y) : stage.infoOpen
            if open != stage.infoOpen { Haptics.soft() }   // snaps into its other place
            setInfo(open, velocity: v.y)
        case .dismiss(let d)?:
            if g.state == .ended, d.closes(CGSize(width: t.x, height: t.y), velocity: v) { close(velocity: v); return }
            let speed = SpringSpeed.unit(v, from: CGPoint(x: pull.offset.width, y: pull.offset.height), to: .zero)
            pull = PageFit()
            stage.dragging = false
            UIView.animate(springDuration: 0.32, bounce: 0.1, initialSpringVelocity: speed, delay: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.applyTransforms()
                self.black.alpha = 1
                self.infoLayer.alpha = 1
            }
            buildPages()
            // the info was caught on its way: let it go on
            if stage.infoVisible, progress != (stage.infoOpen ? 1 : 0) { setInfo(stage.infoOpen) }
            if !paging { settle() }
        case nil: break
        }
    }
}
