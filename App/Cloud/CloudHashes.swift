// OneDrive's own checksum. Foundation only – tested by scripts/check-cloud-stores.swift.

/// QuickXorHash, as Microsoft describes it (learn.microsoft.com/onedrive/developer/code-snippets/quickxorhash): every byte is
/// XORed into a circle of 160 bits, each 11 bits on from the one before; the length goes into the last 64.
struct QuickXorHash {
    private static let width = 160, step = 11
    private var cells: [UInt64] = [0, 0, 0]
    private var shift = 0
    private var length: UInt64 = 0

    mutating func update(_ bytes: some RandomAccessCollection<UInt8>) {
        let count = bytes.count
        var cell = shift / 64, offset = shift % 64
        // bytes 160 apart land on the same bits: each of the 160 places is taken in one go
        for i in 0..<min(count, Self.width) {
            var x: UInt8 = 0, j = i
            while j < count { x ^= bytes[bytes.index(bytes.startIndex, offsetBy: j)]; j += Self.width }
            let last = cell == 2, bits = last ? 32 : 64
            cells[cell] ^= UInt64(x) << offset
            if offset > bits - 8 { cells[last ? 0 : cell + 1] ^= UInt64(x) >> (bits - offset) }
            offset += Self.step
            if offset >= bits { cell = last ? 0 : cell + 1; offset -= bits }
        }
        shift = (shift + Self.step * (count % Self.width)) % Self.width
        length += UInt64(count)
    }

    /// 20 bytes. OneDrive tells them in base64.
    func final() -> [UInt8] {
        var out: [UInt8] = []
        for (i, c) in cells.enumerated() { for b in 0..<(i == 2 ? 4 : 8) { out.append(UInt8(truncatingIfNeeded: c >> (8 * b))) } }
        for b in 0..<8 { out[12 + b] ^= UInt8(truncatingIfNeeded: length >> (8 * b)) }
        return out
    }
}
