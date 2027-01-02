import AVFoundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// The files behind download links of the in-app server (docs/mcp-format.md, section 4): made when a link is first used,
/// one after the other, kept on disk for as long as a link lives. Never held in memory as a whole.
@MainActor
final class AgentOriginals {
    nonisolated private static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-files", isDirectory: true)
    /// More than this is not kept; a file that is asked for again is made again
    private static let limit: Int64 = 1_500_000_000

    private struct Kept { let task: Task<AgentFile, Never>; var bytes: Int64 = 0 }
    private var kept: [AgentFileWish: Kept] = [:]
    private var order: [AgentFileWish] = []
    private var last: Task<Void, Never>?

    /// Links ended: nothing of them stays behind.
    func clear() {
        for w in order { drop(w) }
    }

    /// Leftovers of an earlier run of the app
    nonisolated static func removeLeftovers() { try? FileManager.default.removeItem(at: folder) }

    private func drop(_ w: AgentFileWish) {
        order.removeAll { $0 == w }
        guard let k = kept.removeValue(forKey: w) else { return }
        k.task.cancel()
        Task.detached(priority: .utility) {
            if case .ready(let u, _, _) = await k.task.value { try? FileManager.default.removeItem(at: u.deletingLastPathComponent()) }
        }
    }

    /// `place`: the file may contain where it was taken.
    func file(_ w: AgentFileWish, place: Bool) async -> AgentFile {
        if let k = kept[w] { return await k.task.value }
        let before = last
        let t = Task { () -> AgentFile in
            await before?.value
            if Task.isCancelled { return .gone }
            return await Self.make(w, place: place)
        }
        last = Task { _ = await t.value }
        kept[w] = Kept(task: t)
        order.append(w)
        let r = await t.value
        guard kept[w]?.task == t else { return .gone }
        guard case .ready(_, _, let bytes) = r else { drop(w); return r }
        kept[w]?.bytes = bytes
        var total = kept.values.reduce(Int64(0)) { $0 + $1.bytes }
        // never the ones that may be on their way out right now
        for old in order.dropLast(4) where total > Self.limit { total -= kept[old]?.bytes ?? 0; drop(old) }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(AgentLinks.life))
            guard let self, self.kept[w]?.task == t else { return }
            self.drop(w)
        }
        return r
    }

    // MARK: What there is

    /// Reads names and types only. `cloud`: the files of this item in Drime.
    nonisolated static func offer(_ it: CatalogItem, _ stored: AgentStored?, original: Bool) -> AgentOffer {
        let video = it.asset.isVideo
        if let size = it.size, let room = freeSpace(), size * 2 + 200_000_000 > room {
            return .refused("There is not enough free space on the iPhone to prepare this file.")
        }
        var main = AgentFileOffer(part: video ? "video" : "photo", name: it.filename ?? "", mime: "", bytes: nil, width: it.width, height: it.height)
        var live: AgentFileOffer?
        if it.isLocal {
            guard let a = MediaSource.shared.phAsset(it.asset.id) else { return .missing }
            let res = PHAssetResource.assetResources(for: a)
            let first = res.first { $0.type == (video ? .video : .photo) }, edited = res.first { $0.type == (video ? .fullSizeVideo : .fullSizePhoto) }
            guard let r = original ? first : edited ?? first else { return .refused("Photos has no file for this item.") }
            main.name = name(first?.originalFilename ?? r.originalFilename, as: r.originalFilename)
            if original, edited != nil { main.width = nil; main.height = nil }
            if res.contains(where: { $0.type == .pairedVideo || $0.type == .fullSizePairedVideo }) {
                live = AgentFileOffer(part: "live_video", name: AgentFileName.with(main.name, ext: "MOV"), mime: "video/quicktime")
            }
        } else {
            guard let stored else { return .refused("The file is not known in Drime.") }
            let f = original ? stored.original : stored.current ?? stored.original
            main.name = f.name; main.bytes = f.bytes
            if original, stored.current != nil { main.width = nil; main.height = nil }
            if let l = stored.live { live = AgentFileOffer(part: "live_video", name: l.name, mime: l.mime, bytes: l.bytes) }
        }
        main.mime = AgentFileName.mime(main.name)
        return .files([main] + (live.map { [$0] } ?? []))
    }

    /// The name the photo was taken under, with the format of the file that is handed out.
    nonisolated private static func name(_ taken: String, as file: String) -> String {
        let ext = (file as NSString).pathExtension
        return ext.isEmpty || (taken as NSString).pathExtension.lowercased() == ext.lowercased() ? taken : AgentFileName.with(taken, ext: ext)
    }

    nonisolated private static func freeSpace() -> Int64? {
        try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    }

    // MARK: Making a file

    nonisolated private static func make(_ w: AgentFileWish, place: Bool) async -> AgentFile {
        let fm = FileManager.default
        let dir = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var done = false
        defer { if !done { try? fm.removeItem(at: dir) } }
        let file: URL
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            file = try await (w.part == "live_video" ? live(w, in: dir) : main(w, in: dir))
        } catch {
            Log.note("agents: a file could not be loaded (\(type(of: error)))")
            return .failed("The iPhone could not load this file from iCloud or Drime. Check its connection and try again.")
        }
        guard !Task.isCancelled else { return .gone }
        let photo = w.part == "photo"
        guard let out = await (photo ? picture(file, jpeg: w.jpeg, place: place) : video(file, place: place)) else {
            return .failed(photo && !w.jpeg ? "The place could not be removed from this file. Ask for it with format \"jpeg\"."
                : photo ? "This photo could not be converted." : "The place could not be removed from this video, and the owner does not share locations.")
        }
        guard !Task.isCancelled else { return .gone }
        guard let bytes = try? out.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0 else { return .failed("The file is empty.") }
        done = true
        return .ready(out, mime: AgentFileName.mime(out.lastPathComponent), bytes: Int64(bytes))
    }

    nonisolated private static func main(_ w: AgentFileWish, in dir: URL) async throws -> URL {
        let (source, name, temporary) = try await MediaSource.shared.namedOriginal(w.item, edited: !w.original)
        // a cached download keeps the original's suffix even if the edit changed the format; the name is right then
        var ext = temporary ? source.pathExtension : (name as NSString).pathExtension
        if ext.isEmpty { ext = "bin" }
        let file = dir.appendingPathComponent("file.\(ext)")
        if temporary { try FileManager.default.moveItem(at: source, to: file) } else { try FileManager.default.copyItem(at: source, to: file) }
        return file
    }

    nonisolated private static func live(_ w: AgentFileWish, in dir: URL) async throws -> URL {
        guard let it = MediaSource.shared.item(w.item) else { throw DrimeError.invalidResponse }
        let file = dir.appendingPathComponent("live.mov")
        if it.isLocal {
            guard let a = MediaSource.shared.phAsset(w.item) else { throw DrimeError.invalidResponse }
            let res = PHAssetResource.assetResources(for: a)
            let taken = res.first { $0.type == .pairedVideo }, edited = res.first { $0.type == .fullSizePairedVideo }
            guard let r = w.original ? taken : edited ?? taken else { throw DrimeError.invalidResponse }
            try await MediaSource.write(r, to: file, network: true)
        } else {
            guard let hash = it.liveHash else { throw DrimeError.invalidResponse }
            try await DrimeAPI.shared.download(hash, to: file)
        }
        return file
    }

    // MARK: Without the place

    /// nil: it cannot be converted, or the place cannot be taken out.
    nonisolated private static func picture(_ file: URL, jpeg: Bool, place: Bool) async -> URL? {
        let isJPEG = UTType(filenameExtension: file.pathExtension.lowercased())?.conforms(to: .jpeg) == true
        if jpeg, !isJPEG { return checked(await ShareService.prepare(file, ShareOptions(location: place, compatible: true)), place) }
        if place || !hasPlace(file) { return file }
        // the same picture data, only the description changes
        let copy = file.deletingLastPathComponent().appendingPathComponent("copy.\(file.pathExtension)")
        if let s = CGImageSourceCreateWithURL(file as CFURL, nil), let type = CGImageSourceGetType(s),
           let d = CGImageDestinationCreateWithURL(copy as CFURL, type, CGImageSourceGetCount(s), nil),
           CGImageDestinationCopyImageSource(d, s, [kCGImageMetadataShouldExcludeGPS: true] as CFDictionary, nil), !hasPlace(copy) {
            try? FileManager.default.removeItem(at: file)
            return copy
        }
        try? FileManager.default.removeItem(at: copy)
        return checked(await ShareService.prepare(file, ShareOptions(location: false)), false)
    }

    nonisolated private static func checked(_ f: URL?, _ place: Bool) -> URL? {
        guard let f, place || !hasPlace(f) else { return nil }
        return f
    }

    /// Unreadable counts as yes: it is not handed out then.
    nonisolated private static func hasPlace(_ f: URL) -> Bool {
        guard let s = CGImageSourceCreateWithURL(f as CFURL, nil), CGImageSourceGetCount(s) > 0 else { return true }
        for i in 0..<CGImageSourceGetCount(s) {
            let p = CGImageSourceCopyPropertiesAtIndex(s, i, nil) as? [CFString: Any]
            if let g = p?[kCGImagePropertyGPSDictionary] as? [CFString: Any], g[kCGImagePropertyGPSLatitude] != nil || g[kCGImagePropertyGPSLongitude] != nil { return true }
            if let words = p?[kCGImagePropertyIPTCDictionary] as? [CFString: Any], ShareService.placeNames.contains(where: { words[$0] != nil }) { return true }
            if let m = CGImageSourceCopyMetadataAtIndex(s, i, nil),
               CGImageMetadataCopyTagWithPath(m, nil, "exif:GPSLatitude" as CFString) != nil ||
               CGImageMetadataCopyTagWithPath(m, nil, "exif:GPSLongitude" as CFString) != nil { return true }
        }
        return false
    }

    nonisolated private static func video(_ file: URL, place: Bool) async -> URL? {
        if place { return file }
        if await !hasPlace(video: file) { return file }
        guard let ex = AVAssetExportSession(asset: AVURLAsset(url: file), presetName: AVAssetExportPresetPassthrough) else { return nil }
        ex.metadataItemFilter = .forSharing()
        let ext = file.pathExtension.lowercased()
        let out = file.deletingLastPathComponent().appendingPathComponent("copy.\(file.pathExtension)")
        do { try await ex.export(to: out, as: ext == "mp4" ? .mp4 : ext == "m4v" ? .m4v : .mov) } catch { return nil }
        guard await !hasPlace(video: out) else { return nil }
        try? FileManager.default.removeItem(at: file)
        return out
    }

    nonisolated private static func hasPlace(video f: URL) async -> Bool {
        let asset = AVURLAsset(url: f)
        let places: [AVMetadataIdentifier] = [.commonIdentifierLocation, .quickTimeMetadataLocationISO6709, .quickTimeUserDataLocationISO6709]
        func mentionsLocation(_ items: [AVMetadataItem]) -> Bool {
            items.contains { m in m.commonKey == .commonKeyLocation || (m.identifier.map { places.contains($0) } ?? false) }
        }
        guard let l = try? await asset.load(.metadata) else { return true }
        if mentionsLocation(l) { return true }
        guard let tracks = try? await asset.load(.tracks) else { return true }
        for track in tracks {
            guard let tm = try? await track.load(.metadata) else { return true }
            if mentionsLocation(tm) { return true }
        }
        return false
    }
}
