import SwiftUI
import Photos
import AVFoundation

/// "Free Up Space" – like iCloud's "Optimize iPhone Storage": the original stays in Drime, the iPhone keeps a
/// small and a screen-size preview so the library looks exactly the same; zooming, sharing or editing downloads the
/// original. Only items Drime proves it holds (it hashes the stored copy and compares with the bytes on this iPhone)
/// are removed. iOS asks before deleting and keeps them 30 days in "Recently Deleted".
@MainActor @Observable
final class FreeUp {
    static let shared = FreeUp()
    struct Plan: @unchecked Sendable { let assets: [PHAsset]; let bytes: Int64 }
    enum Phase: Equatable { case idle, checking, done(Int, Int64), failed(String) }
    var phase: Phase = .idle
    var progress = ""

    /// Candidates: older than `days` days (0 = all), favorites optionally kept, current version backed up.
    /// `quiet`: the background check, not shown as activity. The library is read off the main thread.
    func plan(olderThan days: Int, keepFavorites: Bool, quiet: Bool = false) async -> Plan? {
        if !quiet { phase = .checking }
        let ledger = Ledger.shared
        let records = ledger.records.filter { !$0.value.freed }
        guard !records.isEmpty else { if !quiet { phase = .done(0, 0) }; return Plan(assets: [], bytes: 0) }
        let hidden = Set(ledger.extras.filter { $0.value.hidden == true }.keys)
        // compressed copies are what Free Up leaves behind: never removed for another one
        let copies = ledger.markedCopies.union(ledger.standIns.keys)
        let limit = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        let plan = await Task.detached(priority: .utility) { () -> Plan in
            var ok: [PHAsset] = []
            PHAsset.fetchAssets(withLocalIdentifiers: Array(records.keys), options: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
                guard let r = records[a.localIdentifier], !copies.contains(a.localIdentifier) else { return }
                if days > 0, (a.creationDate ?? Date()) > limit { return }
                if keepFavorites, a.isFavorite { return }
                // hidden in this app: Hide removes it without a compressed copy (a copy would show it in Photos)
                if a.isHidden || hidden.contains(r.assetID) { return }
                // Drime holds another form of it only (edited/converted by Drime's app): the original can't be proven
                if r.alternateOnly == true { return }
                if (a.modificationDate?.timeIntervalSince1970 ?? 0) > r.modified + 1 { return }   // current version not in Drime
                ok.append(a)
            }
            return Plan(assets: ok, bytes: ok.reduce(Int64(0)) { $0 + Self.size(of: $1) })
        }.value
        if !quiet { phase = .idle }
        return plan
    }

    func delete(_ plan: Plan) async {
        phase = .checking
        var verified: [PHAsset] = []
        for (i, a) in plan.assets.enumerated() {
            progress = String(localized: "Verifying in Drime … \(i + 1) of \(plan.assets.count)")
            guard !Task.isCancelled else { break }
            if await prepare(a, storePreviews: false) { verified.append(a) }
        }
        progress = ""
        await remove(verified, estimate: plan.bytes * Int64(verified.count) / Int64(max(1, plan.assets.count)))
    }

    /// Before the deletion: Drime proves it holds the same bytes and – where nothing else will show the item
    /// afterwards (Hide) – its previews are stored. Free Up Space stores them itself, right before it removes.
    /// false: not provable now (offline, missing in Drime) → stays on the iPhone.
    func prepare(_ a: PHAsset, storePreviews: Bool = true) async -> Bool {
        guard var r = Ledger.shared.record(local: a.localIdentifier), !r.freed, !Ledger.shared.isStandIn(a.localIdentifier) else { return false }
        do {
            if !r.verified {
                guard try await Self.verify(a, r) else { return false }
                r.verified = true
                Ledger.shared.save(r)
            }
            return storePreviews ? await keepPreviews(a, r) : true
        } catch {
            return false
        }
    }

    /// A batch is on its way out of Photos: its previews must not be tidied up now.
    private(set) var removing = false

    /// iOS asks once for the whole batch ("Allow … to delete N photos?"); then the items are marked as freed.
    @discardableResult
    func remove(_ assets: [PHAsset], estimate: Int64 = 0) async -> Int {
        guard !assets.isEmpty else { phase = .done(0, 0); return 0 }
        phase = .checking
        removing = true
        defer { removing = false }
        var snapshots: [String: ItemSnapshot] = [:]
        // The compressed copies that stay in Photos in the originals' place (made now, added after iOS' prompt).
        // Nothing is removed without one, nor without its previews in the app – a fallback for the moment between
        // the deletion and the copy's arrival in Photos, dropped right after.
        var copies: [StandIn.Prepared] = []
        for (i, a) in assets.enumerated() {
            guard !Task.isCancelled else { break }
            if Ledger.shared.isStandIn(a.localIdentifier) { continue }   // stays, like everything without a new copy
            progress = String(localized: "Making previews … \(i + 1) of \(assets.count)")
            guard let r = Ledger.shared.record(local: a.localIdentifier), await keepPreviews(a, r) else { continue }
            let s = Self.snapshot(a, r)
            snapshots[a.localIdentifier] = s
            if let p = await StandIn.prepare(a, name: s.filename, albums: s.albums) { copies.append(p) }
        }
        progress = ""
        let made = Set(copies.map(\.localID))
        let going = assets.filter { made.contains($0.localIdentifier) }
        dropLeftovers(assets.filter { !made.contains($0.localIdentifier) })
        guard !going.isEmpty else { phase = .done(0, 0); Haptics.warning(); return 0 }
        do {
            try await Self.deleteFromLibrary(going)
        } catch {
            for p in copies { try? FileManager.default.removeItem(at: p.file) }
            dropLeftovers(going)
            phase = .idle   // "Don't Allow" in iOS' prompt ends here too
            return 0
        }
        // First of all: they are gone from Photos and shown from Drime now. (Ended by iOS while the copies are added,
        // the app would otherwise know nothing of these items any more; the offline sync makes missing copies later.)
        var bytes: Int64 = 0
        for a in going {
            guard var r = Ledger.shared.record(local: a.localIdentifier) else { continue }
            // Once Photos no longer owns this item, its hidden flag must survive in our catalog.
            if a.isHidden || Ledger.shared.extra(r.assetID).hidden == true {
                Ledger.shared.updateExtra(r.assetID) { $0.hidden = true }
            }
            r.freed = true
            r.snapshot = snapshots[a.localIdentifier]
            Ledger.shared.save(r)
            bytes += r.size
        }
        // In small batches, each recorded at once: an unknown copy would show as a second photo.
        for start in stride(from: 0, to: copies.count, by: 25) {
            let added = await StandIn.add(Array(copies[start..<min(copies.count, start + 25)]))
            for (lid, made) in added {
                guard var r = Ledger.shared.record(local: lid) else { continue }
                r.standIn = made.lid; r.standInSize = made.size
                Ledger.shared.save(r)
                OfflineStore.shared.remove(r.assetID)   // previews come from the copy in Photos: no second copy
                bytes -= made.size
            }
        }
        PhotoIndex.shared.rebuild()
        phase = .done(going.count, max(bytes, estimate))
        Haptics.success()
        return going.count
    }

    /// Items that stay on the iPhone after all: iOS draws them from the original, a large preview would be a leftover.
    private func dropLeftovers(_ assets: [PHAsset]) {
        for a in assets {
            if let r = Ledger.shared.record(local: a.localIdentifier) { OfflineStore.shared.remove(.preview, r.assetID) }
        }
    }

    /// Drime hashes its stored copy; it must equal the SHA-256 of the file on this iPhone (photo and Live Photo motion).
    private static func verify(_ a: PHAsset, _ r: BackupRecord) async throws -> Bool {
        let res = PHAssetResource.assetResources(for: a)
        let mainType: PHAssetResourceType = a.mediaType == .video ? .video : .photo
        guard let main = res.first(where: { $0.type == mainType }) else { return false }
        let sha = try await localHash(main)
        guard try await DrimeAPI.shared.verify(r.entryID, sha256: sha) else { return false }
        if a.mediaSubtypes.contains(.photoLive) {
            guard let pv = res.first(where: { $0.type == .pairedVideo }), let live = r.liveEntryID else { return false }
            guard try await DrimeAPI.shared.verify(live, sha256: try await localHash(pv)) else { return false }
        }
        return true
    }

    private static func localHash(_ res: PHAssetResource) async throws -> String {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("backup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: f) }
        try await MediaSource.write(res, to: f, network: true)
        return try await Task.detached(priority: .utility) { try BackupEngine.sha256(of: f).0 }.value
    }

    /// Thumbnail and screen-size preview in the app's store.
    /// true when both are stored – without a thumbnail the item would show as an empty tile once the original is gone.
    private func keepPreviews(_ a: PHAsset, _ r: BackupRecord) async -> Bool {
        guard let id = PhotoIndex.shared.id(forLocal: a.localIdentifier), let it = PhotoIndex.shared.item(id) else { return false }
        ImageCache.shared.setHash(id, it.token, video: a.mediaType == .video)
        for (kind, size) in [(OfflineStore.Kind.thumbnail, ImmichClient.Size.thumbnail), (.preview, .preview)] where !OfflineStore.shared.has(kind, id) {
            if let img = await MediaSource.shared.image(id, size), let d = img.jpegData(compressionQuality: kind == .thumbnail ? 0.8 : 0.85) {
                OfflineStore.shared.store(kind, id, d)
            }
        }
        OfflineStore.shared.touch(.preview, id)   // in use: not a leftover, however old
        return OfflineStore.shared.has(.thumbnail, id) && OfflineStore.shared.has(.preview, id)
    }

    static func snapshot(_ a: PHAsset, _ r: BackupRecord) -> ItemSnapshot {
        let taken = a.creationDate ?? a.modificationDate ?? Date()
        var albums: [String] = []
        PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).enumerateObjects { c, _, _ in albums.append(c.localIdentifier) }
        let loc = a.location?.coordinate
        return ItemSnapshot(date: taken, offset: TimeZone.current.secondsFromGMT(for: taken), isVideo: a.mediaType == .video,
                            width: a.pixelWidth, height: a.pixelHeight,
                            durationMs: a.mediaType == .video ? Int(a.duration * 1000) : nil, favorite: a.isFavorite,
                            latitude: loc?.latitude, longitude: loc?.longitude, filename: r.name,
                            live: a.mediaSubtypes.contains(.photoLive), screenshot: a.mediaSubtypes.contains(.photoScreenshot),
                            albums: albums)
    }

    /// Photos runs the change block on its own queue – hence without MainActor isolation.
    nonisolated static func deleteFromLibrary(_ assets: [PHAsset]) async throws {
        let list = assets as NSArray
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(list) }
    }

    /// Size of the files on the iPhone (photo, motion, edit)
    nonisolated static func size(of a: PHAsset) -> Int64 {
        PHAssetResource.assetResources(for: a).reduce(Int64(0)) { $0 + ((($1.value(forKey: "fileSize") as? NSNumber)?.int64Value) ?? 0) }
    }
}

/// "Free Up Space" in Backup & Offline: which items may leave the iPhone, how Optimize asks, and a check by hand.
/// Dialogs hang on the button that opens them: a presentation on a `Section` of a `List` is made once per row.
struct FreeUpPage: View {
    @State private var free = FreeUp.shared
    @AppStorage("freeup.days") private var days = 30
    @AppStorage("freeup.keepFavorites") private var keepFavorites = true
    @State private var plan: FreeUp.Plan?
    @State private var optimize = OptimizeStorage.shared

    var body: some View {
        List {
            filters
            if optimize.auto { reminders }
            checkNow
        }
        .navigationTitle(String(localized: "Free Up Space"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var filters: some View {
        Section {
            Picker(String(localized: "Fotos älter als"), selection: $days) {
                Text(String(localized: "7 Tage")).tag(7); Text(String(localized: "30 Tage")).tag(30)
                Text(String(localized: "1 Jahr")).tag(365); Text(String(localized: "Alle")).tag(0)
            }
            Toggle(String(localized: "Favoriten auf dem iPhone behalten"), isOn: $keepFavorites)
        } header: {
            HeaderWithInfo(title: String(localized: "iPhone-Speicher"), topic: .storage)
        } footer: {
            Text("Which originals may leave this iPhone once Drime has them.")
        }
    }

    private var reminders: some View {
        @Bindable var optimize = optimize
        return Section {
            Picker(String(localized: "Ask Me"), selection: $optimize.reminder) {
                ForEach(OptimizeStorage.Reminder.allCases) { Text($0.title).tag($0) }
            }
            Picker(String(localized: "When at Least"), selection: $optimize.minimumMB) {
                Text("100 MB").tag(100); Text("500 MB").tag(500); Text("2 GB").tag(2000); Text("10 GB").tag(10000)
            }
        } header: {
            Text("Optimize Automatically")
        } footer: {
            Text("When Optimize offers the items it has checked in the background.")
        }
    }

    private var checkNow: some View {
        Section {
            Button {
                Task {
                    let p = await free.plan(olderThan: days, keepFavorites: keepFavorites)
                    if let p, !p.assets.isEmpty { plan = p } else { free.phase = .done(0, 0) }
                }
            } label: {
                HStack {
                    Label("Check All Eligible Items", systemImage: "externaldrive.badge.checkmark")
                    if free.phase == .checking { Spacer(); LoadingIndicator(diameter: 22) }
                }
            }
            .disabled(free.phase == .checking || optimize.preparing)
            .confirmationDialog(confirmTitle, isPresented: Binding(get: { plan != nil }, set: { if !$0 { plan = nil } }),
                                titleVisibility: .visible) {
                Button(String(localized: "Vom iPhone löschen"), role: .destructive) {
                    if let p = plan { Task { await free.delete(p) } }
                    plan = nil
                }
            } message: { Text(String(localized: "Originals stay in Drime. A compressed copy stays in your Photos library, so every app still sees it.")) }
            if !free.progress.isEmpty { Text(free.progress).font(.footnote).foregroundStyle(.secondary) }
            if case .done(let n, let b) = free.phase {
                Text(n == 0 ? String(localized: "Nothing to remove – no matching photos are in Drime yet.")
                            : String(localized: "\(n) Objekte vom iPhone gelöscht · \(ByteCountFormatter.string(fromByteCount: b, countStyle: .file)) frei"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } footer: {
            Text("Looks for space you could free now. iOS asks before anything is removed.")
        }
    }

    private var confirmTitle: String {
        guard let p = plan else { return "" }
        let size = ByteCountFormatter.string(fromByteCount: p.bytes, countStyle: .file)
        return String(localized: "\(p.assets.count) Objekte vom iPhone löschen (\(size))?")
    }
}


/// Small copies of videos removed by Free Up Space (540p, a few MB per minute): they play without a connection;
/// with one, the original streams from Drime. Kept with the backup ledger (Application Support, not a cache).
enum VideoCopies {
    static let key = "freeup.videoCopies"
    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    static let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drime/video-copies", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        var u = d; var v = URLResourceValues(); v.isExcludedFromBackup = true; try? u.setResourceValues(v)
        return d
    }()

    static func url(_ id: String) -> URL { dir.appendingPathComponent("\(id).mp4") }

    /// Exports the small copy from the iPhone's video (never downloads from iCloud). true when it exists afterwards.
    static func make(_ a: PHAsset, id: String) async -> Bool {
        let out = url(id)
        if FileManager.default.fileExists(atPath: out.path) { return true }
        let o = PHVideoRequestOptions()
        o.version = .current
        o.deliveryMode = .mediumQualityFormat
        o.isNetworkAccessAllowed = false
        final class Box: @unchecked Sendable { let av: AVAsset?; init(_ av: AVAsset?) { self.av = av } }
        let box: Box = await withCheckedContinuation { c in
            PHImageManager.default().requestAVAsset(forVideo: a, options: o) { av, _, _ in c.resume(returning: Box(av)) }
        }
        guard let av = box.av, let session = AVAssetExportSession(asset: av, presetName: AVAssetExportPreset960x540) else { return false }
        let tmp = dir.appendingPathComponent("\(id)-\(UUID().uuidString).mp4")
        do {
            try await session.export(to: tmp, as: .mp4)
            try FileManager.default.moveItem(at: tmp, to: out)
            return true
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
    }
}
