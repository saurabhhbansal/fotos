import Foundation

extension Asset {
    var localIdentifier: String? { MediaSource.shared.item(id)?.localID }
}

/// What a tile says about the backup of its photo
enum BackupBadge: Equatable {
    /// Not in Drime yet
    case waiting
    /// On its way, 0 … 1
    case sending(Double)
}

/// The badges of the grid: a ring while a photo is sent, a crossed-out cloud on those of the last month that Drime does not have yet.
@MainActor @Observable
final class BackupBadges {
    static let shared = BackupBadges()
    /// Older photos carry no cloud
    private static let recent: TimeInterval = 30 * 86_400

    /// By the item's ID in the library
    private(set) var badges: [String: BackupBadge] = [:] {
        didSet { NotificationCenter.default.post(name: .backupBadgesChanged, object: nil) }
    }
    @ObservationIgnored private var counting: Task<Void, Never>?

    subscript(id: String) -> BackupBadge? { badges[id] }

    /// Looks at the whole library, a moment later: whoever asks often costs one look.
    func recount() {
        counting?.cancel()
        counting = Task {
            guard (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
            let now = waiting().merging(sending()) { $1 }
            if now != badges { badges = now }
        }
    }

    /// The photo with this identifier in Photos got on, or is through. Only its own tile is touched.
    func moved(_ local: String) {
        guard let id = PhotoIndex.shared.id(forLocal: local) else { return }
        var badge = BackupEngine.shared.uploading[local].map(BackupBadge.sending)
        if badge == nil, badges[id] != nil, Ledger.shared.record(local: local) == nil { badge = .waiting }      // it didn't work out
        if badge != badges[id] { badges[id] = badge }
    }

    private var counts: Bool {
        let engine = BackupEngine.shared
        return engine.enabled && engine.connected && !engine.needsConsent
    }

    private func sending() -> [String: BackupBadge] {
        guard counts else { return [:] }
        return BackupEngine.shared.uploading.reduce(into: [:]) { found, one in
            if let id = PhotoIndex.shared.id(forLocal: one.key) { found[id] = .sending(one.value) }
        }
    }

    private func waiting() -> [String: BackupBadge] {
        let engine = BackupEngine.shared
        // what the owner left out waits for nothing; until the first plan of this launch nobody knows which those are
        guard counts, engine.planned || !engine.scope.limits else { return [:] }
        let start = Date.now - Self.recent
        return PhotoIndex.shared.items.values.reduce(into: [:]) { found, item in
            guard item.taken >= start, let local = item.localID, !engine.leftOut.contains(local),
                  Ledger.shared.record(local: local).map({ $0.lost != nil }) ?? true else { return }
            found[item.asset.id] = .waiting
        }
    }
}

extension Notification.Name { static let backupBadgesChanged = Notification.Name("backupBadgesChanged") }
