import Foundation
import CryptoKit

/// The analysis kept in Drime, in the app's folder (`AppFolder`): JSON, keyed by the photos' SHA-256. Each device writes parts of its own
/// (`AnalysisParts`); analysis-v1.lzfse, one file for all devices, is of earlier versions and only read. Platform-neutral so the live check
/// runs exactly this code against Drime.
enum AnalysisFile {
    static let fileName = "analysis-v1.lzfse"
    /// Face alignment version: 3 = face-box framing, refined by landmarks only where they agree with the box
    /// (1 fed the model rotated one-eye crops; 2 still mixed framings). A higher version re-analyses face photos.
    static let faceAlignment = 3

    struct SyncFace: Codable, Sendable, Equatable {
        var x: Float, y: Float, w: Float, h: Float, q: Float
        var e: String?          // identity vector, 8-bit, base64
        var p: String?          // person
        var m: Bool?            // assigned by hand
        var r: [String]?        // not these people
        var v: String?          // embedding of a model other than SFace (earlier versions compare every `e` they find)
        var k: String?          // the face model that made it (FaceModel.id); nil: SFace
        var n: Float?           // strength
        var c: Float?           // capture quality
        var px: Float?          // width in pixels

        init(x: Float, y: Float, w: Float, h: Float, q: Float, e: String?, p: String?, m: Bool?, r: [String]?) {
            self.x = x; self.y = y; self.w = w; self.h = h; self.q = q; self.e = e; self.p = p; self.m = m; self.r = r
        }

        init(_ f: FaceRecord) {
            let packed = f.face.embedding.map(AnalysisFile.pack), other = f.face.model.map { $0 != FaceModel.sface.id } ?? false
            self.init(x: f.face.x, y: f.face.y, w: f.face.w, h: f.face.h, q: f.face.quality, e: other ? nil : packed,
                      p: f.person, m: f.manual ? true : nil, r: f.rejected.isEmpty ? nil : f.rejected)
            v = other ? packed : nil
            k = f.face.model; n = f.face.strength; c = f.face.captureQuality; px = f.face.pixels
        }

        var face: DetectedFace {
            let vector = (v ?? e).flatMap(AnalysisFile.unpack)
            return DetectedFace(x: x, y: y, w: w, h: h, quality: q, embedding: vector, captureQuality: c,
                                model: v == nil ? nil : k, pixels: px, strength: n, triedWith: v == nil ? nil : k)
        }
    }

    struct File: Codable, Sendable {
        var version: Int
        var items: [String: ContentAnalysis]
        var faces: [String: [SyncFace]]?
        var people: [PersonRecord]?
        /// MobileCLIP picture vectors (CLIPEncoder.pack), base64
        var clip: [String: String]?
        /// Face alignment the vectors were made with; files without it (version 1 alignment) carry unusable face
        /// vectors and are not adopted for faces (labels, text and picture vectors still are).
        var faceAlignment: Int?
        /// Only in parts: whose, which one, and whether it holds everything (the ones before it say nothing more)
        var device: String?
        var part: Int?
        var base: Bool?
        /// What the device looked for ("labels", "text", "faces"); nil: all of it
        var finds: [String]?
        /// The model of the picture vectors; nil: MobileCLIP
        var clipModel: String?

        /// A photo without labels would count as looked at, and vectors of another model can't be compared.
        var usable: File {
            var f = self
            if let finds, !finds.contains("labels") { f.items = [:] }
            if let clipModel, clipModel != AnalysisFile.clipModel { f.clip = nil }
            return f
        }
        var hasPeople: Bool { people?.isEmpty == false || faces?.isEmpty == false }
        var withoutPeople: File {
            var f = self
            f.faces = nil; f.people = nil; f.items = f.items.mapValues(\.withoutFaces)
            return f
        }

        /// The next part of the same device: what it says counts, about people only if it says anything about them.
        mutating func add(_ n: File) {
            let tells = n.people != nil
            for (sha, a) in n.items {
                var a = a
                if !tells, let old = items[sha] { a.faces = old.faces; a.facePass = old.facePass; a.faceEdge = old.faceEdge }
                items[sha] = a
            }
            for (sha, v) in n.clip ?? [:] { clip = clip ?? [:]; clip?[sha] = v }
            guard tells else { return }
            // faces cut out the older way are of no use beside the new ones
            if (faceAlignment ?? 1) < (n.faceAlignment ?? 1) { faces = nil }
            if (n.faceAlignment ?? 1) >= (faceAlignment ?? 1) {
                var all = faces ?? [:]
                for sha in n.items.keys { all[sha] = nil }      // looked at again, and nobody is in it any more
                for (sha, f) in n.faces ?? [:] { all[sha] = f }
                faces = all; faceAlignment = n.faceAlignment
            }
            // the new list is whole, but faces of photos that are gone from the device may belong to somebody only the old one knows
            let named = Set((n.people ?? []).map(\.id)), used = Set((faces ?? [:]).values.flatMap { $0.compactMap(\.p) })
            people = (n.people ?? []) + (people ?? []).filter { !named.contains($0.id) && used.contains($0.id) }
        }
    }

    static let clipModel = "mobileclip"

    static func pack(_ v: [Float]) -> String { DetectedFace.pack(v) }
    static func unpack(_ s: String) -> [Float]? { DetectedFace.unpack(s) }

    static func encode(_ f: File) throws -> Data {
        try (JSONEncoder().encode(f) as NSData).compressed(using: .lzfse) as Data
    }

    static func decode(_ packed: Data) throws -> File {
        let raw = try (packed as NSData).decompressed(using: .lzfse) as Data
        return try JSONDecoder().decode(File.self, from: raw)
    }

    /// A part (raw deflate, which every platform can read) or the file of earlier versions
    static func encodePart(_ f: File) throws -> Data {
        try (JSONEncoder().encode(f) as NSData).compressed(using: .zlib) as Data
    }
    static func decode(_ packed: Data, name: String) throws -> File {
        guard name.hasSuffix(AnalysisParts.ending) else { return try decode(packed) }
        return try JSONDecoder().decode(File.self, from: (packed as NSData).decompressed(using: .zlib) as Data)
    }

    /// The copies in the folder, newest first (Drime may have renamed one on a name clash).
    static func copies(in folder: DrimeEntry) async throws -> [DrimeEntry] {
        let stem = (fileName as NSString).deletingPathExtension
        return try await DrimeAPI.shared.children(of: folder).filter { !$0.isFolder && $0.name.hasPrefix(stem) }
            .sorted { $0.id > $1.id }
    }

    static func download(_ entry: DrimeEntry) async throws -> File {
        try decode(try await DrimeAPI.shared.data(entry.hash))
    }

    /// Uploads a new copy, then moves the older ones to the Drime trash.
    /// `proven`: only once Drime has confirmed that it holds the new one.
    @discardableResult
    static func upload(_ packed: Data, as name: String = fileName, to folder: DrimeEntry, replacing old: [DrimeEntry], proven: Bool = false) async throws -> DrimeEntry {
        let api = DrimeAPI.shared
        let dir = FileManager.default.temporaryDirectory
        let file = dir.appendingPathComponent("analysis-\(UUID().uuidString)")
        let body = dir.appendingPathComponent("analysis-body-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: body) }
        try packed.write(to: file)
        let sha = SHA256.hash(data: packed).map { String(format: "%02x", $0) }.joined()
        let up = DrimeAPI.Upload(file: file, name: name, size: Int64(packed.count), mime: "application/octet-stream",
                                 parentID: folder.id, sha256: sha, lastModified: Int64(Date().timeIntervalSince1970 * 1000), workspace: folder.workspaceId ?? 0)
        let entry: DrimeEntry
        if up.size >= DrimeAPI.multipartCutoff {
            entry = try await api.multipartUpload(up) { _ in }
        } else {
            let req = try api.directUploadRequest(up, body: body)
            let (d, resp) = try await api.upload(req, body: body, on: .shared)
            entry = try DrimeAPI.uploadResult(d, resp)
        }
        if proven, try await !api.verify(entry.id, sha256: sha) { throw DrimeError.integrity }
        let stale = old.filter { $0.id != entry.id }
        if !stale.isEmpty { try? await api.trash(stale.map(\.id)) }
        return entry
    }
}
