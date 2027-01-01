import Photos
import UIKit

/// The newest end of the library as it looked when the app was last used: the month list, the last rows and the tiles
/// of the first screen as pictures. Read synchronously when the app starts, so the first frame already is the Library –
/// the catalog (all of Photos plus Drime) takes a moment longer and then replaces it row by row, in place.
/// Derived data: without it the Library just fills in as it loads.
struct LaunchSnapshot: Codable {
    struct Month: Codable { let key: String; let count: Int }
    struct Tile: Codable {
        let asset: Asset
        let month: String
        /// Rendition the picture shows (see CatalogItem.token)
        let token: String?
        /// localIdentifier of its photo, so the sharp picture needs no catalog
        let local: String?
        /// JPEG in grid size (only the rows on the first screen)
        var picture: Data?
    }
    let user: String
    let months: [Month]
    /// Oldest first, the end of the timeline without gaps
    var tiles: [Tile]

    private static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("launch.plist")
    }
    static func remove() { try? FileManager.default.removeItem(at: file) }

    /// Hidden or deleted just now: out of the first frame at once – iOS may end the app before a new one is written.
    @MainActor static func forget(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        final class Token: @unchecked Sendable {
            private let lock = NSLock()
            var id: UIBackgroundTaskIdentifier = .invalid
            func finish() {
                let current = lock.withLock { () -> UIBackgroundTaskIdentifier in
                    let cur = id; id = .invalid; return cur
                }
                if current != .invalid { UIApplication.shared.endBackgroundTask(current) }
            }
        }
        let token = Token()
        token.id = UIApplication.shared.beginBackgroundTask(withName: "launch snapshot") { token.finish() }
        writer.async {
            if let d = try? Data(contentsOf: file), var s = try? PropertyListDecoder().decode(LaunchSnapshot.self, from: d) {
                let before = s.tiles.count
                s.tiles.removeAll { ids.contains($0.asset.id) }
                if s.tiles.count != before { s.write() }
            }
            Task { @MainActor in token.finish() }
        }
    }

    private func write() {
        let e = PropertyListEncoder(); e.outputFormat = .binary
        // never keep the old one when the new one can't be written: it may show what must not be seen
        if let d = try? e.encode(self), (try? d.write(to: Self.file, options: .atomic)) != nil { return }
        Self.remove()
    }

    // MARK: Start

    /// Reads it and has the pictures decoded in the memory cache when it returns (a few dozen small JPEGs on all cores).
    static func load(user: String) -> LaunchSnapshot? {
        guard !user.isEmpty, let d = try? Data(contentsOf: file),
              var s = try? PropertyListDecoder().decode(LaunchSnapshot.self, from: d), s.user == user, !s.months.isEmpty else { return nil }
        // The first screen (a few dozen photos, one quick lookup) is checked before anything is drawn: a photo hidden or
        // deleted in Apple's Photos while the app was closed must not appear, not even for a moment.
        let gone = Self.gone(s.tiles.filter { $0.picture != nil })
        if !gone.isEmpty { s.tiles.removeAll { gone.contains($0.asset.id) } }
        var lids: [String: String] = [:]
        for t in s.tiles {
            ImageCache.shared.setHash(t.asset.id, t.token, video: t.asset.isVideo)
            if let l = t.local { lids[t.asset.id] = l }
        }
        MediaSource.shared.seed(lids)
        let pictures = s.tiles.compactMap { t in t.picture.map { (t.asset.id, $0) } }
        DispatchQueue.concurrentPerform(iterations: pictures.count) { i in
            let (id, data) = pictures[i]
            if let img = ImageCache.decode(data) { ImageCache.shared.set("\(id)-launch", img) }
        }
        return s
    }

    /// Photos deleted or hidden in Apple's Photos since then (all rows: checked right after the first frame).
    func gone() -> Set<String> { Self.gone(tiles) }

    private static func gone(_ tiles: [Tile]) -> Set<String> {
        let lids = tiles.compactMap { t in t.local.map { (t.asset.id, $0) } }
        guard !lids.isEmpty else { return [] }
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard access == .authorized || access == .limited else { return Set(lids.map(\.0)) }   // access taken away
        var there = Set<String>()
        PHAsset.fetchAssets(withLocalIdentifiers: lids.map(\.1), options: PhotoIndex.fetchOptions(hidden: false))
            .enumerateObjects { a, _, _ in if !a.isHidden { there.insert(a.localIdentifier) } }
        return Set(lids.filter { !there.contains($0.1) }.map(\.0))
    }

    // MARK: Saving

    private static let writer = DispatchQueue(label: "launch.snapshot", qos: .utility)

    /// `pictures`: the tiles of the first screen, as loaded. Scaled to `edge` pixels.
    func save(pictures: [String: UIImage], edge: CGFloat) {
        Self.writer.async {
            var s = self
            for i in s.tiles.indices {
                autoreleasepool {
                    guard let img = pictures[s.tiles[i].asset.id], img.size.width > 0, img.size.height > 0 else { return }
                    let f = min(1, edge / (min(img.size.width, img.size.height) * img.scale))
                    let size = CGSize(width: (img.size.width * img.scale * f).rounded(), height: (img.size.height * img.scale * f).rounded())
                    let small = f < 1 ? img.preparingThumbnail(of: size) ?? img : img
                    s.tiles[i].picture = small.jpegData(compressionQuality: 0.8)
                }
            }
            s.write()
        }
    }
}
