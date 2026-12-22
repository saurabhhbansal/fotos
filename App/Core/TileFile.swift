import Foundation

/// A tiny square picture of every library item in one file, like the thumbnail tables Apple's Photos keeps: reading one
/// is a single 8 KB `pread` at a known place (microseconds, usually from the system's file cache), so a grid can draw it
/// in the same frame in which a tile appears. Purely derived data – it can be rebuilt from the pictures at any time.
///
/// `tiles` holds the pixels (64 × 64, 16 bits each) slot after slot, `tiles.idx` one 64-byte record per slot:
/// length of the ID (0 = free), the ID (up to 47 bytes), and at 48 the version (which rendition was drawn).
/// The record is written after the pixels, so an interrupted write only leaves a slot that is drawn again later.
/// Plain reads and writes instead of a mapped file: a full disk gives an error here, not a crash.
final class TileFile: @unchecked Sendable {
    static let side = 64
    static let bytes = side * side * 2
    static let recordBytes = 64
    static let maxID = 47
    static let capacity = 30_000

    private struct Slot { var index: Int; var version: UInt64 }
    private let lock = NSLock()
    private let folder: URL
    private let capacity: Int
    private var pixels: Int32 = -1
    private var records: Int32 = -1
    private var slots: [String: Slot] = [:]
    /// slot → ID (nil = free)
    private var owners: [String?] = []
    private var free: [Int] = []
    /// full: the next slot to give to a new picture (from the end – the oldest pictures are filled in last)
    private var victim = 0

    init(folder: URL, capacity: Int = TileFile.capacity) {
        self.folder = folder
        self.capacity = max(1, capacity)
        openFiles()
    }
    deinit { closeFiles() }

    private func openFiles() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        pixels = open(folder.appendingPathComponent("tiles").path, O_RDWR | O_CREAT, 0o644)
        records = open(folder.appendingPathComponent("tiles.idx").path, O_RDWR | O_CREAT, 0o644)
        slots = [:]; owners = []; free = []
        guard pixels >= 0, records >= 0 else { closeFiles(); return }
        let size = Int(lseek(records, 0, SEEK_END))
        let count = min(size / Self.recordBytes, capacity)
        guard count > 0 else { return }
        var raw = [UInt8](repeating: 0, count: count * Self.recordBytes)
        guard pread(records, &raw, raw.count, 0) == raw.count else { return }
        owners = [String?](repeating: nil, count: count)
        slots.reserveCapacity(count)
        raw.withUnsafeBufferPointer { p in
            for i in 0..<count {
                let at = i * Self.recordBytes, n = Int(p[at])
                guard n > 0, n <= Self.maxID else { free.append(i); continue }
                let id = String(decoding: UnsafeBufferPointer(rebasing: p[(at + 1)..<(at + 1 + n)]), as: UTF8.self)
                guard slots[id] == nil else { free.append(i); continue }
                var v: UInt64 = 0
                for b in 0..<8 { v |= UInt64(p[at + 48 + b]) << UInt64(8 * b) }
                slots[id] = Slot(index: i, version: v)
                owners[i] = id
            }
        }
    }
    private func closeFiles() {
        if pixels >= 0 { _ = close(pixels) }
        if records >= 0 { _ = close(records) }
        pixels = -1; records = -1
    }

    var count: Int { lock.withLock { slots.count } }
    /// Which rendition is stored (nil = none)
    func version(_ id: String) -> UInt64? { lock.withLock { slots[id]?.version } }

    /// The stored pixels, whatever their version: slightly outdated beats an empty tile.
    func read(_ id: String) -> [UInt8]? {
        lock.withLock {
            guard pixels >= 0, let s = slots[id] else { return nil }
            var out = [UInt8](repeating: 0, count: Self.bytes)
            guard pread(pixels, &out, Self.bytes, off_t(s.index * Self.bytes)) == Self.bytes else { return nil }
            return out
        }
    }

    @discardableResult
    func write(_ id: String, version: UInt64, _ data: [UInt8]) -> Bool {
        guard data.count == Self.bytes, !id.isEmpty, id.utf8.count <= Self.maxID else { return false }
        return lock.withLock {
            guard pixels >= 0 else { return false }
            let i: Int
            var fresh = false
            if let s = slots[id] { i = s.index }
            else if let f = free.popLast() { i = f }
            else if owners.count < capacity { i = owners.count; fresh = true }
            else {
                victim = victim <= 0 ? capacity - 1 : victim - 1
                i = victim
                if let old = owners[i] { slots[old] = nil }
            }
            guard pwrite(pixels, data, Self.bytes, off_t(i * Self.bytes)) == Self.bytes,
                  record(i, id, version) else {
                // disk full or similar: the slot stays unused, nothing refers to it
                slots[id] = nil
                if !fresh { owners[i] = nil; _ = record(i, "", 0); free.append(i) }
                return false
            }
            if fresh { owners.append(id) } else { owners[i] = id }
            slots[id] = Slot(index: i, version: version)
            return true
        }
    }

    private func record(_ i: Int, _ id: String, _ version: UInt64) -> Bool {
        var r = [UInt8](repeating: 0, count: Self.recordBytes)
        let u = Array(id.utf8)
        r[0] = UInt8(u.count)
        for (k, b) in u.enumerated() { r[1 + k] = b }
        for b in 0..<8 { r[48 + b] = UInt8(truncatingIfNeeded: version >> UInt64(8 * b)) }
        return pwrite(records, r, r.count, off_t(i * Self.recordBytes)) == r.count
    }

    /// Frees the slots of items that are gone.
    func prune(keep: Set<String>) {
        lock.withLock {
            for (id, s) in slots where !keep.contains(id) {
                slots[id] = nil; owners[s.index] = nil
                _ = record(s.index, "", 0)
                free.append(s.index)
            }
        }
    }

    func clear() {
        lock.withLock {
            closeFiles()
            for n in ["tiles", "tiles.idx"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(n)) }
            openFiles()
        }
    }

    // MARK: Pixels

    /// 32-bit BGRA (as drawn by Core Graphics) → 16-bit 5-6-5
    static func pack(_ bgra: UnsafePointer<UInt8>, bytesPerRow: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: bytes)
        for y in 0..<side {
            for x in 0..<side {
                let p = y * bytesPerRow + x * 4, o = (y * side + x) * 2
                let v = UInt16(bgra[p + 2] >> 3) << 11 | UInt16(bgra[p + 1] >> 2) << 5 | UInt16(bgra[p] >> 3)
                out[o] = UInt8(truncatingIfNeeded: v); out[o + 1] = UInt8(v >> 8)
            }
        }
        return out
    }

    /// 16-bit 5-6-5 → opaque 32-bit BGRA
    static func unpack(_ d: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 255, count: side * side * 4)
        d.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { t in
                for i in 0..<(side * side) {
                    let v = UInt16(s[i * 2]) | UInt16(s[i * 2 + 1]) << 8
                    let r = UInt8(v >> 11), g = UInt8((v >> 5) & 63), b = UInt8(v & 31)
                    t[i * 4] = b << 3 | b >> 2
                    t[i * 4 + 1] = g << 2 | g >> 4
                    t[i * 4 + 2] = r << 3 | r >> 2
                }
            }
        }
        return out
    }

    /// Stable 64-bit number for a rendition token (FNV-1a; `hashValue` differs from launch to launch).
    static func version(of token: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in token.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return h
    }
}
