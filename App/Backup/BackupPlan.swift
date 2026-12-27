import Foundation
import Photos

/// What the next backup run has to do – the one source for the run itself and for every "not backed up" count.
struct BackupPlan: Sendable {
    struct Item: Sendable, Hashable {
        let lid: String; let video: Bool; let edited: Bool
        /// Length of a video
        var seconds: Double = 0
        /// A Live Photo of which only the picture is in Drime
        var half = false
    }
    /// To upload, newest first
    var items: [Item] = []
    /// Changed in Photos without a new picture (favorite, album, reverted edit): only noted in the ledger
    var noted: [(lid: String, modified: Double)] = []
    /// Compressed copies of freed items the ledger does not know: never backed up (their originals are in Drime)
    var copies = 0
    /// New items already looked at: no compressed copies (saves reading their file names again)
    var plain: Set<String> = []
    /// Would be uploaded, but the owner left them out
    var leftOut: Set<String> = []
    /// An album to leave out can't be looked into: nothing is uploaded (`BackupFilter`)
    var unsure = false

    /// Reads the library off the main thread. `plain`: from the plan before.
    static func make(records: [String: BackupRecord], standIns: Set<String>, halves: Set<String> = [], cutoff: Date?, plain: Set<String>, scope: BackupScope) async -> BackupPlan {
        await Task.detached(priority: .utility) { build(records: records, standIns: standIns, halves: halves, cutoff: cutoff, plain: plain, scope: scope) }.value
    }

    private static func build(records: [String: BackupRecord], standIns: Set<String>, halves: Set<String>, cutoff: Date?, plain: Set<String>, scope: BackupScope) -> BackupPlan {
        let o = PhotoIndex.fetchOptions(hidden: true)
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        if let cutoff {
            o.predicate = NSPredicate(format: "(mediaType == %d OR mediaType == %d) AND creationDate >= %@",
                                      PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue, cutoff as NSDate)
        }
        var plan = BackupPlan()
        let filter = BackupFilter(scope)
        plan.unsure = filter?.unsure ?? false
        func wanted(_ a: PHAsset) -> Bool {
            if filter?.includes(a) ?? true { return true }
            plan.leftOut.insert(a.localIdentifier); return false
        }
        PHAsset.fetchAssets(with: o).enumerateObjects { a, _, _ in
            let lid = a.localIdentifier
            let r = records[lid]
            let need = BackupRules.need(modified: a.modificationDate?.timeIntervalSince1970, record: r?.modified,
                                        freed: r?.freed ?? false, compressedCopy: standIns.contains(lid),
                                        // other people's photos (a library fetch has none; belt and braces)
                                        sharedAlbum: a.sourceType.contains(.typeCloudShared))
            if halves.contains(lid), a.mediaType == .image, a.mediaSubtypes.contains(.photoLive), !standIns.contains(lid) {
                if wanted(a) { plan.items.append(Item(lid: lid, video: false, edited: false, half: true)) }
                return
            }
            guard need != .nothing else { return }
            let video = a.mediaType == .video
            autoreleasepool {
                switch need {
                case .nothing: break
                case .original:
                    guard wanted(a) else { return }
                    // a compressed copy the ledger lost (or does not know yet) is recognised by its file name
                    if !plain.contains(lid), PHAssetResource.assetResources(for: a).contains(where: { StandIn.isMarked($0.originalFilename) }) {
                        plan.copies += 1; return
                    }
                    plan.plain.insert(lid)
                    plan.items.append(Item(lid: lid, video: video, edited: false, seconds: a.duration))
                case .changed:
                    let types = Set(PHAssetResource.assetResources(for: a).map(\.type))
                    switch BackupRules.afterChange(hasOriginal: types.contains(video ? .video : .photo),
                                                   hasRendition: types.contains(video ? .fullSizeVideo : .fullSizePhoto)) {
                    case .noteOnly: plan.noted.append((lid, a.modificationDate?.timeIntervalSince1970 ?? 0))
                    case .upload: if wanted(a) { plan.items.append(Item(lid: lid, video: video, edited: true, seconds: a.duration)) }
                    }
                }
            }
        }
        return plan
    }
}

/// Items that could not be backed up, with the reason – kept over launches (Application Support/Drime/backup-issues.json)
/// until the item is in Drime or gone from the library.
@MainActor @Observable
final class BackupIssues {
    static let shared = BackupIssues()
    private(set) var all: [String: BackupIssue] = [:]
    @ObservationIgnored private var writing: Task<Void, Never>?

    private static let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Drime/backup-issues.json")

    private init() {
        guard let d = try? Data(contentsOf: Self.file), let list = try? JSONDecoder().decode([BackupIssue].self, from: d) else { return }
        all = Dictionary(list.map { ($0.localID, $0) }, uniquingKeysWith: { a, _ in a })
    }

    func add(_ lid: String, name: String, kind: BackupIssue.Kind, reason: String) {
        let before = all[lid]?.attempts ?? 0
        all[lid] = BackupIssue(localID: lid, name: name, kind: kind, reason: reason, attempts: before + 1, last: Date())
        save()
    }
    func clear(_ lid: String) { if all.removeValue(forKey: lid) != nil { save() } }
    /// Only items that still need a backup keep their reason.
    func keep(only lids: Set<String>) {
        let left = all.filter { lids.contains($0.key) }
        if left.count != all.count { all = left; save() }
    }
    /// The next automatic run takes it again.
    func retrySoon(_ lid: String) { if all[lid] != nil { all[lid]!.last = .distantPast; save() } }
    func reset() { guard !all.isEmpty else { return }; all = [:]; save() }

    /// Several in a row (a run without connection) → one write.
    private func save() {
        guard writing == nil else { return }
        writing = Task {
            try? await Task.sleep(for: .seconds(1))
            writing = nil
            if let d = try? JSONEncoder().encode(Array(all.values)) { try? d.write(to: Self.file, options: .atomic) }
        }
    }
}
