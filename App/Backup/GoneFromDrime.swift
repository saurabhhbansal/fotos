import Observation
import Photos

/// Photos that were backed up and whose file was deleted in Drime since: on the web, by another device, or with a file both shared. After each
/// complete listing Drime is asked about the files it did not list. Nothing is sent again by itself, because a deletion on purpose looks the
/// same; the Backup page lists them (`DeletedInDrimePage`).
@MainActor @Observable
final class GoneFromDrime {
    static let shared = GoneFromDrime()

    /// Still on this iPhone (localIdentifiers), newest first
    private(set) var here: [String] = []
    /// Only their compressed copy is left: the original was freed
    private(set) var freed: [String] = []
    /// Being sent again
    private(set) var sending = Set<String>()
    @ObservationIgnored private(set) var checking: Task<Void, Never>?

    private init() { recount() }

    /// `items`: everything Drime has listed just now. `spaces`: the workspaces of files the listing before had.
    func check(_ items: [CloudItem], spaces: [Int64: Int64]) {
        checking?.cancel()
        checking = Task {
            do { try await compare(items, spaces) } catch { Log.note("deleted in Drime: not looked through – \((error as NSError).code)") }
            recount()
        }
    }

    /// When Drime last said that a file outside the listed folders is there
    private static var elsewhere: [Int64: Double] {
        get {
            let d = UserDefaults.standard.dictionary(forKey: "backup.elsewhere") as? [String: Double] ?? [:]
            return Dictionary(uniqueKeysWithValues: d.compactMap { k, v in Int64(k).map { ($0, v) } })
        }
        set { UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: newValue.map { (String($0.key), $0.value) }), forKey: "backup.elsewhere") }
    }
    /// Asked about with one listing; the others with the next one
    private static let most = 3000

    private func compare(_ items: [CloudItem], _ spaces: [Int64: Int64]) async throws {
        let ledger = Ledger.shared, listed = Set(items.map(\.entryID)), time = Date().timeIntervalSince1970
        let was = Self.elsewhere
        var open: [(id: String, files: [Int64])] = []
        for r in ledger.records.values {
            if r.lost != nil, listed.isSuperset(of: r.backedUp) {     // recovered in Drime
                change(r) { $0.lost = nil }
            } else if r.lost.map({ time - $0 > 86_400 }) ?? true {
                let files = BackupRules.unlisted(r.backedUp, listed: listed, found: was, now: time)
                if !files.isEmpty { open.append((r.localID, files)) }
            }
        }
        guard !open.isEmpty else { return }
        let now = try await DrimeNow.look(), copies = Dictionary(items.compactMap { c in c.fileHash.map { ($0.lowercased(), c) } }, uniquingKeysWith: { a, _ in a })
        var found = was.filter { time - $0.value < 86_400 }, gone = 0, moved = 0, next = 0
        // what the trash lists comes first: nothing has to be asked
        open.sort { a, b in
            let x = a.files.contains(where: now.trashed.contains), y = b.files.contains(where: now.trashed.contains)
            return x == y ? a.id < b.id : x
        }
        let list = open.prefix(Self.most)
        try await withThrowingTaskGroup(of: (String, [Int64], [Int64]).self) { g in
            func start() {
                guard next < list.count else { return }
                let (id, files) = list[next]; next += 1
                g.addTask {
                    var gone: [Int64] = []
                    for f in files { if try await now.isGone(f, workspace: spaces[f]) { gone.append(f) } }
                    return (id, gone, files)
                }
            }
            for _ in 0..<6 { start() }
            while let (id, missing, files) = try await g.next() {
                for f in files where !missing.contains(f) { found[f] = time }
                if let r = ledger.record(local: id), !missing.isEmpty || r.lost != nil {
                    // the same content may lie there once more (duplicates merged on another device)
                    var left = missing, there: [Int64: FileAt] = [:]
                    for f in missing {
                        guard let sha = r.sha(of: f) else { continue }
                        if let c = copies[sha], try await now.stillHolds(c.entryID) { there[f] = FileAt(c.entryID, c.hash, c.name, sha) }
                        else if let e = try await DrimeAPI.shared.existing(sha256: sha), !missing.contains(e.id), try await BackupEngine.shared.inDrime(e) {
                            there[f] = FileAt(e.id, e.hash, e.name, sha)
                        }
                        if there[f] != nil { left.removeAll { $0 == f } }
                    }
                    moved += there.count; gone += left.isEmpty ? 0 : 1
                    change(r) { x in
                        for (f, new) in there { x.replace(f, by: new) }
                        x.lost = left.isEmpty ? nil : time
                        if !left.isEmpty { x.verified = false; x.proven = x.freed ? x.proven : nil }
                    }
                }
                start()
            }
        }
        Self.elsewhere = found
        if gone + moved > 0 {
            Log.note("deleted in Drime: \(gone) photos without their file, \(moved) files found elsewhere")
            PhotoIndex.shared.ledgerChanged()
        }
    }

    /// Only if it is still the record that was looked at
    private func change(_ r: BackupRecord, _ work: (inout BackupRecord) -> Void) {
        guard var now = Ledger.shared.record(local: r.localID), now.backedUp == r.backedUp else { return }
        work(&now)
        if now != Ledger.shared.record(local: r.localID) { Ledger.shared.save(now) }
    }

    func recount() {
        let lost = Ledger.shared.records.values.filter { $0.lost != nil }
        freed = lost.filter(\.freed).map(\.localID).sorted()
        // (one that was deleted in Photos as well is nothing to send)
        let open = lost.filter { !$0.freed }.map(\.localID)
        var there: [(id: String, date: Date)] = []
        if !open.isEmpty {
            PHAsset.fetchAssets(withLocalIdentifiers: open, options: PhotoIndex.fetchOptions(hidden: true))
                .enumerateObjects { a, _, _ in there.append((a.localIdentifier, a.creationDate ?? .distantPast)) }
        }
        here = there.sorted { ($0.date, $0.id) > ($1.date, $1.id) }.map(\.id)
        BackupBadges.shared.recount()
    }

    /// The owner wants them in Drime. Those that fail stay in the list.
    func backUpAgain(_ lids: [String]) async {
        let new = lids.filter { !sending.contains($0) }
        sending.formUnion(new)
        defer { sending.subtract(new); recount() }
        for lid in new {
            guard !Task.isCancelled, !BackupEngine.shared.blocked else { return }
            if Ledger.shared.record(local: lid)?.lost != nil, let a = PhotoParts.photo(lid) { _ = await BackupEngine.shared.backUpAgain(a) }
            sending.remove(lid)
            here.removeAll { $0 == lid && Ledger.shared.record(local: lid)?.lost == nil }
        }
    }
}
