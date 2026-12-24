import Photos

extension PHAssetResource {
    /// Bytes of the file; nil if Photos doesn't know. Before iOS 27 there was no public way to ask.
    var bytes: Int64? {
        #if canImport(MediaIntelligence)
        if #available(iOS 27, macOS 27, *) { return dataSize.map(Int64.init) }
        #endif
        return (value(forKey: "fileSize") as? NSNumber)?.int64Value
    }
}
