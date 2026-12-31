import SwiftUI
import UIKit
import ImageIO
import AVFoundation

/// Speicher-Cache für dekodierte Bilder (Platte erledigt URLCache im Client).
final class ImageCache: @unchecked Sendable {
    static let shared = ImageCache()
    private let cache = NSCache<NSString, UIImage>()
    /// Room for several screens of tiles each way (one 400 px tile ≈ 0.8 MB): 1/16 of the iPhone's memory, 200–512 MB.
    /// iOS empties it under memory pressure and while the app is in the background.
    init() { cache.totalCostLimit = min(512 << 20, max(200 << 20, Int(ProcessInfo.processInfo.physicalMemory / 16))) }
    func get(_ k: String) -> UIImage? { cache.object(forKey: k as NSString) }
    /// Abmelden: alle Bilder und Fassungen des Kontos vergessen
    func purge() {
        cache.removeAllObjects()
        lock.withLock { hashes = [:]; missing = []; versions = [:]; videos = []; noFrame = [] }
        UserDefaults.standard.removeObject(forKey: "thumbVersions")
        MicroThumbs.shared.clear()
        LaunchSnapshot.remove()
        try? FileManager.default.removeItem(at: Self.frameFolder)
    }
    /// Fingerabdruck der Server-Vorschau (thumbhash). Ändert er sich (Bearbeitung, auch von anderem Gerät),
    /// bekommt die Vorschau eine neue Adresse → Zwischenspeicher wird umgangen.
    /// Fehlt er, hat der Server noch keine Vorschau gerechnet → `missing`: dann gar nicht erst anfragen (404),
    /// sondern warten, bis eine neuere Zeitleisten-Antwort den Hash liefert (→ `.thumbChanged`).
    private var hashes: [String: String] = [:]
    private var missing: Set<String> = []
    /// Videos (für sie gibt es notfalls ein Standbild aus dem Video selbst) und Videos, bei denen auch das scheiterte
    private var videos: Set<String> = []
    private var noFrame: Set<String> = []
    /// Bildfassungen nach dem Bearbeiten (gespiegelt aus UserDefaults – `version` läuft für jede Kachel)
    private var versions = (UserDefaults.standard.dictionary(forKey: "thumbVersions") as? [String: String]) ?? [:]
    private let lock = NSLock()
    func setHash(_ id: String, _ h: String?, video: Bool = false) {
        var h = h
        #if DEBUG
        // Test: Server ohne Video-Vorschauen nachstellen (Standbild aus dem Video, GitHub-Issue #1)
        if video, ProcessInfo.processInfo.environment["FOTOS_TEST_NO_VIDEO_THUMBS"] != nil { h = nil }
        #endif
        lock.lock()
        if video { videos.insert(id) }
        guard let h else {
            if hashes[id] == nil { missing.insert(id) }
            lock.unlock(); return
        }
        let old = hashes[id]; hashes[id] = h
        let arrived = missing.remove(id) != nil
        lock.unlock()
        if let old, old != h {
            for s in ["thumbnail", "preview", "fullsize"] { cache.removeObject(forKey: "\(id)-\(s)" as NSString) }
            cache.removeObject(forKey: "\(id)-launch" as NSString)
            ImageLoader.shared.restart(id)
        }
        if arrived || (old != nil && old != h) {
            DispatchQueue.main.async { NotificationCenter.default.post(name: .thumbChanged, object: id) }
        }
    }
    #if DEBUG
    /// Test: nothing was shown yet, as after a start of the app
    func forgetShown() { cache.removeAllObjects(); lock.withLock { hashes = [:]; missing = []; videos = []; noFrame = [] } }
    #endif
    func hash(_ id: String) -> String? { lock.lock(); defer { lock.unlock() }; return hashes[id] }
    func isMissing(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return missing.contains(id) }
    /// Lohnt sich das Laden? Ja, wenn der Server eine Vorschau hat – oder bei Videos (dann notfalls Standbild aus dem Video).
    func canLoad(_ id: String) -> Bool {
        lock.withLock { !missing.contains(id) || (videos.contains(id) && (!noFrame.contains(id) || LocalCopy.allowed)) }
    }

    /// Small picture for the first frame, at once (see MicroThumbs; Drime has no thumbhashes to draw one from).
    func placeholder(_ id: String) -> UIImage? { get("\(id)-launch") ?? MicroThumbs.shared.image(id) }

    /// Nach dem Bearbeiten: neue Bildfassung erzwingen (bleibt über Neustarts gemerkt).
    func version(_ id: String) -> String? {
        lock.lock(); let h = hashes[id], v = versions[id]; lock.unlock()
        let parts = [v, h.map { String($0.prefix(10)) }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "-")
    }
    func bump(_ id: String) {
        let d = lock.withLock { versions[id] = String(Int(Date().timeIntervalSince1970)); return versions }
        UserDefaults.standard.set(d, forKey: "thumbVersions")
        for s in ["thumbnail", "preview", "fullsize"] {
            cache.removeObject(forKey: "\(id)-\(s)" as NSString)
            try? FileManager.default.removeItem(at: Self.frameFolder.appendingPathComponent("\(id)-\(s).jpg"))
        }
        cache.removeObject(forKey: "\(id)-launch" as NSString)
        ImageLoader.shared.restart(id)
        NotificationCenter.default.post(name: .thumbChanged, object: id)
    }
    /// Personenbild neu laden (nach „Als Titelbild für …“); URLSession-Cache umgehen über `v`
    func bumpPerson(_ id: String) {
        cache.removeObject(forKey: "person-\(id)" as NSString)
        lock.withLock { personVersion[id, default: 0] += 1 }
        NotificationCenter.default.post(name: .personThumbChanged, object: id)
    }
    func personVersionOf(_ id: String) -> Int { lock.withLock { personVersion[id] ?? 0 } }
    private var personVersion: [String: Int] = [:]

    func set(_ k: String, _ img: UIImage) {
        cache.setObject(img, forKey: k as NSString, cost: Int(img.size.width * img.size.height * img.scale * img.scale * 4))
    }

    private func kind(_ size: ImmichClient.Size) -> OfflineStore.Kind? {
        size == .thumbnail ? .thumbnail : size == .preview ? .preview : nil
    }

    /// Memory → iPhone (Photos or the stored preview) → Drime. Requests for the same picture share one job
    /// (`ImageLoader`); cancelling the task gives nil at once and stops the job when nobody else waits for it.
    func load(_ id: String, _ size: ImmichClient.Size) async -> UIImage? {
        if let i = get("\(id)-\(size.rawValue)") { return i }
        let answer = OneAnswer()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<UIImage?, Never>) in
                guard answer.wait(c) else { return }
                let ticket = ImageLoader.shared.load(id, size, urgent: false) { img, final in if final { answer.give(img) } }
                answer.onCancel { ticket.cancel() }
            }
        } onCancel: {
            answer.cancel()
        }
    }

    /// Server hat für ein Video kein Vorschaubild (z. B. scheitert dort die Umwandlung, GitHub-Issue #1):
    /// 1. vom iPhone, wenn das Video auch dort liegt (wie die Immich-App), 2. Standbild selbst aus dem Video holen –
    /// Wiedergabedatei, sonst Original; Bereichsanfragen, nicht das ganze Video – und auf dem iPhone merken.
    /// Höchstens zwei Server-Abrufe gleichzeitig, damit ein Raster voller 4K-Videos die Leitung nicht verstopft.
    private func videoFrame(_ id: String, _ size: ImmichClient.Size) async -> UIImage? {
        guard lock.withLock({ videos.contains(id) }) else { return nil }
        let edge: CGFloat = size == .thumbnail ? 360 : 1440
        if let img = await LocalCopy.image(id, edge: edge) { return img }
        guard lock.withLock({ !noFrame.contains(id) }) else { return nil }
        let file = Self.frameFolder.appendingPathComponent("\(id)-\(size.rawValue).jpg")
        if let d = try? Data(contentsOf: file), let img = UIImage(data: d) { return img }
        await Self.frameGate.enter()
        defer { Task { await Self.frameGate.leave() } }
        var cg: CGImage?, unreadable = true
        // The playable asset (kept small copy or resolved Drime stream) first, then the original via the local server.
        var sources: [AVURLAsset] = []
        if ImmichClient.shared.videoURL(id) != nil, let av = await MediaSource.shared.playbackAsset(id) { sources.append(av) }
        if let url = ImmichClient.shared.originalURL(id) { sources.append(ImmichClient.shared.avAsset(url)) }
        for asset in sources {
            guard !Task.isCancelled else { return nil }
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: edge, height: edge)
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
            do { cg = try await gen.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image; break } catch {
                let ns = error as NSError
                if ns.domain == NSURLErrorDomain || (ns.userInfo[NSUnderlyingErrorKey] as? NSError)?.domain == NSURLErrorDomain {
                    unreadable = false
                }
            }
        }
        guard let cg else {
            // iOS kann das Video nicht lesen → in dieser Sitzung nicht bei jedem Scrollen erneut versuchen
            // (nur bei Formatfehlern, nicht wenn bloß das Netz weg war)
            if !Task.isCancelled, unreadable { _ = lock.withLock { noFrame.insert(id) } }
            return nil
        }
        let img = UIImage(cgImage: cg)
        if let d = img.jpegData(compressionQuality: 0.8) {
            try? FileManager.default.createDirectory(at: Self.frameFolder, withIntermediateDirectories: true)
            try? d.write(to: file, options: .atomic)
        }
        return img
    }
    private static let frameFolder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("videoframes", isDirectory: true)
    private static let frameGate = FrameGate()

    /// Sofort entpacken (im Hintergrund). `byPreparingForDisplay` greift bei WebP-Vorschauen nicht –
    /// dann dekodierte der Hauptthread beim Anzeigen (Profiler: VP8 auf dem Main-Thread).
    /// (`CGImageSourceCreateImageAtIndex` + ShouldCacheImmediately entpackt WebP trotzdem erst beim Zeichnen –
    /// die Thumbnail-Funktion liefert immer ein fertiges Bitmap, hier in Originalgröße.)
    nonisolated static func decode(_ data: Data) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return UIImage(data: data) }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0, h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceShouldCacheImmediately: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: max(w, h, 1)]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return UIImage(data: data) }
        return UIImage(cgImage: cg)
    }

    /// Nur Speicher und iPhone – nie das Netz (dichte Zoom-Stufen, offline).
    func loadStored(_ id: String, _ size: ImmichClient.Size) async -> UIImage? {
        let key = "\(id)-\(size.rawValue)"
        if let i = get(key) { return i }
        guard let k = kind(size) else { return nil }
        let img = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let d = OfflineStore.shared.data(k, id) else { return nil }
            return ImageCache.decode(d)
        }.value
        if let img { set(key, img) }
        return img
    }

    /// Hintergrund-Füllung des Offline-Speichers: nur laden und ablegen, nicht dekodieren.
    func fetchToStore(_ id: String, _ k: OfflineStore.Kind) async {
        let store = OfflineStore.shared
        guard !Task.isCancelled, let item = MediaSource.shared.item(id), !item.isLocal,
              !store.has(k, id), let token = hash(id),
              let data = await MediaSource.shared.remotePreview(item, edge: k == .thumbnail ? 400 : 1600, batch: true),
              !Task.isCancelled, hash(id) == token, OfflineSync.enabledFlag, !store.has(k, id) else { return }
        store.store(k, id, data, optionalCopy: true)
    }
}

/// Quadratische/gefüllte Kachel für ein Asset.
struct AssetThumb: View {
    let id: String
    var size: ImmichClient.Size = .thumbnail
    @State private var loaded: Loaded?
    @State private var reload = 0
    private struct Loaded { let id: String; let image: UIImage; let sharp: Bool }

    /// What there is right now, already in the first frame: the picture itself, a smaller one, the tiny one.
    private var shown: UIImage? {
        let cache = ImageCache.shared
        if let loaded, loaded.id == id, loaded.sharp { return loaded.image }
        return cache.get("\(id)-\(size.rawValue)") ?? (loaded?.id == id ? loaded?.image : nil)
            ?? cache.get("\(id)-thumbnail") ?? cache.placeholder(id)
    }

    var body: some View {
        Rectangle()
            .fill(Color.appFill)
            .overlay {
                // (what is cut off would still take taps, and open this picture instead of its neighbour)
                if let shown { Image(uiImage: shown).resizable().interpolation(.medium).scaledToFill().allowsHitTesting(false) }
            }
            .clipped()
            .onReceive(NotificationCenter.default.publisher(for: .thumbChanged)) { n in
                if n.object as? String == id { loaded = nil; reload += 1 }
            }
            .onReceive(NotificationCenter.default.publisher(for: .retryPictures)) { _ in
                if loaded?.id != id || loaded?.sharp != true { reload += 1 }
            }
            .task(id: "\(id)\(size.rawValue)\(reload)") { await load() }
    }

    private func load() async {
        let cache = ImageCache.shared, key = "\(id)-\(size.rawValue)", want = id
        if let i = cache.get(key) { loaded = Loaded(id: want, image: i, sharp: true); return }
        // Noch keine Vorschau auf dem Server → nicht anfragen (außer Videos: Standbild aus dem Video);
        // `.thumbChanged` meldet, wenn sie da ist.
        guard cache.canLoad(want) else { return }
        // a large picture (cover, memory card): the grid-size one first, it is there much sooner
        if size != .thumbnail, cache.get("\(want)-thumbnail") == nil, let i = await cache.loadStored(want, .thumbnail) {
            loaded = Loaded(id: want, image: i, sharp: false)
        }
        for attempt in 0..<3 {
            if let i = await cache.load(want, size) {
                if Task.isCancelled { return }
                loaded = Loaded(id: want, image: i, sharp: true)
                return
            }
            if Task.isCancelled { return }
            try? await Task.sleep(for: .seconds(2 << attempt))
            if Task.isCancelled { return }
        }
    }
}

/// Pictures for the screens around the visible one, ready before they scroll in. Always just the current window: what
/// left it is dropped, also when it is being loaded – the tiles on screen come first.
@MainActor
final class ThumbPrefetcher {
    static let shared = ThumbPrefetcher()
    private var queue: [(id: String, size: ImmichClient.Size)] = []
    private var running: [String: ImageLoader.Ticket] = [:]

    /// `ids`: nearest first
    func window(_ ids: [String], size: ImmichClient.Size = .thumbnail) {
        let c = ImageCache.shared
        let keys = Set(ids.map { "\($0)-\(size.rawValue)" })
        for (key, ticket) in running where !keys.contains(key) { ticket.cancel(); running[key] = nil }
        queue = ids.filter { c.canLoad($0) && running["\($0)-\(size.rawValue)"] == nil && c.get("\($0)-\(size.rawValue)") == nil }
            .map { ($0, size) }
        pump()
    }
    func stop() { window([]) }

    private func pump() {
        while running.count < 8, !queue.isEmpty {
            let (id, size) = queue.removeFirst()
            let key = "\(id)-\(size.rawValue)"
            guard ImageCache.shared.get(key) == nil else { continue }
            running[key] = ImageLoader.shared.load(id, size, urgent: false, ahead: true) { [weak self] _, final in
                guard final, let self else { return }
                self.running[key] = nil
                self.pump()
            }
        }
    }
}

/// Personen-Bild (rundes/abgerundetes Gesicht).
struct PersonThumb: View {
    let id: String
    @State private var image: UIImage?
    @State private var reload = 0
    var body: some View {
        Rectangle().fill(Color.appFill2)
            .overlay { if let image = image ?? ImageCache.shared.get("person-\(id)") { Image(uiImage: image).resizable().scaledToFill().allowsHitTesting(false) } }
            .clipped()
            .onReceive(NotificationCenter.default.publisher(for: .personThumbChanged)) { n in
                if n.object as? String == id { reload += 1 }
            }
            // a person without a face picture yet (named, faces still being recognised) gets one after grouping
            .onReceive(NotificationCenter.default.publisher(for: .peopleChanged)) { _ in
                if image == nil { reload += 1 }
            }
            .task(id: "\(id)-\(reload)") {
                let key = "person-\(id)"
                if let c = ImageCache.shared.get(key) { image = c; return }
                // nach neuem Titelbild eine andere Adresse, sonst liefert der URL-Cache das alte Bild
                let v = ImageCache.shared.personVersionOf(id)
                if let base = ImmichClient.shared.personThumbURL(id),
                   case let url = v == 0 ? base : base.appending(queryItems: [URLQueryItem(name: "v", value: String(v))]),
                   let d = try? await ImmichClient.shared.data(url), let i = UIImage(data: d) {
                    ImageCache.shared.set(key, i); image = i; return
                }
                // Server hat noch kein Personenbild gerechnet → Gesicht selbst aus einem Foto der Person schneiden
                if let i = await Self.faceCrop(id) { ImageCache.shared.set(key, i); image = i }
            }
    }

    /// Erstes Foto der Person laden und ihr Gesicht (Box aus Immich) mit etwas Rand ausschneiden.
    @MainActor static func faceCrop(_ person: String) async -> UIImage? {
        let api = ImmichClient.shared
        guard let a = (try? await api.search(filter: ["personIds": ["any": [person]]], size: 1))?.first,
              let url = try? api.url("faces", query: ["id": a.id]),
              let data = try? await api.data(url) else { return nil }
        struct Face: Decodable {
            struct P: Decodable { let id: String }
            let person: P?
            let imageWidth: Int, imageHeight: Int
            let boundingBoxX1: Int, boundingBoxY1: Int, boundingBoxX2: Int, boundingBoxY2: Int
        }
        guard let f = (try? JSONDecoder().decode([Face].self, from: data))?.first(where: { $0.person?.id == person }),
              f.imageWidth > 0, f.imageHeight > 0,
              let img = await ImageCache.shared.load(a.id, .preview), let raw = img.cgImage else { return nil }
        // face boxes refer to the upright picture
        let cg = VisionAnalyzer.upright(raw, VisionIndexer.orientation(img.imageOrientation))
        let sx = CGFloat(cg.width) / CGFloat(f.imageWidth), sy = CGFloat(cg.height) / CGFloat(f.imageHeight)
        let r = CGRect(x: CGFloat(f.boundingBoxX1) * sx, y: CGFloat(f.boundingBoxY1) * sy,
                       width: CGFloat(f.boundingBoxX2 - f.boundingBoxX1) * sx, height: CGFloat(f.boundingBoxY2 - f.boundingBoxY1) * sy)
        let side = max(r.width, r.height) * 1.6
        let sq = CGRect(x: r.midX - side / 2, y: r.midY - side / 2, width: side, height: side)
            .intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height)).integral
        return cg.cropping(to: sq).map { UIImage(cgImage: $0) }
    }
}

extension Notification.Name {
    static let thumbChanged = Notification.Name("thumbChanged")
}

/// Zählt gleichzeitige Standbild-Abrufe aus Videos (höchstens zwei).
private actor FrameGate {
    private var free = 2
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func enter() async {
        if free > 0 { free -= 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func leave() {
        if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() }
    }
}
