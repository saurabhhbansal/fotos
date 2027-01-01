#if !APPSTORE
import Foundation
import zlib

/// The little of ZIP an app file needs: read its entries, and write a new one in which most of them are passed on as they are, still
/// compressed. Nothing is ever unpacked onto the iPhone. Foundation and zlib only – scripts/check-update.swift tests it.
struct ZipFile {
    enum Problem: LocalizedError, Equatable {
        case damaged, unusual
        var errorDescription: String? {
            switch self {
            case .damaged: "The downloaded file is damaged."
            case .unusual: "The downloaded file isn’t built like an app file."
            }
        }
    }

    struct Entry {
        let name: String
        let method: UInt16, flags: UInt16, time: UInt32, crc: UInt32
        let packed: Int, size: Int
        /// Unix rights and kind in the upper half
        let attributes: UInt32
        fileprivate let header: Int
        var isFolder: Bool { name.hasSuffix("/") }
    }

    let entries: [Entry]
    private let data: Data

    init(_ url: URL) throws { try self.init(data: Data(contentsOf: url, options: .alwaysMapped)) }

    init(data: Data) throws {
        self.data = data
        // the directory stands at the end, before a comment of up to 64 KB
        let n = data.count
        guard n >= 22 else { throw Problem.damaged }
        var at = n - 22
        while data.le32(at) != 0x0605_4b50 {
            at -= 1
            guard at >= 0, n - at < 65_600 else { throw Problem.damaged }
        }
        let count = Int(data.le16(at + 10)), start = Int(data.le32(at + 16))
        guard count < 0xffff, start < 0xffff_ffff else { throw Problem.unusual }     // ZIP64: an app of 4 GB
        var p = start, list: [Entry] = [], names = Set<String>()
        for _ in 0..<count {
            guard p + 46 <= at, data.le32(p) == 0x0201_4b50 else { throw Problem.damaged }
            let nameLength = Int(data.le16(p + 28)), rest = Int(data.le16(p + 30)) + Int(data.le16(p + 32))
            guard p + 46 + nameLength + rest <= at, let name = String(data: data.part(p + 46, nameLength), encoding: .utf8) else { throw Problem.damaged }
            let e = Entry(name: name, method: data.le16(p + 10), flags: data.le16(p + 8), time: data.le32(p + 12), crc: data.le32(p + 16),
                          packed: Int(data.le32(p + 20)), size: Int(data.le32(p + 24)), attributes: data.le32(p + 38), header: Int(data.le32(p + 42)))
            // no way out of the app's folder, no links, nothing encrypted, nothing twice
            guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\\"), !name.split(separator: "/", omittingEmptySubsequences: false).contains(".."),
                  (e.attributes >> 16) & 0o170000 != 0o120000, e.flags & 1 == 0, e.method == 0 || e.method == 8,
                  e.packed < 0xffff_ffff, e.size < 0xffff_ffff, e.header < 0xffff_ffff, names.insert(name).inserted else { throw Problem.unusual }
            list.append(e)
            p += 46 + nameLength + rest
        }
        entries = list
    }

    func entry(_ name: String) -> Entry? { entries.first { $0.name == name } }

    /// As it lies in the file
    func packed(_ e: Entry) throws -> Data {
        guard e.header + 30 <= data.count, data.le32(e.header) == 0x0403_4b50 else { throw Problem.damaged }
        let from = e.header + 30 + Int(data.le16(e.header + 26)) + Int(data.le16(e.header + 28))
        guard from + e.packed <= data.count else { throw Problem.damaged }
        return data.part(from, e.packed)
    }

    func read(_ e: Entry) throws -> Data {
        var out = Data(capacity: e.size)
        try read(e) { out.append(contentsOf: $0) }
        return out
    }

    /// Piece by piece; length and checksum are checked at the end.
    func read(_ e: Entry, piece: (UnsafeRawBufferPointer) throws -> Void) throws {
        let source = try packed(e)
        var crc = crc32(0, nil, 0), size = 0
        func took(_ b: UnsafeRawBufferPointer) throws {
            guard b.count > 0 else { return }
            crc = crc32(crc, b.bindMemory(to: Bytef.self).baseAddress, uInt(b.count))
            size += b.count
            guard size <= e.size else { throw Problem.damaged }
            try piece(b)
        }
        try source.withUnsafeBytes { (all: UnsafeRawBufferPointer) in
            if e.method == 0 {
                var i = 0
                while i < all.count { let n = min(1 << 20, all.count - i); try took(UnsafeRawBufferPointer(rebasing: all[i..<i + n])); i += n }
                return
            }
            guard all.count > 0 else { throw Problem.damaged }
            var z = z_stream()
            guard inflateInit2_(&z, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw Problem.damaged }
            defer { inflateEnd(&z) }
            z.next_in = UnsafeMutablePointer(mutating: all.bindMemory(to: Bytef.self).baseAddress)
            z.avail_in = uInt(all.count)
            let room = 1 << 18
            let out = UnsafeMutableRawPointer.allocate(byteCount: room, alignment: 16)
            defer { out.deallocate() }
            while true {
                z.next_out = out.assumingMemoryBound(to: Bytef.self); z.avail_out = uInt(room)
                let r = inflate(&z, Z_NO_FLUSH)
                guard r == Z_OK || r == Z_STREAM_END else { throw Problem.damaged }
                let got = room - Int(z.avail_out)
                try took(UnsafeRawBufferPointer(start: out, count: got))
                if r == Z_STREAM_END { break }
                guard got > 0 || z.avail_in > 0 else { throw Problem.damaged }
            }
        }
        guard size == e.size, UInt32(truncatingIfNeeded: crc) == e.crc else { throw Problem.damaged }
    }

    /// Writes a new file, entry by entry
    final class Writer {
        private let out: FileHandle
        private var at = 0, directory = Data(), count = 0

        init(_ url: URL) throws {
            try? FileManager.default.removeItem(at: url)
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            out = try FileHandle(forWritingTo: url)
        }
        /// Passed on as it is
        func copy(_ e: Entry, from z: ZipFile) throws {
            try put(e.name, method: e.method, flags: e.flags & 0x0800, time: e.time, crc: e.crc, size: e.size, attributes: e.attributes, body: z.packed(e))
        }
        /// New or changed: not compressed, it goes no further than this iPhone
        func add(_ name: String, _ d: Data, mode: UInt32 = 0o100644, time: UInt32 = 0x5a21_0000) throws {
            let crc = d.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
            try put(name, method: 0, flags: 0x0800, time: time, crc: d.isEmpty ? 0 : UInt32(truncatingIfNeeded: crc), size: d.count, attributes: mode << 16, body: d)
        }
        private func put(_ name: String, method: UInt16, flags: UInt16, time: UInt32, crc: UInt32, size: Int, attributes: UInt32, body: Data) throws {
            let n = Data(name.utf8)
            guard at + body.count < 0xffff_0000, count < 0xfffe else { throw Problem.unusual }
            var same = Data()
            same.le(UInt16(20)); same.le(flags); same.le(method); same.le(time); same.le(crc)
            same.le(UInt32(body.count)); same.le(UInt32(size)); same.le(UInt16(n.count)); same.le(UInt16(0))
            var head = Data(); head.le(UInt32(0x0403_4b50)); head.append(same); head.append(n)
            directory.le(UInt32(0x0201_4b50)); directory.le(UInt16(0x031e)); directory.append(same)      // made by: Unix, so that the rights count
            directory.le(UInt16(0)); directory.le(UInt16(0)); directory.le(UInt16(0)); directory.le(attributes); directory.le(UInt32(at)); directory.append(n)
            try out.write(contentsOf: head); try out.write(contentsOf: body)
            at += head.count + body.count; count += 1
        }
        func finish() throws {
            var end = Data()
            end.le(UInt32(0x0605_4b50)); end.le(UInt16(0)); end.le(UInt16(0)); end.le(UInt16(count)); end.le(UInt16(count))
            end.le(UInt32(directory.count)); end.le(UInt32(at)); end.le(UInt16(0))
            try out.write(contentsOf: directory); try out.write(contentsOf: end)
            try out.close()
        }
        func cancel() { try? out.close() }
    }
}

extension Data {
    /// `n` bytes from the `i`-th on, whatever the indices of a slice start with
    func part(_ i: Int, _ n: Int) -> Data { self[startIndex + i ..< startIndex + i + n] }
    private func number<T: FixedWidthInteger>(_ i: Int) -> T {
        guard i >= 0, i + MemoryLayout<T>.size <= count else { return 0 }
        return withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: T.self) }
    }
    func le16(_ i: Int) -> UInt16 { UInt16(littleEndian: number(i)) }
    func le32(_ i: Int) -> UInt32 { UInt32(littleEndian: number(i)) }
    func le64(_ i: Int) -> UInt64 { UInt64(littleEndian: number(i)) }
    func be32(_ i: Int) -> UInt32 { UInt32(bigEndian: number(i)) }
    mutating func le<T: FixedWidthInteger>(_ v: T) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func be<T: FixedWidthInteger>(_ v: T) { Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) } }
}
#endif
