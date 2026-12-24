import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#if os(iOS) && canImport(MediaIntelligence)
import MediaIntelligence
#endif

/// Apple's own face grouping (Media Intelligence, iOS 27), all on the iPhone. The framework finds the faces, tells people
/// apart and keeps its data in a folder only it may touch; it knows no names and cannot be corrected, that is `FaceStore`'s.
/// It reads picture files only, so every photo is written to a temporary one first.
enum ApplePeople {
    /// iOS 27 with the framework in the build. It does not work in the simulator.
    static let available: Bool = {
        #if os(iOS) && canImport(MediaIntelligence) && !targetEnvironment(simulator)
        if #available(iOS 27, *) { return true }
        #endif
        return false
    }()

    struct Unavailable: LocalizedError { var errorDescription: String? { "Apple’s face grouping needs iOS 27." } }

    /// Which of these photos Apple's data does not have (its folder was lost, or the app ended while writing).
    static func missing(_ assets: Set<String>) async throws -> [String] {
        #if os(iOS) && canImport(MediaIntelligence)
        if #available(iOS 27, *) { return try await Analyzer.shared.missing(assets) }
        #endif
        throw Unavailable()
    }

    /// Looks for faces in these pictures (asset ID → file); photos looked at before are replaced.
    static func add(_ files: [String: URL]) async throws -> [String: [DetectedFace]] {
        #if os(iOS) && canImport(MediaIntelligence)
        if #available(iOS 27, *) { return try await Analyzer.shared.add(files) }
        #endif
        throw Unavailable()
    }

    static func remove(_ assets: [String]) async throws {
        #if os(iOS) && canImport(MediaIntelligence)
        if #available(iOS 27, *) { return try await Analyzer.shared.remove(assets) }
        #endif
        throw Unavailable()
    }

    /// A face with Apple's name for it, and the group it is in (`box` as Apple gives it)
    struct Grouped: Sendable { let id: String; let group: String; let asset: String; let box: CGRect }

    /// Groups all faces (at once when nothing is new). `assets`: the photos Apple may know.
    static func group(_ assets: Set<String>) async throws -> [Grouped] {
        #if os(iOS) && canImport(MediaIntelligence)
        if #available(iOS 27, *) { return try await Analyzer.shared.group(assets) }
        #endif
        throw Unavailable()
    }

    /// Where Apple sees faces in a picture; nothing is kept.
    static func boxes(_ file: URL) async throws -> [CGRect] {
        #if os(iOS) && canImport(MediaIntelligence)
        if #available(iOS 27, *) { return try await Analyzer.shared.boxes(file) }
        #endif
        throw Unavailable()
    }

    static func startOver() async throws {
        #if os(iOS) && canImport(MediaIntelligence)
        if #available(iOS 27, *) { return try await Analyzer.shared.startOver() }
        #endif
        throw Unavailable()
    }

    // MARK: Files

    static let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("faces", isDirectory: true)

    static func clean() {
        try? FileManager.default.removeItem(at: temporary)
        try? FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    }

    /// The picture upright, so that the face boxes fit it whatever its orientation was.
    static func write(_ image: CGImage) -> URL? {
        let url = temporary.appendingPathComponent(UUID().uuidString + ".jpg")
        guard let to = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(to, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        return CGImageDestinationFinalize(to) ? url : nil
    }
}

#if os(iOS) && canImport(MediaIntelligence)
@available(iOS 27, *)
extension ApplePeople {
    actor Analyzer {
        static let shared = Analyzer()
        private var made: FaceGroupAnalyzer?

        private static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drime/faces-apple", isDirectory: true)

        private func analyzer() throws -> FaceGroupAnalyzer {
            if let made { return made }
            try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true,
                                                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            let a = try FaceGroupAnalyzer(workingDirectory: Self.folder)
            made = a
            return a
        }

        func missing(_ assets: Set<String>) async throws -> [String] {
            var left = Dictionary(uniqueKeysWithValues: assets.map { (MediaIntelligenceImageAsset.ID($0), $0) })
            for try await id in try analyzer().allAssetIDs { left[id] = nil }
            return Array(left.values)
        }

        func add(_ files: [String: URL]) async throws -> [String: [DetectedFace]] {
            let ids = Dictionary(uniqueKeysWithValues: files.keys.map { (MediaIntelligenceImageAsset.ID($0), $0) })
            let assets = files.map { MediaIntelligenceImageAsset(id: .init($0.key), kind: .url($0.value)) }
            var out: [String: [DetectedFace]] = [:]
            for try await (id, faces) in try await analyzer().insertOrUpdateAssets(assets) {
                guard let asset = ids[id] else { continue }
                out[asset] = faces.map { f in
                    DetectedFace(x: Float(f.bounds.minX), y: Float(f.bounds.minY), w: Float(f.bounds.width), h: Float(f.bounds.height),
                                 quality: 1, apple: f.id.rawValue)
                }
            }
            return out
        }

        func remove(_ assets: [String]) async throws { try await analyzer().deleteAssets(assets.map { .init($0) }) }

        func group(_ assets: Set<String>) async throws -> [Grouped] {
            let a = try analyzer()
            try await a.update()
            let ids = Dictionary(uniqueKeysWithValues: assets.map { (MediaIntelligenceImageAsset.ID($0), $0) })
            var out: [Grouped] = []
            for try await (group, faces) in a.allFacesByEntityID {
                for f in faces { out.append(Grouped(id: f.id.rawValue, group: group.rawValue, asset: ids[f.assetID] ?? "", box: f.bounds)) }
            }
            return out
        }

        func boxes(_ file: URL) async throws -> [CGRect] {
            var out: [CGRect] = []
            let asset = MediaIntelligenceImageAsset(id: .init("look-" + UUID().uuidString), kind: .url(file))
            for try await (_, faces) in try await analyzer().identifyFaces(in: [asset]) { out += faces.map(\.bounds) }
            return out
        }

        func startOver() async throws { try await analyzer().deleteAllAssets() }
    }
}
#endif
