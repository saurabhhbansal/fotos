import Foundation

/// A folder on a USB drive or card, picked by the owner; Fotos' files lie in "Fotos" inside it. The app holds the access to the
/// folder (security-scoped) while this is used. A file is written under a passing name and renamed, never onto another one.
/// A drive that is not there is `CloudError.offline`, never an empty one. Not yet tried with a real drive.
actor USBStore: CloudStore {
    typealias Copy = @Sendable (URL, URL) throws -> Void

    private static let passing = (start: ".fotos-", end: ".part")
    private let root: URL, top: URL, hash: FileHasher, copy: Copy

    init(root: URL, hash: @escaping FileHasher, copy: @escaping Copy = { try FileManager.default.copyItem(at: $0, to: $1) }) {
        self.root = root
        self.top = root.appendingPathComponent("Fotos", isDirectory: true)
        self.hash = hash
        self.copy = copy
    }

    // MARK: Names

    /// A name as a drive formatted for Windows (exFAT, FAT) takes it: what it doesn't, as %XX
    static func onDrive(_ name: String) -> String {
        var out = ""
        for c in name.unicodeScalars {
            if c.value < 0x20 || "\"*:<>?\\|%".unicodeScalars.contains(c) { out += String(format: "%%%02X", c.value) }
            else { out.unicodeScalars.append(c) }
        }
        // a dot or space at the end is dropped by these drives
        if let last = out.last, last == "." || last == " " { out = out.dropLast() + (last == "." ? "%2E" : "%20") }
        return out
    }
    static func fromDrive(_ name: String) -> String { name.removingPercentEncoding ?? name }

    // MARK: The drive

    private var disk: FileManager { .default }

    private func plugged() throws {
        var folder: ObjCBool = false
        guard disk.fileExists(atPath: root.path, isDirectory: &folder), folder.boolValue else { throw CloudError.offline }
    }
    /// Runs work on the drive and says what went wrong in the cloud's terms
    private func onTheDrive<T>(_ work: () throws -> T) throws -> T {
        try plugged()
        do { return try work() } catch let e as CloudError { throw e } catch {
            try plugged()       // pulled out while it ran
            let e = error as NSError
            if e.code == CocoaError.fileWriteOutOfSpace.rawValue || (e.domain == NSPOSIXErrorDomain && e.code == 28)
                || ((e.userInfo[NSUnderlyingErrorKey] as? NSError)?.code == 28) { throw CloudError.full }
            throw CloudError.failed(e.code)
        }
    }

    private func url(_ id: String) -> URL { top.appendingPathComponent(id) }
    private func size(_ url: URL) throws -> Int64 { (try disk.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0 }
    private func file(_ id: String) throws -> CloudFile {
        CloudFile(id: id, path: id.split(separator: "/").map { Self.fromDrive(String($0)) }.joined(separator: "/"), size: try size(url(id)))
    }

    /// The names on the drive of a path, as they are written there: these drives take "Trip" and "trip" for one
    private func actual(_ path: String) throws -> String? {
        var at = top, names: [String] = []
        for part in path.split(separator: "/") {
            let want = Self.onDrive(String(part))
            guard disk.fileExists(atPath: at.appendingPathComponent(want).path) else { return nil }
            let there = try disk.contentsOfDirectory(atPath: at.path)
            let name = there.first { $0 == want } ?? there.first { $0.lowercased() == want.lowercased() } ?? want
            names.append(name)
            at.appendPathComponent(name)
        }
        return names.joined(separator: "/")
    }

    private func walk(_ folder: String, into out: inout [CloudFile]) throws {
        let at = folder.isEmpty ? top : url(folder)
        for name in try disk.contentsOfDirectory(atPath: at.path).sorted() {
            if name.hasPrefix("._") || name == ".DS_Store" { continue }        // a Mac's notes beside files
            let id = folder.isEmpty ? name : "\(folder)/\(name)"
            if name.hasPrefix(Self.passing.start) && name.hasSuffix(Self.passing.end) {
                try? disk.removeItem(at: url(id))                              // left by a copy that was cut off
                continue
            }
            var isFolder: ObjCBool = false
            guard disk.fileExists(atPath: url(id).path, isDirectory: &isFolder) else { continue }
            if isFolder.boolValue { try walk(id, into: &out) } else { out.append(try file(id)) }
        }
    }

    // MARK: CloudStore

    func files() async throws -> [CloudFile] {
        try onTheDrive {
            var out: [CloudFile] = []
            if disk.fileExists(atPath: top.path) { try walk("", into: &out) }
            return out
        }
    }

    func file(at path: String) async throws -> CloudFile? {
        try onTheDrive {
            guard let id = try actual(path) else { return nil }
            var isFolder: ObjCBool = false
            guard disk.fileExists(atPath: url(id).path, isDirectory: &isFolder), !isFolder.boolValue else { return nil }
            return try file(id)
        }
    }

    /// Where a new file or a moved one goes: its folder is made, and nothing may have its name
    private func free(_ path: String) throws -> URL {
        var parts = path.split(separator: "/").map { Self.onDrive(String($0)) }
        let name = parts.removeLast()
        let folder = parts.reduce(top) { $0.appendingPathComponent($1, isDirectory: true) }
        try disk.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(name)
        if disk.fileExists(atPath: target.path) { throw CloudError.nameTaken }
        return target
    }

    func create(_ source: URL, at path: String) async throws -> CloudFile {
        try onTheDrive {
            let target = try free(path)
            let passing = target.deletingLastPathComponent().appendingPathComponent(Self.passing.start + UUID().uuidString + Self.passing.end)
            defer { try? disk.removeItem(at: passing) }
            try copy(source, passing)
            let handle = try FileHandle(forWritingTo: passing)
            defer { try? handle.close() }
            try handle.synchronize()        // on the drive, not only on its way there
            try disk.moveItem(at: passing, to: target)
            guard let id = try actual(path) else { throw CloudError.integrity }
            return try file(id)
        }
    }

    /// The drive tells no checksum: the file on it is read
    func digest(of file: CloudFile) async throws -> FileDigest {
        try onTheDrive {
            guard disk.fileExists(atPath: url(file.id).path) else { throw CloudError.notFound }
            return try hash(url(file.id))
        }
    }

    func download(_ file: CloudFile, to target: URL) async throws {
        try onTheDrive {
            guard disk.fileExists(atPath: url(file.id).path) else { throw CloudError.notFound }
            try? disk.removeItem(at: target)
            try disk.copyItem(at: url(file.id), to: target)
        }
    }

    func move(_ file: CloudFile, to path: String) async throws -> CloudFile {
        try onTheDrive {
            guard disk.fileExists(atPath: url(file.id).path) else { throw CloudError.notFound }
            try disk.moveItem(at: url(file.id), to: try free(path))
            guard let id = try actual(path) else { throw CloudError.integrity }
            return try self.file(id)
        }
    }

    func purge(_ file: CloudFile) async throws {
        try onTheDrive {
            if disk.fileExists(atPath: url(file.id).path) { try disk.removeItem(at: url(file.id)) }
        }
    }

    // A drive has no trash that is Fotos' to use: its own is.
    nonisolated var hasTrash: Bool { false }
    func trashed() async throws -> [CloudTrashed] { [] }
    func trash(_ file: CloudFile) async throws { throw CloudError.notFound }
    func restore(_ file: CloudFile) async throws { throw CloudError.notFound }
}
