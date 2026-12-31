import Foundation
import Photos

/// Captions in Photos and in this app are the same ones (iOS 27; before that Photos gave no access to them).
@MainActor
enum PhotosCaptions {
    // `canImport`: a sign of the iOS 27 SDK
    static var available: Bool {
        #if canImport(MediaIntelligence)
        if #available(iOS 27, *) { return PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized }
        #endif
        return false
    }

    /// Into Photos: the photos themselves, and the compressed copies of those that are only in Drime.
    static func write(_ captions: [(asset: String, text: String?)]) async {
        #if canImport(MediaIntelligence)
        guard available, #available(iOS 27, *) else { return }
        var text: [String: String?] = [:], own: [String: String] = [:]
        for c in captions {
            guard let it = PhotoIndex.shared.ownItem(c.asset) else { continue }
            if let l = it.localID { text[l] = .some(c.text); own[l] = c.asset }
            for l in [it.standIn].compactMap({ $0 }) + it.copies { text[l] = .some(c.text) }
        }
        guard !text.isEmpty else { return }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(text.keys), options: PhotoIndex.fetchOptions(hidden: true))
        var open: [PHAsset] = []
        assets.enumerateObjects { a, _, _ in if a.canPerform(.properties) { open.append(a) } }
        guard !open.isEmpty else { return }
        let writable = open, written = Set(open.map(\.localIdentifier))
        do {
            try await PHPhotoLibrary.shared().performChanges {
                for a in writable { if let t = text[a.localIdentifier] { PHAssetChangeRequest(for: a).caption = t } }
            }
            Ledger.shared.together {
                // only what Photos really has now: else its old caption would count as newer and replace ours
                for (l, id) in own where written.contains(l) { Ledger.shared.updateExtra(id) { $0.captionInPhotos = text[l] ?? nil } }
            }
        } catch { Log.note("captions: \(assets.count) not written to Photos, \(error.localizedDescription)") }
        #endif
    }

    private static var last = Date.distantPast
    private static var running = false

    /// What was written in Photos since comes here, and the other way round. With the app opened, now and then.
    static func sync() async {
        #if canImport(MediaIntelligence)
        guard available, #available(iOS 27, *), !running, Date().timeIntervalSince(last) > 600 else { return }
        running = true
        defer { running = false; last = Date() }
        await PhotoIndex.shared.settled()
        let started = Date()
        let there = await Task.detached(priority: .background) { () -> [String: String] in
            let o = PhotoIndex.fetchOptions(hidden: false)
            o.prefetchAssetExtendedMetadata = true
            var found: [String: String] = [:]
            PHAsset.fetchAssets(with: o).enumerateObjects { a, _, _ in
                autoreleasepool { if let c = CaptionMerge.text(a.extendedMetadata.caption) { found[a.localIdentifier] = c } }
            }
            return found
        }.value
        var taken = 0, write: [(asset: String, text: String?)] = []
        Ledger.shared.together {
            for it in PhotoIndex.shared.items.values {
                guard let l = it.localID else { continue }
                let id = it.asset.id, e = Ledger.shared.extra(id), c = there[l]
                if c == nil, e.caption == nil, e.captionInPhotos == nil { continue }
                switch CaptionMerge.decide(here: e.caption, inPhotos: c, base: e.captionInPhotos) {
                case .same: if e.captionInPhotos != c { Ledger.shared.updateExtra(id) { $0.captionInPhotos = c } }
                case .take(let t): Ledger.shared.updateExtra(id) { $0.caption = t; $0.captionInPhotos = t }; taken += 1
                case .write(let t): write.append((id, t))
                }
            }
        }
        await self.write(write)
        if taken > 0 { AndroidNotes.shared.libraryChanged() }
        Log.note("captions: \(there.count) in Photos, \(taken) taken over, \(write.count) written, \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        #endif
    }
}
