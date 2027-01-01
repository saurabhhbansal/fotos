import Photos
import UIKit

/// The picture a tile shows in the very frame it appears: a 64-pixel square per library item, kept on the iPhone
/// (`TileFile`) and read synchronously. Native Photos does the same – flinging through the grid shows small pictures
/// at once and sharpens them when it slows down. 8 KB per item (10 000 items ≈ 80 MB, at most 30 000 items).
///
/// Filled from every thumbnail that gets loaded anyway, and once for the whole library in the background, from what is
/// already on the iPhone (Photos' own small thumbnails or a stored preview) – never from the network.
final class MicroThumbs: @unchecked Sendable {
    static let shared = MicroThumbs()

    private let file: TileFile
    private let memory = NSCache<NSString, UIImage>()
    private let work = DispatchQueue(label: "microthumbs", qos: .utility)
    private let lock = NSLock()
    private var fillRun = 0
    private var held = false
    /// Nothing on the iPhone to draw them from: not tried again until the app was in the background (`learn` still works)
    private var nothing = Set<String>()

    init() {
        var folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("microthumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var v = URLResourceValues(); v.isExcludedFromBackup = true
        try? folder.setResourceValues(v)
        file = TileFile(folder: folder)
        memory.totalCostLimit = 32 << 20
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.stopFilling()
            self?.lock.withLock { self?.nothing.removeAll(); self?.held = false }
        }
    }

    /// At once, on any thread (memory, else one 8 KB read).
    func image(_ id: String) -> UIImage? {
        let key = id as NSString
        if let i = memory.object(forKey: key) { return i }
        guard let d = file.read(id), let cg = Self.picture(d) else { return nil }
        let img = UIImage(cgImage: cg)
        memory.setObject(img, forKey: key, cost: TileFile.side * TileFile.side * 4)
        return img
    }

    /// Which rendition of the item there is now (edits change it)
    private func version(_ id: String) -> UInt64 {
        TileFile.version(of: MediaSource.shared.item(id)?.token ?? ImageCache.shared.hash(id) ?? "")
    }

    /// A thumbnail was loaded: keep its small version too, unless this rendition is stored already.
    func learn(_ id: String, from img: UIImage) {
        let v = version(id)
        guard file.version(id) != v else { return }
        work.async { [self] in
            guard file.version(id) != v, let d = Self.pixels(img) else { return }
            file.write(id, version: v, d)
            memory.removeObject(forKey: id as NSString)
        }
    }

    /// Account removed: nothing of the library stays behind.
    func clear() {
        stopFilling()
        lock.withLock { nothing.removeAll() }
        work.async { [self] in file.clear(); memory.removeAllObjects() }
    }

    // MARK: Whole library

    /// The grid is moving: the background pass waits.
    func hold(_ on: Bool) { lock.withLock { held = on } }
    private func stopFilling() { lock.withLock { fillRun += 1 } }

    /// Draws what is missing, `ids` in the order given (newest first). Cheap when nothing is. `library`: everything there
    /// is, slots of other items are freed. Both are worked out on the background queue (tens of thousands of IDs).
    /// Waits a second first: while a backup runs, the library changes every few moments.
    func fill(_ list: @escaping @Sendable () -> (ids: [String], library: Set<String>)) {
        let run = lock.withLock { () -> Int in fillRun += 1; return fillRun }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [self] in
            guard lock.withLock({ fillRun == run }) else { return }
            let (ids, library) = list()
            guard !library.isEmpty else { return }
            file.prune(keep: library)
            let failed = lock.withLock { nothing }
            // no more than fit: older ones would push the newest out again
            let missing = ids.prefix(TileFile.capacity).filter { !failed.contains($0) && file.version($0) != version($0) }
            var i = 0
            while i < missing.count {
                let (stop, wait) = lock.withLock { (fillRun != run, held) }
                if stop { return }
                if wait { Thread.sleep(forTimeInterval: 0.25); continue }
                let part = Array(missing[i..<min(i + 40, missing.count)])
                i += part.count
                draw(part)
            }
        }
    }

    private final class Box: @unchecked Sendable { var image: UIImage? }

    private func draw(_ ids: [String]) {
        let photos = MediaSource.shared.tileAssets(ids)
        let o = PHImageRequestOptions()
        o.isSynchronous = true
        o.deliveryMode = .fastFormat
        o.resizeMode = .fast
        o.isNetworkAccessAllowed = false
        let size = CGSize(width: TileFile.side * 2, height: TileFile.side * 2)
        for id in ids {
            autoreleasepool {
                let box = Box()
                if let a = photos[id] {
                    // synchronous: the handler has run when this returns
                    PHImageManager.default().requestImage(for: a, targetSize: size, contentMode: .aspectFill, options: o) { i, _ in box.image = i }
                } else if let d = OfflineStore.shared.data(.thumbnail, id) {
                    box.image = MediaSource.downscale(d, edge: CGFloat(TileFile.side * 2))
                }
                guard let img = box.image, let d = Self.pixels(img) else { lock.withLock { _ = nothing.insert(id) }; return }
                file.write(id, version: version(id), d)
                memory.removeObject(forKey: id as NSString)
            }
        }
    }

    // MARK: Pixels

    private static let space = CGColorSpaceCreateDeviceRGB()
    private static let layout = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    /// The centre square of a picture (what a grid tile shows), upright.
    private static func pixels(_ img: UIImage) -> [UInt8]? {
        let side = TileFile.side
        guard img.size.width > 0, img.size.height > 0,
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                  space: space, bitmapInfo: layout) else { return nil }
        ctx.interpolationQuality = .medium
        let s = CGFloat(side) / min(img.size.width, img.size.height)
        let w = img.size.width * s, h = img.size.height * s
        ctx.translateBy(x: 0, y: CGFloat(side)); ctx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(ctx)
        img.draw(in: CGRect(x: (CGFloat(side) - w) / 2, y: (CGFloat(side) - h) / 2, width: w, height: h))
        UIGraphicsPopContext()
        guard let data = ctx.data else { return nil }
        return TileFile.pack(data.assumingMemoryBound(to: UInt8.self), bytesPerRow: ctx.bytesPerRow)
    }

    private static func picture(_ d: [UInt8]) -> CGImage? {
        let side = TileFile.side
        guard let provider = CGDataProvider(data: Data(TileFile.unpack(d)) as CFData) else { return nil }
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: layout), provider: provider, decode: nil, shouldInterpolate: true,
                       intent: .defaultIntent)
    }
}
