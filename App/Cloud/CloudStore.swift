import Foundation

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
}

protocol CloudStore: Sendable {
    /// Its own trash lists, restores and deletes single files and keeps them 30 days.
    var hasTrash: Bool { get }
    /// Every file in Fotos' folder, those in `.fotos-trash` too; not what is in the cloud's own trash
    func files() async throws -> [CloudFile]
    func file(at path: String) async throws -> CloudFile?
    /// A new file. Where something has the name: `CloudError.nameTaken`, also where the cloud would replace it by itself.
    func create(_ source: URL, at path: String) async throws -> CloudFile
    /// By the cloud's own checksum, else by reading the file back
    func sha256(of file: CloudFile) async throws -> String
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
    static func put(_ source: URL, sha256: String, at path: String, others: Set<String> = [], in store: any CloudStore) async throws -> CloudFile {
        for n in 0..<tries {
            let p = numbered(path, n)
            if let there = try await store.file(at: p) {
                if !others.contains(there.id), try await store.sha256(of: there) == sha256 { return there }
                continue
            }
            let made: CloudFile
            do { made = try await store.create(source, at: p) } catch CloudError.nameTaken { continue }   // taken meanwhile
            guard try await store.sha256(of: made) == sha256 else {
                try await store.purge(made)     // our own upload of a moment ago
                throw CloudError.integrity
            }
            return made
        }
        throw CloudError.nameTaken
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
