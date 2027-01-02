import CryptoKit
import Foundation
import SQLite3

/// The file in which one Fotos app hands everything it keeps on the iPhone to another one (`MoveArchive`): iOS gives every app ID a place of
/// its own that no other app can read. This part knows the file and what goes into it; no UIKit, tested by scripts/check-move.swift.
///
/// `FOTOSMOVE1\n`, then for each file: length of its name (UInt32), name, last change (seconds since 1970, Double), size (UInt64), its bytes. A name of
/// length 0 ends the list, then follows the SHA-256 of everything before. Numbers are little-endian. The first file is `info.json`, the second `settings.plist`.
/// `support/…` belongs into Application Support, `shared/…` into the folder app and share extension have together.
enum MoveBox {
    struct Info: Codable, Equatable, Sendable {
        var version = 1
        /// Of the app that wrote it: an older app may not know everything a newer one keeps
        var build: Int
        var app: String
        /// Seconds since 1970
        var saved: Double
        /// localIdentifiers of some photos. They are only the same on the same iPhone.
        var photos: [String]
    }
    struct File: Sendable { let name: String; let url: URL; let size: Int64 }

    enum Problem: LocalizedError, Equatable {
        case notOurs, damaged, newer, database(String)
        var errorDescription: String? {
            switch self {
            case .notOurs: "This isn’t an export of Fotos."
            case .damaged: "The export is incomplete or damaged. Make it once more in the other app."
            case .newer: "The export comes from a newer version of Fotos. Update this app first."
            case .database(let n): "\(n) could not be read. Try again."
            }
        }
    }

    static let magic = Data("FOTOSMOVE1\n".utf8)
    static let info = "info.json", settings = "settings.plist", ready = "ready"
    static let support = "support", shared = "shared"

    // MARK: What goes along

    /// In Application Support: everything, also what later versions add, but not logs, what is made anew with every start, and the system's own.
    static func goes(_ name: String) -> Bool {
        !name.hasPrefix(".") && !name.hasPrefix("com.apple.") && !["diagnose", "leistung.log", "launch.plist", folder].contains(name)
    }
    /// Where an import waits for the next start, in Application Support
    static let folder = "move-in"

    /// Settings, all but: sign-ins and what depends on keys in the Keychain (assistants), what iOS keeps for one app only, and notes about this app's own run.
    static func settingGoes(_ k: String) -> Bool {
        !["agents.", "move.", "log.", "Apple", "NS", "com.apple.", "WebKit", "gallery."].contains(where: k.hasPrefix)
            && !["devices.inKeychain", "spotlight.account", "backup.continueWorks", "drime.reconnect.told", "update.newest"].contains(k)
    }

    /// Every file below `root` as `<name>/…`. `skip`: paths below `root` that stay behind
    static func files(in root: URL, as name: String, only: (String) -> Bool = { _ in true }, skip: Set<String> = []) -> [File] {
        let fm = FileManager.default
        var out: [File] = []
        func walk(_ dir: URL, _ path: String) {
            for n in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
                let p = path.isEmpty ? n : path + "/" + n
                if path.isEmpty, !only(n) || skip.contains(p) { continue }
                if skip.contains(p) { continue }
                let u = dir.appendingPathComponent(n)
                guard let a = try? fm.attributesOfItem(atPath: u.path) else { continue }
                if a[.type] as? FileAttributeType == .typeDirectory { walk(u, p) }
                else if a[.type] as? FileAttributeType == .typeRegular {
                    // written by SQLite beside a database that is open; `snapshot` has their contents
                    if n.hasSuffix(".sqlite-wal") || n.hasSuffix(".sqlite-shm") { continue }
                    out.append(File(name: name + "/" + p, url: u, size: (a[.size] as? NSNumber)?.int64Value ?? 0))
                }
            }
        }
        walk(root, "")
        return out
    }

    /// A database as it is at this moment, also while the app has it open
    static func snapshot(_ db: URL, to copy: URL) throws {
        var h: OpaquePointer?
        defer { sqlite3_close(h) }
        try? FileManager.default.removeItem(at: copy)
        guard sqlite3_open_v2(db.path, &h, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw Problem.database(db.lastPathComponent) }
        sqlite3_busy_timeout(h, 10_000)
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(h, "VACUUM INTO ?", -1, &st, nil) == SQLITE_OK else { throw Problem.database(db.lastPathComponent) }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, copy.path, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(st) == SQLITE_DONE else { throw Problem.database(db.lastPathComponent) }
    }

    // MARK: Writing

    /// `temporary`: for the copies of databases. `progress`: bytes so far
    static func pack(_ info: Info, settings: Data, files: [File], to target: URL, temporary: URL, progress: (Int64) -> Void = { _ in }) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: target)
        guard fm.createFile(atPath: target.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let out = try FileHandle(forWritingTo: target)
        defer { try? out.close() }
        var hash = SHA256(), waiting = Data(), done: Int64 = 0
        func flush() throws { hash.update(data: waiting); try out.write(contentsOf: waiting); waiting.removeAll(keepingCapacity: true) }
        func put(_ d: Data) throws { waiting.append(d); if waiting.count > 1 << 20 { try flush() } }
        func head(_ name: String, _ changed: Double, _ size: Int64) throws {
            let n = Data(name.utf8)
            try put(bytes(UInt32(n.count))); try put(n); try put(bytes(changed.bitPattern)); try put(bytes(UInt64(size)))
        }
        try put(magic)
        let about = try JSONEncoder().encode(info)
        try head(Self.info, info.saved, Int64(about.count)); try put(about)
        try head(Self.settings, info.saved, Int64(settings.count)); try put(settings)
        for f in files {
            try Task.checkCancellation()
            try autoreleasepool {
                var u = f.url
                let isDatabase = f.name.hasSuffix(".sqlite")
                if isDatabase { u = temporary.appendingPathComponent(UUID().uuidString); try snapshot(f.url, to: u) }
                defer { if isDatabase { try? fm.removeItem(at: u) } }
                // gone meanwhile: a preview that was replaced
                let h: FileHandle
                do { h = try FileHandle(forReadingFrom: u) } catch {
                    let ns = error as NSError
                    let missing = (ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError)
                        || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT))
                    if missing && f.name.hasPrefix(Self.support + "/offline/") { return }
                    throw error
                }
                defer { try? h.close() }
                let size = try h.seekToEnd()
                try h.seek(toOffset: 0)
                let changed = (try? fm.attributesOfItem(atPath: f.url.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? info.saved
                try head(f.name, changed, Int64(size))
                var left = Int(size)
                while left > 0 {
                    try Task.checkCancellation()
                    guard let d = try h.read(upToCount: min(left, 1 << 20)), !d.isEmpty else { throw Problem.database(f.url.lastPathComponent) }
                    try put(d); left -= d.count
                }
                done += f.size
            }
            progress(done)
        }
        try put(bytes(UInt32(0)))
        try flush()
        try out.write(contentsOf: Data(hash.finalize()))
        try out.synchronize()
    }
    private static func bytes(_ n: some FixedWidthInteger) -> Data { withUnsafeBytes(of: n.littleEndian) { Data($0) } }

    // MARK: Reading

    /// Lays everything out in `folder`. Nothing counts before `check` was content and the whole file proved to be right (`ready` is written last).
    @discardableResult
    static func unpack(_ source: URL, into folder: URL, build: Int, check: (Info, Data) throws -> Void = { _, _ in }, progress: (Int64, Int64) -> Void = { _, _ in }) throws -> Info {
        let fm = FileManager.default
        let h = try FileHandle(forReadingFrom: source)
        defer { try? h.close() }
        let total = Int64(try h.seekToEnd())
        try h.seek(toOffset: 0)
        var hash = SHA256(), at: Int64 = 0
        func take(_ n: Int) throws -> Data {
            guard n > 0 else { return Data() }
            guard Int64(n) <= total - at, let d = try h.read(upToCount: n), d.count == n else { throw Problem.damaged }
            hash.update(data: d); at += Int64(n)
            return d
        }
        func number<T: FixedWidthInteger>(_: T.Type) throws -> T {
            let d = try take(MemoryLayout<T>.size)
            return T(littleEndian: d.withUnsafeBytes { $0.loadUnaligned(as: T.self) })
        }
        guard total > Int64(magic.count) else { throw Problem.notOurs }
        guard try take(magic.count) == magic else { throw Problem.notOurs }
        let staging = folder.deletingLastPathComponent().appendingPathComponent(".\(folder.lastPathComponent).unpack-\(UUID().uuidString)", isDirectory: true)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        var ok = false
        defer { if !ok { try? fm.removeItem(at: staging) } }

        var info: Info?, count = 0
        while true {
            try Task.checkCancellation()
            let n = try number(UInt32.self)
            if n == 0 { break }
            guard n < 4096 else { throw Problem.damaged }
            guard let name = String(data: try take(Int(n)), encoding: .utf8) else { throw Problem.damaged }
            let changed = Double(bitPattern: try number(UInt64.self)), size = try number(UInt64.self)
            guard size <= UInt64(total - at) else { throw Problem.damaged }
            count += 1
            if count <= 2 {
                guard size < 64 << 20 else { throw Problem.damaged }
                let d = try take(Int(size))
                if count == 1 {
                    guard name == Self.info, let i = try? JSONDecoder().decode(Info.self, from: d) else { throw Problem.damaged }
                    guard i.version == 1, i.build <= build else { throw Problem.newer }
                    info = i
                } else {
                    guard name == Self.settings, let info else { throw Problem.damaged }
                    try check(info, d)
                    try d.write(to: staging.appendingPathComponent(name))
                }
                continue
            }
            guard safe(name) else { throw Problem.damaged }
            try autoreleasepool {
                let to = staging.appendingPathComponent(name)
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard !fm.fileExists(atPath: to.path), fm.createFile(atPath: to.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                let out = try FileHandle(forWritingTo: to)
                defer { try? out.close() }
                var left = Int(size)
                while left > 0 {
                    try Task.checkCancellation()
                    let d = try take(min(left, 1 << 20))
                    try out.write(contentsOf: d); left -= d.count
                }
                if changed.isFinite { try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: changed)], ofItemAtPath: to.path) }
            }
            progress(at, total)
        }
        guard let info, count >= 2 else { throw Problem.damaged }
        let mine = Data(hash.finalize())
        guard total - at == 32, let theirs = try h.read(upToCount: 32), theirs == mine else { throw Problem.damaged }
        try Data().write(to: staging.appendingPathComponent(ready), options: .atomic)
        let backup = folder.deletingLastPathComponent().appendingPathComponent(".\(folder.lastPathComponent).old-\(UUID().uuidString)", isDirectory: true)
        let hadFolder = fm.fileExists(atPath: folder.path)
        if hadFolder { try fm.moveItem(at: folder, to: backup) }
        do { try fm.moveItem(at: staging, to: folder) } catch {
            if hadFolder { try? fm.moveItem(at: backup, to: folder) }
            throw error
        }
        if hadFolder { try? fm.removeItem(at: backup) }
        ok = true
        return info
    }
    /// What an import left beside `folder` when iOS ended the app in the middle of it: as large as the whole export. Not while one is being read.
    static func sweep(beside folder: URL) {
        let fm = FileManager.default, dir = folder.deletingLastPathComponent(), own = "." + folder.lastPathComponent
        for n in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where n.hasPrefix(own + ".unpack-") || n.hasPrefix(own + ".old-") {
            try? fm.removeItem(at: dir.appendingPathComponent(n))
        }
    }
    /// Only below the two folders, whatever a file says
    static func safe(_ name: String) -> Bool {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard let first = parts.first, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }), !name.contains("\0") else { return false }
        let root = String(first)
        if root == support {
            guard parts.count >= 2, goes(String(parts[1])) else { return false }
            if parts.count == 2, ["Drime", "offline", "video-copies", "ai-edits"].contains(String(parts[1])) { return false }
            return true
        }
        if root == shared {
            return parts.count >= 3 && parts[1] == "share-inbox"
        }
        return false
    }

    // MARK: Putting it in place

    static func isReady(_ folder: URL) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(ready).path) }

    /// Moves what `unpack` laid out to where it belongs. Interrupted, it goes on where it was: what has moved is no longer in `folder`.
    static func place(_ folder: URL, support to: URL, shared: URL?) throws {
        let fm = FileManager.default
        for (part, target) in [(Self.support, Optional(to)), (Self.shared, shared)] {
            guard let target else { continue }
            let from = folder.appendingPathComponent(part)
            let names = (try? fm.contentsOfDirectory(atPath: from.path)) ?? []
            if !names.isEmpty { try fm.createDirectory(at: target, withIntermediateDirectories: true) }
            for n in names {
                let place = target.appendingPathComponent(n)
                let src = from.appendingPathComponent(n)
                let old = target.appendingPathComponent(".\(n).move-old-\(UUID().uuidString)")
                let existed = fm.fileExists(atPath: place.path)
                if existed { try fm.moveItem(at: place, to: old) }
                do { try fm.moveItem(at: src, to: place) } catch {
                    if existed { try? fm.moveItem(at: old, to: place) }
                    throw error
                }
                if existed { try? fm.removeItem(at: old) }
            }
            // everything is in its place: what an interrupted try had set aside is not needed any more
            for n in (try? fm.contentsOfDirectory(atPath: target.path)) ?? [] where n.hasPrefix(".") && n.contains(".move-old-") {
                try? fm.removeItem(at: target.appendingPathComponent(n))
            }
        }
    }
    /// `ready` first: a half removed folder must not count
    static func clear(_ folder: URL) {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(ready))
        try? FileManager.default.removeItem(at: folder)
    }
}
