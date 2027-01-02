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

    /// Returns the new item's ID.
    static func add(_ file: URL, video: Bool = false, from id: String, as kind: Kind) async throws -> String {
        let index = PhotoIndex.shared, api = ImmichClient.shared
        guard let source = index.anyItem(id) else { throw LocalServer.Failure.notFound }
        let dto = try await api.asset(id)
        let new = try await Actions.add(file: file, video: video, created: source.taken, location: dto.exifInfo?.place.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) },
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
