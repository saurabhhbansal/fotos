import Foundation
import Photos

/// Takes over what an earlier install of the app on this iPhone left in Drime for this one (`MoveFile`, written by `MoveOut`): settings before
/// the first screen, captions and people once Drime is listed and it is clear which photo is which. Nothing here is overwritten by it.
@MainActor @Observable
final class MoveIn {
    static let shared = MoveIn()

    private struct Waiting: Codable {
        var file: MoveFile
        var entry: Int64
        /// The answer to "Back up to Drime?"; nil once it was given
        var backup: Bool?
        var settings = false
        /// How often Drime was listed since
        var passes = 0
    }
    @ObservationIgnored private var working = false
    private static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drime", isDirectory: true).appendingPathComponent("move-in.json")
    }
    private static func waiting() -> Waiting? { (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Waiting.self, from: $0) } }
    private static func keep(_ w: Waiting?) throws {
        guard let w else { try? FileManager.default.removeItem(at: url); return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(w).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    /// Read here, but the app has to start once more
    static var ready: Bool { waiting().map { !$0.settings } ?? false }

    // MARK: Before the setup

    struct Offer: Identifiable, Equatable { let entry: DrimeEntry; let device: String; let people: Bool; var id: Int64 { entry.id }
        static func == (a: Offer, b: Offer) -> Bool { a.id == b.id }
    }
    /// The newest file of each other device
    func offers() async throws -> [Offer] {
        let api = DrimeAPI.shared
        guard let folder = try await api.appFolder(create: false, workspace: api.home) else { return [] }
        var out: [String: Offer] = [:]
        for e in try await api.children(of: folder).filter({ !$0.isFolder }).sorted(by: { $0.id < $1.id }) {
            if let n = MoveFile.parse(e.name), n.device != Devices.shared.id { out[n.device] = Offer(entry: e, device: n.device, people: n.people) }
        }
        return out.values.sorted { $0.id > $1.id }
    }
    enum Problem: LocalizedError {
        case otherAccount
        var errorDescription: String? { "The saved settings belong to another Drime account." }
    }
    static func account() async throws -> Int64 {
        if let a = DrimeAccountStore.account, a.id > 0 { return a.id }
        return try await DrimeAPI.shared.me().id
    }
    /// Loads the file and lays it ready for the next start.
    func take(_ o: Offer, backup: Bool) async throws {
        let f = try MoveFile.read(try await DrimeAPI.shared.data(o.entry.hash))
        guard f.account == (try await Self.account()) else { throw Problem.otherAccount }
        try Self.keep(Waiting(file: f, entry: o.entry.id, backup: backup))
        Log.note("move: \(f.settings.count) settings, \(f.extras.count) items and \(f.faces?.count ?? 0) photos with people are taken over with the next start")
    }

    // MARK: The next start

    /// The settings. Everything in the app reads them once at its start, so this comes before anything else.
    static func settle() {
        guard var w = waiting(), !w.settings else { return }
        let d = UserDefaults.standard, people = w.file.people != nil && w.file.apple == FaceStore.usesApple
        for (k, v) in w.file.settings where MoveSettings.goes(k, people: people) {
            if let v = MoveSettings.unpack(v) { d.set(v, forKey: k) }
        }
        w.settings = true
        try? keep(w)
    }
    /// The backup begins, or stays off, as answered before the start.
    func goOn() {
        guard var w = Self.waiting(), w.settings, let yes = w.backup else { return }
        w.backup = nil
        try? Self.keep(w)
        if BackupEngine.shared.needsConsent { BackupEngine.shared.consent(yes) }
    }

    // MARK: Which photo is which

    /// Drime was listed in full.
    func listed() {
        guard !working, FileManager.default.fileExists(atPath: Self.url.path) else { return }
        working = true
        Task { await items(); working = false }
    }

    func items() async {
        guard var w = Self.waiting(), w.settings else { return }
        if let a = DrimeAccountStore.account, a.id != w.file.account { try? Self.keep(nil); return }     // signed in as somebody else: not theirs
        let photos = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard photos == .authorized || photos == .limited else { return }       // else every photo would count as one only in Drime
        let index = PhotoIndex.shared, ledger = Ledger.shared
        await index.settled()

        var owner: [Int64: String] = [:]
        for r in ledger.records.values where index.ownItem(r.assetID) != nil { for e in r.entries { owner[e] = r.assetID } }
        for (id, i) in index.items { if let e = i.entryID, owner[e] == nil { owner[e] = id } }
        let d = UserDefaults.standard
        // only what this app wrote itself: `dictionaryRepresentation` is of the whole system
        let stored = d.dictionaryRepresentation().filter { MoveSettings.namesItems($0.key) && w.file.settings[$0.key] != nil }
        let named = stored.values.reduce(into: Set<String>()) { $0.formUnion(MoveSettings.ids(of: $1)) }.filter { w.file.files[$0] != nil }
        let all = Set(w.file.extras.keys).union(w.file.faces.map { Set($0.keys) } ?? []).union(w.file.people?.compactMap(\.cover) ?? []).union(named)
        let (same, new) = MoveSettings.now(all, files: w.file.files, there: { index.ownItem($0) != nil }, owner: { owner[$0] })
        func now(_ id: String) -> String? { same.contains(id) ? id : new[id] }

        for (k, v) in stored where !new.isEmpty { d.set(MoveSettings.translate(v, new), forKey: k) }
        var taken = 0
        ledger.together {
            for (old, x) in w.file.extras {
                guard let id = now(old) else { continue }
                ledger.updateExtra(id) { e in
                    e.caption = e.caption ?? x.caption; e.captionInPhotos = e.captionInPhotos ?? x.captionInPhotos; e.favorite = e.favorite ?? x.favorite
                    e.metadata.merge(x.metadata ?? [:]) { mine, _ in mine }
                }
                w.file.extras[old] = nil; taken += 1
            }
        }
        // names and corrections: only once somebody said yes to People here, and only among groups of the same kind
        let people = FaceConsent.shared.allowed
        if people == false || w.file.apple != FaceStore.usesApple { w.file.people = nil; w.file.faces = nil }
        if people == true, let who = w.file.people {
            var faces: [String: [FaceRecord]] = [:]
            for (old, list) in w.file.faces ?? [:] {
                guard let id = now(old) else { continue }
                faces[id] = list.map { FaceRecord(id: "", asset: id, face: $0.face, person: $0.p, manual: $0.m ?? false, rejected: $0.r ?? []) }
                w.file.faces?[old] = nil
            }
            let records = who.map { p in PersonRecord(p, cover: p.cover.flatMap(now)) }, found = faces
            await Task.detached(priority: .utility) { FaceStore.shared.bring(records, found) }.value
            taken += faces.count
            if !faces.isEmpty {
                VisionIndexer.shared.restart()
                NotificationCenter.default.post(name: .peopleChanged, object: nil)
            }
        }
        if taken > 0 { index.rebuild() }
        if photos == .authorized { w.passes += 1 }
        let left = w.file.extras.count + (w.file.faces?.count ?? 0)
        Log.note("move: \(taken) taken over, \(left) not found yet")
        // What isn't found after a few looks was deleted meanwhile. People wait for the answer about them.
        guard w.file.people != nil && people == nil || left > 0 && w.passes < 5 else {
            try? Self.keep(nil)
            try? await DrimeAPI.shared.trash([w.entry])      // done; Drime's trash still has it for a while
            return
        }
        try? Self.keep(w)
    }

    #if DEBUG && targetEnvironment(simulator)
    static func forget() { try? keep(nil) }
    #endif
}

extension MoveFile.Face {
    init(_ f: FaceRecord) {
        self.init(x: f.face.x, y: f.face.y, w: f.face.w, h: f.face.h, p: f.person, m: f.manual ? true : nil, r: f.rejected.isEmpty ? nil : f.rejected)
    }
    /// Without numbers: the analysis looks at the photo itself, and the person stays with the face at that place (`FaceStore.put`).
    var face: DetectedFace { DetectedFace(x: x, y: y, w: w, h: h, quality: 0, fromTop: FaceStore.usesApple ? true : nil) }
}
extension MoveFile.Person {
    init(_ p: PersonRecord) {
        self.init(id: p.id, name: p.name, hidden: p.hidden ? true : nil, favorite: p.favorite ? true : nil, birthDate: p.birthDate, cover: p.coverAsset,
                  created: p.created, contact: p.autoContact, notContacts: p.notContacts, notPeople: p.notPeople)
    }
}
extension PersonRecord {
    init(_ p: MoveFile.Person, cover: String?) {
        self.init(id: p.id, name: p.name, hidden: p.hidden ?? false, favorite: p.favorite ?? false, birthDate: p.birthDate, coverAsset: cover,
                  created: p.created ?? Date(), autoContact: p.contact, notContacts: p.notContacts, notPeople: p.notPeople)
    }
}
