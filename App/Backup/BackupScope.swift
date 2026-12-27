import Foundation

/// What the owner wants backed up: everything, everything but some albums, or only some albums. Foundation only –
/// `scripts/check-backup.swift` tests the rules; who is in which album is read by `BackupFilter`.
/// Stored under "backup.scope": new fields must be Optional, IDs and names of kinds never change.
struct BackupScope: Codable, Equatable, Sendable {
    /// An album of the owner's, or one of the kinds iOS sorts by itself
    struct Pick: Codable, Hashable, Sendable {
        /// "kind:screenshots" or "album:<localIdentifier>"
        var id: String
        /// The album's name: on a new iPhone it has another ID
        var name: String?

        init(_ kind: Kind) { id = "kind:\(kind.rawValue)" }
        init(album: String, name: String) { id = "album:\(album)"; self.name = name }

        var kind: Kind? { id.hasPrefix("kind:") ? Kind(rawValue: String(id.dropFirst(5))) : nil }
        var album: String? { id.hasPrefix("album:") ? String(id.dropFirst(6)) : nil }
    }

    enum Kind: String, CaseIterable, Sendable {
        case favorites, videos, screenshots, screenRecordings, selfies, livePhotos, portraits, panoramas, slomo, timelapse, cinematic, bursts, raw, animated

        var title: String {
            switch self {
            case .favorites: "Favorites"
            case .videos: "Videos"
            case .screenshots: "Screenshots"
            case .screenRecordings: "Screen Recordings"
            case .selfies: "Selfies"
            case .livePhotos: "Live Photos"
            case .portraits: "Portrait"
            case .panoramas: "Panoramas"
            case .slomo: "Slo-mo"
            case .timelapse: "Time-lapse"
            case .cinematic: "Cinematic"
            case .bursts: "Bursts"
            case .raw: "RAW"
            case .animated: "Animated"
            }
        }
        /// Offered also while there is nothing of it on the iPhone
        var always: Bool { [.favorites, .videos, .screenshots, .screenRecordings].contains(self) }
    }

    /// true: only `chosen`; else everything but `leftOut`. Both lists are kept when the owner changes between the two.
    var only: Bool?
    var chosen: [Pick]?
    var leftOut: [Pick]?

    var isOnly: Bool { only == true }
    /// The list that counts now
    var picks: [Pick] {
        get { (isOnly ? chosen : leftOut) ?? [] }
        set { if isOnly { chosen = newValue } else { leftOut = newValue } }
    }
    /// Not simply everything
    var limits: Bool { isOnly || !picks.isEmpty }
    /// Only what is chosen, and nothing is
    var isEmpty: Bool { isOnly && picks.isEmpty }

    /// `picked`: the photo is in at least one album of the list. `unsure`: an album to leave out can't be looked into
    /// (the app may see some photos only), so nobody knows what is in it: nothing goes out then.
    static func includes(only: Bool, picked: Bool, unsure: Bool) -> Bool { only ? picked : !picked && !unsure }

    /// The albums meant by the list: by ID, or, if there is none with that ID (a new iPhone, made again), by name.
    static func find(_ picks: [Pick], in there: [(id: String, name: String)]) -> (albums: Set<String>, missing: [Pick]) {
        var out = Set<String>(), missing: [Pick] = []
        let ids = Set(there.map(\.id))
        for p in picks {
            guard let id = p.album else { continue }
            if ids.contains(id) { out.insert(id); continue }
            let same = there.filter { !$0.name.isEmpty && $0.name == p.name }.map(\.id)
            if same.isEmpty { missing.append(p) } else { out.formUnion(same) }
        }
        return (out, missing)
    }

    /// The list with the IDs and names the albums have now. Albums that are gone stay in it.
    static func current(_ picks: [Pick], in there: [(id: String, name: String)]) -> [Pick] {
        let found = find(picks, in: there)
        return picks.filter { $0.album == nil } + there.filter { found.albums.contains($0.id) }.map { Pick(album: $0.id, name: $0.name) } + found.missing
    }

    /// In a few words, for a row
    var summary: String {
        let names = picks.compactMap { $0.kind?.title ?? $0.name }
        let list = names.count == picks.count && names.count <= 2 ? names.joined(separator: " and ") : "\(picks.count) albums"
        if isOnly { return picks.isEmpty ? "Nothing chosen yet" : "Only \(list)" }
        return picks.isEmpty ? "All photos and videos" : "All except \(list)"
    }

    // MARK: Stored

    static let key = "backup.scope"
    /// A choice that can't be read must not turn into "everything": then nothing is uploaded until the owner has chosen again.
    static func read(_ d: Data?) -> BackupScope {
        guard let d else { return BackupScope() }
        return (try? JSONDecoder().decode(BackupScope.self, from: d)) ?? BackupScope(only: true)
    }
    static func load() -> BackupScope { read(UserDefaults.standard.data(forKey: key)) }
    func save() { if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: Self.key) } }
}
