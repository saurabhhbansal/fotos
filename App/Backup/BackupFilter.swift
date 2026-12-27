import Photos

/// `BackupScope` with the albums looked up in Photos: decides for each photo. Made anew for every plan, off the main thread.
struct BackupFilter {
    let only: Bool
    let kinds: Set<BackupScope.Kind>
    /// Photos in the listed albums, and in the kinds only Photos can tell
    let members: Set<String>
    /// An album to leave out can't be looked into
    let unsure: Bool

    /// nil: everything is backed up
    init?(_ scope: BackupScope) {
        guard scope.limits else { return nil }
        only = scope.isOnly
        kinds = Set(scope.picks.compactMap(\.kind))
        var m = Set<String>()
        for k in kinds { if let s = Self.smart(k) { m.formUnion(Self.smartMembers(s)) } }
        let there = scope.picks.contains { $0.album != nil } ? Self.albums() : []
        let found = BackupScope.find(scope.picks, in: there.map { ($0.localIdentifier, $0.localizedTitle ?? "") })
        for a in there where found.albums.contains(a.localIdentifier) { m.formUnion(Self.members(a)) }
        members = m
        // with access to all photos an album that is not there was deleted: it leaves nothing out
        unsure = !scope.isOnly && !found.missing.isEmpty && PHPhotoLibrary.authorizationStatus(for: .readWrite) != .authorized
    }

    func includes(_ a: PHAsset) -> Bool {
        BackupScope.includes(only: only, picked: members.contains(a.localIdentifier) || kinds.contains { Self.holds($0, a) }, unsure: unsure)
    }

    // MARK: Reading Photos

    /// What a photo says about itself; the other kinds are albums of iOS (`smart`).
    static func holds(_ k: BackupScope.Kind, _ a: PHAsset) -> Bool {
        let s = a.mediaSubtypes
        return switch k {
        case .favorites: a.isFavorite
        case .videos: a.mediaType == .video
        case .screenshots: s.contains(.photoScreenshot)
        case .screenRecordings: s.contains(.videoScreenRecording)
        case .livePhotos: s.contains(.photoLive)
        case .portraits: s.contains(.photoDepthEffect)
        case .panoramas: s.contains(.photoPanorama)
        case .slomo: s.contains(.videoHighFrameRate)
        case .timelapse: s.contains(.videoTimelapse)
        case .cinematic: s.contains(.videoCinematic)
        case .bursts: a.burstIdentifier != nil
        case .selfies, .raw, .animated: false
        }
    }
    static func smart(_ k: BackupScope.Kind) -> PHAssetCollectionSubtype? {
        switch k {
        case .selfies: .smartAlbumSelfPortraits
        case .raw: .smartAlbumRAW
        case .animated: .smartAlbumAnimated
        default: nil
        }
    }
    static func smartMembers(_ s: PHAssetCollectionSubtype) -> Set<String> {
        var out = Set<String>()
        PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: s, options: nil).enumerateObjects { c, _, _ in out.formUnion(members(c)) }
        return out
    }
    static func albums() -> [PHAssetCollection] {
        var out: [PHAssetCollection] = []
        for s in Albums.subtypes {
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: s, options: nil).enumerateObjects { c, _, _ in out.append(c) }
        }
        return out
    }
    /// With the hidden ones: they are backed up like the others
    static func members(_ c: PHAssetCollection) -> Set<String> {
        var out = Set<String>()
        PHAsset.fetchAssets(in: c, options: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in out.insert(a.localIdentifier) }
        return out
    }
}

/// Everything there is to choose from, with what is in it
struct BackupChoices: Sendable {
    struct Album: Sendable { let id: String; let name: String; let members: Set<String> }
    var all: Set<String> = []
    var kinds: [BackupScope.Kind: Set<String>] = [:]
    var albums: [Album] = []

    /// `copies`: compressed copies of freed items, which are never backed up
    static func read(without copies: Set<String>) async -> BackupChoices {
        await Task.detached(priority: .userInitiated) {
            var c = BackupChoices()
            PHAsset.fetchAssets(with: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
                let lid = a.localIdentifier
                guard !copies.contains(lid), !a.sourceType.contains(.typeCloudShared) else { return }
                c.all.insert(lid)
                for k in BackupScope.Kind.allCases where BackupFilter.holds(k, a) { c.kinds[k, default: []].insert(lid) }
            }
            for k in BackupScope.Kind.allCases { if let s = BackupFilter.smart(k) { c.kinds[k] = BackupFilter.smartMembers(s).intersection(c.all) } }
            c.albums = BackupFilter.albums().map { Album(id: $0.localIdentifier, name: $0.localizedTitle ?? "", members: BackupFilter.members($0).intersection(c.all)) }
            return c
        }.value
    }

    var names: [(id: String, name: String)] { albums.map { ($0.id, $0.name) } }

    /// How many photos and videos on this iPhone belong to the backup
    func count(_ s: BackupScope) async -> Int {
        guard s.limits else { return all.count }
        return await Task.detached(priority: .userInitiated) {
            let found = BackupScope.find(s.picks, in: names).albums
            var picked = Set<String>()
            for k in s.picks.compactMap(\.kind) { picked.formUnion(kinds[k] ?? []) }
            for a in albums where found.contains(a.id) { picked.formUnion(a.members) }
            return s.isOnly ? picked.count : all.count - picked.count
        }.value
    }
}
