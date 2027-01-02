import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

// A cloud or drive besides today's Drime code, and what is done with files there (docs/devices-format.md, section 10).
// Foundation only – tested by scripts/check-clouds.swift against a stand-in.

struct CloudFile: Equatable, Sendable {
    /// The cloud's own ID, meaningful on that cloud only
    var id: String
    /// Below Fotos' folder there: "Camera uploads/iPhone/IMG_0001.HEIC"
    var path: String
    var size: Int64
}

enum CloudError: Error, Equatable {
    case nameTaken, notFound, offline, signedOut, full, integrity
    /// Anything else the cloud answered: its own code
    case failed(Int)
}

/// The size and checksums of a file. Each cloud tells its own kind; two are compared by a kind both have.
struct FileDigest: Equatable, Sendable, Codable {
    var size: Int64
    var sha256: String? = nil
    var sha1: String? = nil
    var md5: String? = nil
    /// Dropbox's own: the SHA-256 of the SHA-256 of each 4 MiB
    var dropbox: String? = nil
    /// OneDrive's own (`QuickXorHash`), in hex
    var quickXor: String? = nil

    /// nil: there is no kind of checksum both have
    func same(as other: FileDigest) -> Bool? {
        if size != other.size { return false }
        for kind in [\FileDigest.sha256, \.sha1, \.md5, \.dropbox, \.quickXor] {
            if let a = self[keyPath: kind], let b = other[keyPath: kind] { return a.lowercased() == b.lowercased() }
        }
        return nil
    }

    #if canImport(CryptoKit)
    /// Every kind of a file, read once
    static func of(_ url: URL) throws -> FileDigest {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var size: Int64 = 0, a = SHA256(), b = Insecure.SHA1(), c = Insecure.MD5(), x = QuickXorHash()
        let block = 4 << 20
        var blocks = SHA256(), current = SHA256(), filled = 0
        while try autoreleasepool(invoking: {
            guard let chunk = try file.read(upToCount: block), !chunk.isEmpty else { return false }
            size += Int64(chunk.count); a.update(data: chunk); b.update(data: chunk); c.update(data: chunk)
            chunk.withUnsafeBytes { x.update($0) }
            var rest = chunk[...]
            while !rest.isEmpty {
                let piece = rest.prefix(block - filled)
                current.update(data: piece); filled += piece.count; rest = rest.dropFirst(piece.count)
                if filled == block { blocks.update(data: Data(current.finalize())); current = SHA256(); filled = 0 }
            }
            return true
        }) {}
        if filled > 0 { blocks.update(data: Data(current.finalize())) }
        func hex(_ d: some Sequence<UInt8>) -> String { d.map { String(format: "%02x", $0) }.joined() }
        return FileDigest(size: size, sha256: hex(a.finalize()), sha1: hex(b.finalize()), md5: hex(c.finalize()),
                          dropbox: hex(blocks.finalize()), quickXor: hex(x.final()))
    }
    #endif
}
/// Reads a file's size and checksums (`FileDigest.of` in the app)
typealias FileHasher = @Sendable (URL) throws -> FileDigest

protocol CloudStore: Sendable {
    /// Its own trash lists, restores and deletes single files and keeps them 30 days.
    var hasTrash: Bool { get }
    /// Every file in Fotos' folder, those in `.fotos-trash` too; not what is in the cloud's own trash
    func files() async throws -> [CloudFile]
    func file(at path: String) async throws -> CloudFile?
    /// A new file. Where something has the name: `CloudError.nameTaken`, also where the cloud would replace it by itself.
    func create(_ source: URL, at path: String) async throws -> CloudFile
    /// The size and the checksums the cloud tells by itself
    func digest(of file: CloudFile) async throws -> FileDigest
    func download(_ file: CloudFile, to url: URL) async throws
    /// Never onto another file: `CloudError.nameTaken`
    func move(_ file: CloudFile, to path: String) async throws -> CloudFile
    /// For good
    func purge(_ file: CloudFile) async throws
    // The cloud's own trash (`hasTrash`), with the time each file went in
    func trashed() async throws -> [CloudTrashed]
    func trash(_ file: CloudFile) async throws
    func restore(_ file: CloudFile) async throws
}

/// A file in the trash, the cloud's or Fotos' own
struct CloudTrashed: Equatable, Sendable {
    var file: CloudFile
    /// Where it was
    var path: String
    var at: Double
}

enum CloudFiles {
    static let trashFolder = ".fotos-trash"
    static let keepDays = 30.0

    /// "a/IMG_0001.JPG", 2 → "a/IMG_0001 (2).JPG"; 0 is the path itself
    static func numbered(_ path: String, _ n: Int) -> String {
        guard n > 0 else { return path }
        let start = path.lastIndex(of: "/").map { path.index(after: $0) } ?? path.startIndex
        let name = path[start...]
        let dot = name.lastIndex(of: ".").flatMap { $0 == name.startIndex ? nil : $0 } ?? name.endIndex
        return "\(path[..<start])\(name[..<dot]) (\(n))\(name[dot...])"
    }
    /// Names tried before it is given up
    private static let tries = 100

    /// Puts a file at `path` or beside it: never over another one, and proven by the cloud before it counts. A file with the same
    /// content that is there already (an upload whose answer got lost) is taken as it is, unless it is another photo's (`others`).
    static func put(_ source: URL, is digest: FileDigest, at path: String, others: Set<String> = [], in store: any CloudStore,
                    hash: FileHasher) async throws -> CloudFile {
        for n in 0..<tries {
            let p = numbered(path, n)
            if let there = try await store.file(at: p) {
                if !others.contains(there.id), try await proves(there, is: digest, in: store, hash: hash) { return there }
                continue
            }
            let made: CloudFile
            do { made = try await store.create(source, at: p) } catch CloudError.nameTaken { continue }   // taken meanwhile
            guard try await proves(made, is: digest, in: store, hash: hash) else {
                try await store.purge(made)     // our own upload of a moment ago
                throw CloudError.integrity
            }
            return made
        }
        throw CloudError.nameTaken
    }

    /// Does the cloud hold these bytes? By its own checksum, else by reading the file back.
    static func proves(_ file: CloudFile, is digest: FileDigest, in store: any CloudStore, hash: FileHasher) async throws -> Bool {
        if let same = try await store.digest(of: file).same(as: digest) { return same }
        let back = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-check-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: back) }
        try await store.download(file, to: back)
        return try hash(back).same(as: digest) == true
    }

    private static func move(_ file: CloudFile, near path: String, in store: any CloudStore) async throws {
        for n in 0..<tries {
            do { _ = try await store.move(file, to: numbered(path, n)); return } catch CloudError.nameTaken {}
        }
        throw CloudError.nameTaken
    }

    static func trash(_ file: CloudFile, in store: any CloudStore, now: Double) async throws {
        if store.hasTrash { try await store.trash(file) }
        else { try await move(file, near: "\(trashFolder)/\(Int64(now))/\(file.path)", in: store) }
    }
    static func restore(_ t: CloudTrashed, in store: any CloudStore) async throws {
        if store.hasTrash { try await store.restore(t.file) } else { try await move(t.file, near: t.path, in: store) }
    }
    /// A file of `files()` that lies in Fotos' own trash. nil: it doesn't
    static func inOwnTrash(_ file: CloudFile) -> CloudTrashed? {
        let p = file.path.split(separator: "/", maxSplits: 2).map(String.init)
        guard p.count == 3, p[0] == trashFolder, let at = Double(p[1]) else { return nil }
        return CloudTrashed(file: file, path: p[2], at: at)
    }
    static func expired(_ t: CloudTrashed, now: Double) -> Bool { now - t.at >= keepDays * 86_400 }
}
