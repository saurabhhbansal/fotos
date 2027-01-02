import CoreLocation
import Foundation

/// A photo or video made from one in the library: a duplicate, an edit that is saved as a copy, a frame, the motion of a Live Photo.
/// All of them keep its time and place, and stay hidden if it is.
@MainActor
enum MadeItem {
    /// What is added to the name. The backup takes two files with one name and one capture time for the same photo, so each gets a name of its own.
    enum Kind: String {
        case copy, frame, video
        /// A copy is also in the same albums, and a favorite like it.
        var joins: Bool { self == .copy }
    }

    /// A photo once more, as it looks now: the same picture with its HDR, transparency, depth or animation, and the motion of a Live Photo.
    @discardableResult
    static func duplicate(_ a: Asset) async throws -> String {
        let source = try await MediaSource.shared.namedOriginal(a.id, edited: true)
        defer { if source.temporary { try? FileManager.default.removeItem(at: source.url) } }
        let motion: URL?
        if let m = a.livePhotoVideoId {
            motion = await MediaSource.shared.liveFile(m)
            guard motion != nil else { throw DrimeError.invalidResponse }       // not a still without a word
        } else { motion = nil }
        try Task.checkCancellation()
        let ext = (source.name as NSString).pathExtension
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("new-\(UUID().uuidString).\(ext.isEmpty ? source.url.pathExtension : ext)")
        defer { try? FileManager.default.removeItem(at: f) }
        try await EditWork.run { Result { try ownFile(of: source.url, at: f) } }.get()
        return try await add(f, motion: motion, from: a.id, as: .copy)
    }
    /// The backup knows files by their bytes and would take the copy for the photo itself (the two could not be freed, hidden or deleted on their own).
    /// So it gets a few of its own at the end: a "free" box, which HEIC files may hold anywhere, and which other formats don't read any more.
    nonisolated static func ownFile(of source: URL, at f: URL) throws {
        try FileManager.default.copyItem(at: source, to: f)
        let h = try FileHandle(forWritingTo: f)
        defer { try? h.close() }
        try h.seekToEnd()
        let own = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        try h.write(contentsOf: Data([0, 0, 0, UInt8(8 + own.count)]) + Data("free".utf8) + own)
    }

    /// Returns the new item's ID.
    static func add(_ file: URL, motion: URL? = nil, video: Bool = false, from id: String, as kind: Kind) async throws -> String {
        let index = PhotoIndex.shared, api = ImmichClient.shared
        guard let source = index.anyItem(id) else { throw LocalServer.Failure.notFound }
        let dto = try await api.asset(id)
        let new = try await Actions.add(file: file, motion: motion, video: video, created: source.taken, location: dto.exifInfo?.place.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) },
                                        name: name(after: dto.originalFileName, kind, ext: file.pathExtension))
        index.rebuild()
        await index.settled()
        if kind.joins { try? await api.passOn(from: id, to: new) }
        await PrivateHide.inherit(from: id, to: new)
        return new
    }

    static func add(_ data: Data, ext: String = "jpg", from id: String, as kind: Kind) async throws -> String {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("new-\(UUID().uuidString).\(ext)")
        defer { try? FileManager.default.removeItem(at: f) }
        try data.write(to: f)
        return try await add(f, video: kind == .video, from: id, as: kind)
    }

    private static func name(after original: String?, _ kind: Kind, ext: String) -> String {
        let taken = Set(Ledger.shared.records.values.map { CatalogRules.plainStem($0.nameInPhotos ?? $0.name) } + PhotoIndex.shared.items.values.compactMap { $0.filename.map(CatalogRules.plainStem) })
        return CatalogRules.madeName(after: original ?? "", kind.rawValue, ext: ext) { !taken.contains($0) }
    }
}
