import Photos

extension PHAssetResource {
    /// Photos itself says how large a file is (iOS 27). Before that there is no documented way to ask: the size then comes from the
    /// backup (`FreeUp.sizes`), from a file that is read anyway (`FileSizes`), or is not shown.
    static var sizesKnown: Bool {
        #if canImport(MediaIntelligence)
        if #available(iOS 27, macOS 27, *) { return true }
        #endif
        return false
    }

    /// Bytes of the file; nil if Photos doesn't say.
    var bytes: Int64? {
        #if canImport(MediaIntelligence)
        if #available(iOS 27, macOS 27, *) { return dataSize.map(Int64.init) }
        #endif
        return nil
    }
}

/// Sizes of files in Photos on iOS 26, found by reading them where they lie (nothing is loaded from iCloud). Each only once: an
/// original never changes, and what was read is kept in the ledger.
enum FileSizes {
    static func key(_ lid: String, _ r: PHAssetResource) -> String { "\(lid)|\(r.type.rawValue)" }

    /// nil: not on this iPhone, or not readable now
    static func measure(_ r: PHAssetResource) async -> Int64? {
        let n = Counter()
        do { try await BackupEngine.read(r, network: false, stall: 30) { _ = n.add(Int64($0.count)) } } catch { return nil }
        let all = n.add(0)
        return all > 0 ? all : nil
    }
}
