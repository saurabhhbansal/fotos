import Foundation
import Security
import UIKit

/// The devices that share this library in Drime, and which folder belongs to whom ("Camera uploads/fotos-devices.json",
/// docs/devices-format.md). Every device only changes its own entry. A folder is taken with the first file this device sends, and never
/// silently one that is there already.
@MainActor @Observable
final class Devices {
    static let shared = Devices()
    private enum Key {
        static let id = "devices.id", name = "devices.name", list = "devices.list", loose = "devices.loose", scope = "devices.scope", settled = "devices.settled", safe = "devices.inKeychain"
    }
    private static let secret = "device-id"

    /// As of the last look at Drime, with this device's own entry as it should be there
    private(set) var list = DeviceList()
    /// Folders in "Camera uploads" no device has claimed: made by Drime's app, an older version or by hand
    private(set) var loose: [String] = []
    /// What the owner called this device, if they did
    private var given: String?
    /// What people see. Changing it renames no folder.
    var name: String {
        let path = BackupPlace.shared.chosen?.path ?? "\(LocationRules.standard)/\(BackupEngine.shared.deviceFolder)"
        return DeviceList.name(given: given, path: path, fallback: DrimeLayout.defaultDeviceName)
    }

    @ObservationIgnored private var met = Date.distantPast
    @ObservationIgnored private var claiming: Task<Void, Error>?
    @ObservationIgnored private var madeID: String?
    /// How long an answer of Drime counts (the self-test asks every time)
    @ObservationIgnored static var pause: TimeInterval = 60

    private init() {
        let d = UserDefaults.standard
        given = d.string(forKey: Key.name)
        if let l = d.data(forKey: Key.list).flatMap(DeviceList.read) { list = l }
        loose = d.stringArray(forKey: Key.loose) ?? []
    }

    // MARK: This device

    /// nil: not known now (the iPhone wasn't unlocked since it was started)
    var id: String? {
        if let madeID { return madeID }
        let d = UserDefaults.standard, kept = d.string(forKey: Key.id)
        let (status, stored) = Self.stored()
        if status == errSecSuccess, let stored {
            if kept != stored { d.set(stored, forKey: Key.id) }
            d.set(true, forKey: Key.safe)
            madeID = stored; return stored
        }
        if status == errSecInteractionNotAllowed { return kept }
        if let kept {
            // The settings came along to another iPhone, which the Keychain item and the library file never do: that is another
            // device. (Without a Keychain at all, as in an unsigned test build, the one in the settings counts.)
            let moved = d.bool(forKey: Key.safe) && status == errSecItemNotFound && Ledger.shared.records.isEmpty && Ledger.shared.cloud.isEmpty
            if !moved { Self.store(kept); madeID = kept; return kept }
            Log.note("devices: settings of another device, this one starts anew")
            BackupEngine.shared.startOver()
            list = DeviceList(); loose = []
            for k in [Key.list, Key.loose, Key.scope, Key.settled, Key.name] { d.removeObject(forKey: k) }
            given = nil
        }
        let new = UUID().uuidString.lowercased()
        d.set(new, forKey: Key.id); Self.store(new)
        madeID = new
        return new
    }
    /// The one device goes on in this app (`MoveArchive`), before anybody has asked for the ID.
    static func adopt(_ id: String) {
        SecItemDelete(query() as CFDictionary)
        UserDefaults.standard.set(id, forKey: Key.id)
        store(id)
    }
    private static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "org.homeroll.app", kSecAttrAccount as String: secret]
    }
    private static func stored() -> (OSStatus, String?) {
        var q = query()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let s = SecItemCopyMatching(q as CFDictionary, &out)
        return (s, (out as? Data).flatMap { String(data: $0, encoding: .utf8) })
    }
    private static func store(_ id: String) {
        var q = query()
        q[kSecValueData as String] = Data(id.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        UserDefaults.standard.set(SecItemAdd(q as CFDictionary, nil) == errSecSuccess, forKey: Key.safe)
    }

    static var kind: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
    private static let model: String = {
        if let m = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return m }
        var u = utsname(); uname(&u)
        return withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }()

    var mine: DeviceEntry? { id.flatMap { list[$0] } }
    var others: [DeviceEntry] { list.devices.filter { $0.id != id } }
    /// This device has a folder in Drime, and it is the one its uploads go to.
    var claimed: Bool {
        guard let f = mine?.folderID else { return false }
        return BackupPlace.shared.chosen.map { $0.id == f } ?? !BackupEngine.shared.deviceFolder.isEmpty
    }
    /// Somebody else was here before, and this device is new to the library: its backup starts switched off.
    var further: Bool { mine?.hasFolder != true && !(others.isEmpty && loose.isEmpty) }
    /// What the folder will be called that is made with the first upload
    var proposed: String {
        DeviceList.free(DrimeLayout.folderName(name).isEmpty ? Self.kind : DrimeLayout.folderName(name), taken: taken(loose))
    }
    private func taken(_ there: [String]) -> [String] {
        there + others.compactMap { d in
            let p = d.folderPath?.split(separator: "/").map(String.init) ?? []
            return p.count == 2 && p[0] == LocationRules.standard ? p[1] : nil
        }
    }

    func rename(_ text: String) {
        let n = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, n != name else { return }
        given = String(n.prefix(60))
        UserDefaults.standard.set(given, forKey: Key.name)
        if var me = mine { me.name = name; change(me) }
        met = .distantPast
        Task { try? await tell() }
    }

    // MARK: Folders

    /// Whose files lie where, for comparing them with this device's photos
    var folders: DeviceFolders {
        DeviceFolders(list.devices.compactMap { d in
            guard d.hasFolder, list.owner(of: d)?.id == d.id, let f = shown(d) else { return nil }
            return .init(device: d.id, folder: f, mine: d.id == id)
        })
    }
    /// As the listing names it
    private func shown(_ d: DeviceEntry) -> String? {
        if let f = d.folderID.flatMap({ DrimeLayout.shared.path(of: $0) }) { return f }
        guard let p = d.folderPath?.split(separator: "/").map(String.init), !p.isEmpty else { return nil }
        let place = BackupPlace.shared, space = d.workspace ?? place.home
        if p[0] == LocationRules.standard, space == place.home { return LocationRules.shown(p) }
        return LocationRules.shown(p, workspace: space == 0 ? nil : place.workspaceName(space))
    }
    /// What the library can be narrowed to
    struct Choice: Identifiable, Hashable, Sendable { let id: String; let name: String; let folder: String }
    var choices: [Choice] {
        var out: [Choice] = folders.places.map { p in
            let n = list[p.device]?.name ?? ""
            return Choice(id: p.device, name: n.isEmpty ? p.folder : n, folder: p.folder)
        }
        for f in loose where !out.contains(where: { $0.folder.compare(f, options: .caseInsensitive) == .orderedSame }) { out.append(Choice(id: "/" + f, name: f, folder: f)) }
        let twice = Dictionary(grouping: out, by: \.name).filter { $0.value.count > 1 }
        return out.map { twice[$0.name] == nil || $0.name == $0.folder ? $0 : Choice(id: $0.id, name: "\($0.name) (\($0.folder))", folder: $0.folder) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Does this photo belong to that choice? What is only on this device belongs to this device.
    func filter(_ c: Choice) -> (String) -> Bool {
        let f = folders, index = PhotoIndex.shared, ledger = Ledger.shared, mine = f.places.first { $0.mine }?.device
        return { asset in
            guard let i = index.item(asset) else { return false }
            let entry = i.entryID ?? i.localID.flatMap { ledger.record(local: $0)?.entryID }
            guard let at = entry.flatMap({ ledger.cloud[$0]?.folder }) else { return i.localID != nil && mine == c.id }
            if let p = f.place(at) { return p.device == c.id }
            return at == c.folder || at.hasPrefix(c.folder + "/")
        }
    }
    /// The other device whose folder this is
    func other(in c: LocationRules.Choice) -> DeviceEntry? {
        let o: DeviceEntry? = switch c {
        case .nowhere: nil
        case .device(let n): others.first { $0.folderPath?.compare("\(LocationRules.standard)/\(n)", options: .caseInsensitive) == .orderedSame && list.owner(of: $0)?.id == $0.id }
        case .folder(let l): list.owner(folder: l.id, path: l.path, workspace: other(l.workspace))
        }
        return o?.id == id ? nil : o
    }
    /// The folder this device had in "Camera uploads" before, if it is still free ("" = a new one)
    func earlier() async throws -> String {
        if claimed, BackupPlace.shared.chosen == nil { return BackupEngine.shared.deviceFolder }
        guard let root = try await DrimeLayout.shared.findRoot(), let had = mine?.earlierFolders else { return "" }
        let there = try await DrimeAPI.shared.children(of: root, type: "folder")
        return there.last { f in had.contains(f.id) && list.owner(folder: f.id, path: "\(LocationRules.standard)/\(f.name)") == nil }?.name ?? ""
    }

    /// This device's folder as the listing names it ("" = it has none)
    var ownFolder: String { claimed ? mine.flatMap(shown) ?? "" : "" }
    /// The folder nobody but this device ever backed up to ("" = there is none): what is hidden in there was hidden here.
    var alone: String {
        mine.map { list.alone($0.id) } == true ? ownFolder : ""
    }

    /// Another folder was chosen by hand. It is this device's with the first upload.
    func picked() {
        UserDefaults.standard.set(true, forKey: Key.settled)
        guard var me = mine, me.hasFolder else { return }
        if let c = BackupPlace.shared.chosen { if c.id == me.folderID { return } }
        else if me.folderPath == "\(LocationRules.standard)/\(BackupEngine.shared.deviceFolder)" { return }
        me.leaveFolder(); change(me)
    }
    /// The owner said so: this device goes on in the folder of that one.
    func replace(_ d: DeviceEntry) {
        guard let id else { return }
        var me = mine ?? fresh(id)
        if !me.replaces.contains(d.id) { me.replaces.append(d.id) }
        change(me)
    }

    private func fresh(_ id: String) -> DeviceEntry {
        DeviceEntry(id: id, platform: "ios", name: name, model: Self.model, now: Date().timeIntervalSince1970)
    }
    /// This device's entry, with the time that lets it win over the one before
    private func change(_ e: DeviceEntry) {
        var e = e
        e.changedAt = max(Date().timeIntervalSince1970, (list[e.id]?.changedAt ?? 0) + 0.001)
        list.add(e); keep()
    }
    private func keep() {
        let d = UserDefaults.standard
        d.set(try? list.data(), forKey: Key.list); d.set(loose, forKey: Key.loose)
    }

    /// Disconnected, or another library: the devices of that one are none of this one. Who this device is stays.
    func forget() {
        claiming?.cancel(); claiming = nil
        clear()
    }
    /// (also in the middle of taking a folder, which must go on: the first upload into an empty library)
    private func clear() {
        list = DeviceList(); loose = []; met = .distantPast
        for k in [Key.list, Key.loose, Key.scope] { UserDefaults.standard.removeObject(forKey: k) }
    }
    func lookAgain() { met = .distantPast }

    // MARK: Drime

    /// Which library `list` is about
    private var scope: String { "\(DrimeAccountStore.account?.id ?? 0)/\(BackupPlace.shared.home)" }

    /// Before the first question about the backup: who else is there. Writes nothing.
    func look() async throws {
        guard let root = try await DrimeLayout.shared.findRoot() else { clear(); return }
        _ = try await gather(in: root)
        met = .distantPast
    }
    private func tell() async throws {
        guard DrimeAPI.shared.isConnected, !BackupEngine.shared.needsConsent, let root = try await DrimeLayout.shared.findRoot() else { return }
        _ = try await meet(in: root)
    }

    /// Reads what the other devices say, sorts out which folder is this one's, and writes this device's entry if it is news.
    /// Returns the folders in "Camera uploads".
    @discardableResult
    func meet(in root: DrimeEntry, now: Bool = false) async throws -> [DrimeEntry] {
        guard now || Date().timeIntervalSince(met) > Self.pause || UserDefaults.standard.string(forKey: Key.scope) != scope, let id else { return [] }
        let (folders, there) = try await gather(in: root)
        settle(id, folders)
        met = Date()
        if !there.incomplete, there.list[id]?.changedAt != list[id]?.changedAt || there.copies.count > 1 {
            // (a backup never waits for this: what could not be written is news again next time)
            do { try await write(in: root, replacing: there.copies) } catch {
                if error is CancellationError { throw error }
                Log.note("devices: the list could not be saved in Drime, tried again later")
            }
        }
        return folders
    }

    private struct There {
        var list = DeviceList(), copies: [Int64] = []
        /// A copy could not be loaded now: nothing is written, for it may say something this device doesn't know
        var incomplete = false
    }
    private func gather(in root: DrimeEntry) async throws -> ([DrimeEntry], There) {
        if UserDefaults.standard.string(forKey: Key.scope) != scope { clear(); UserDefaults.standard.set(scope, forKey: Key.scope) }
        let asked = scope, api = DrimeAPI.shared, all = try await api.children(of: root)
        let folders = all.filter(\.isFolder), files = all.filter { !$0.isFolder && DeviceList.matches($0.name) }
        var there = There(), broken = false
        for f in files {
            do {
                if let l = DeviceList.read(try await api.data(f.hash)) { there.list.add(l); there.copies.append(f.id) } else { broken = true }
            } catch DrimeError.http(404, _) {       // listed, but its content is gone
            } catch let e as DrimeError {           // it must not keep the backup from running
                Log.note("devices: a list could not be read – \(e.localizedDescription)")
                broken = true; there.incomplete = true
            }
        }
        guard asked == scope else { throw CancellationError() }   // another account or library meanwhile
        // Own changes that did not get there yet; if one copy can't be understood, also what is known of the others
        var l = there.list
        if broken { l.add(list) } else if let me = mine { l.add(me) }
        list = l
        let claimed = Set(list.devices.compactMap(\.folderID))
        let names = Set(list.devices.filter { $0.folderID == nil }.compactMap { $0.folderPath?.lowercased() })
        loose = folders.filter { !LocationRules.isYear($0.name) && !claimed.contains($0.id) && !names.contains("\(LocationRules.standard)/\($0.name)".lowercased()) }.map(\.name).sorted()
        keep()
        return (folders, there)
    }

    private func settle(_ id: String, _ folders: [DrimeEntry]) {
        let engine = BackupEngine.shared, chosen = BackupPlace.shared.chosen, d = UserDefaults.standard
        let now = Date().timeIntervalSince1970, before = list[id]
        var me = before ?? fresh(id)
        me.model = Self.model
        func path(_ f: DrimeEntry) -> String { "\(LocationRules.standard)/\(f.name)" }
        if me.hasFolder, let o = list.owner(of: me), o.id != id {
            me.leaveFolder()
            if chosen == nil { engine.deviceFolder = "" }
            Log.note("devices: the folder belongs to another device, this one gets its own")
        }
        if chosen == nil, let f = me.folderID {
            if let there = folders.first(where: { $0.id == f }) {      // also renamed in Drime
                if engine.deviceFolder != there.name { engine.deviceFolder = there.name }
                me.folderPath = path(there)
            } else { me.leaveFolder() }     // deleted or moved in Drime: a new one of that name is made with the next upload
        }
        if !d.bool(forKey: Key.settled) {
            // The first time since devices are told apart: is the folder this one has used until now really its own?
            d.set(true, forKey: Key.settled)
            if let c = chosen {
                if engine.enabled || sent(in: c.listed), list.owner(folder: c.id, path: c.path, workspace: other(c.workspace)) == nil {
                    me.take(folder: c.id, path: c.path, workspace: other(c.workspace), now: now)
                }
            } else if !engine.deviceFolder.isEmpty, !me.hasFolder {
                let name = engine.deviceFolder, used = engine.enabled || sent(in: name)
                let there = LocationRules.match(name, in: folders.map(\.name)).map { folders[$0] }
                if let there, DeviceList.keeps(name, kind: Self.kind, enabled: engine.enabled, sent: sent(in: name)),
                   list.owner(folder: there.id, path: path(there)) == nil {
                    me.take(folder: there.id, path: path(there), workspace: nil, now: now)
                } else {
                    if used, let there, !me.earlierFolders.contains(there.id) { me.earlierFolders.append(there.id) }
                    engine.deviceFolder = ""
                    Log.note("devices: the folder used so far is another device's, this one gets its own")
                }
            }
        }
        me.name = name      // last: it may follow the folder just settled
        if now - me.lastSeen > 86_400 { me.lastSeen = now }
        if me != before { change(me) }
        if let f = me.folderPath?.split(separator: "/").last, me.hasFolder { loose.removeAll { $0 == String(f) } }
    }
    private func other(_ workspace: Int64?) -> Int64? { (workspace ?? 0) == BackupPlace.shared.home ? nil : workspace ?? 0 }
    /// This device's own backup put something there.
    private func sent(in folder: String) -> Bool {
        let cloud = Ledger.shared.cloud
        return Ledger.shared.records.values.contains { r in
            r.sent?.contains { p in cloud[p.entry].map { $0.folder == folder || $0.folder.hasPrefix(folder + "/") } ?? false } ?? false
        }
    }

    /// Before a file goes to this device's folder: makes sure there is one, and that it is nobody else's.
    func claim() async throws {
        if claimed { return }
        if let claiming { return try await claiming.value }
        let t = Task { try await makeClaim() }
        claiming = t
        defer { if claiming == t { claiming = nil } }
        try await t.value
    }
    private func makeClaim() async throws {
        let layout = DrimeLayout.shared, engine = BackupEngine.shared, place = BackupPlace.shared
        let root = try await layout.makeRoot()
        let folders = try await meet(in: root, now: true)
        guard !claimed else { layout.deviceChanged(); WidgetFeeder.syncAccess(); return }
        guard let id else { throw DrimeError.notConnected }
        let now = Date().timeIntervalSince1970
        var me = mine ?? fresh(id)
        if let c = place.chosen {
            guard let base = layout.base else { throw BackupEngine.BackupError.folderGone }
            if let o = list.owner(folder: c.id, path: c.path, workspace: other(c.workspace)), o.id != id, !me.replaces.contains(o.id) {
                // both chose it: this device gets a folder of its own in there
                let there = try await DrimeAPI.shared.children(of: base.entry, type: "folder").map(\.name)
                let f = try await DrimeAPI.shared.createFolder(DeviceList.free(folderName, taken: there), in: base.entry)
                let l = BackupLocation(id: f.id, path: "\(c.path)/\(f.name)", workspace: c.workspace, workspaceName: c.workspaceName)
                guard place.chosen?.id == c.id else { throw CancellationError() }   // chosen anew meanwhile
                place.narrow(to: l); layout.rebase(f, l)
                me.take(folder: f.id, path: l.path, workspace: other(c.workspace), now: now)
            } else { me.take(folder: c.id, path: c.path, workspace: other(c.workspace), now: now) }
        } else {
            let names = folders.map(\.name)
            var there = LocationRules.match(engine.deviceFolder, in: names).map { folders[$0] }
            if let f = there, let o = list.owner(folder: f.id, path: "\(LocationRules.standard)/\(f.name)"), o.id != id, !me.replaces.contains(o.id) {
                there = nil; engine.deviceFolder = ""
            }
            let new = engine.deviceFolder.isEmpty ? DeviceList.free(folderName, taken: taken(names)) : engine.deviceFolder
            let f: DrimeEntry = if let there { there } else { try await DrimeAPI.shared.createFolder(new, in: root) }
            guard place.chosen == nil else { throw CancellationError() }
            engine.deviceFolder = f.name
            me.take(folder: f.id, path: "\(LocationRules.standard)/\(f.name)", workspace: nil, now: now)
            loose.removeAll { $0 == f.name }
        }
        change(me)
        UserDefaults.standard.set(true, forKey: Key.settled)
        layout.deviceChanged()
        Log.note("devices: this device has its folder")
        _ = try? await meet(in: root, now: true)     // writes it
        WidgetFeeder.syncAccess()
    }
    private var folderName: String { let n = DrimeLayout.folderName(name); return n.isEmpty ? Self.kind : n }

    /// Uploads the list as a new file. The copies it was made from go to the trash only once Drime proves it holds the new one.
    private func write(in root: DrimeEntry, replacing old: [Int64]) async throws {
        let dir = FileManager.default.temporaryDirectory
        let file = dir.appendingPathComponent("devices-\(UUID().uuidString).json"), body = dir.appendingPathComponent("devices-body-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: body) }
        try list.data().write(to: file, options: .atomic)
        let (sha, size) = try BackupEngine.sha256(of: file), api = DrimeAPI.shared
        let asked = scope, session = api.accountSession
        let u = DrimeAPI.Upload(file: file, name: DeviceList.name, size: size, mime: "application/json", parentID: root.id, sha256: sha,
                                lastModified: Int64(Date().timeIntervalSince1970 * 1000), workspace: root.workspaceId ?? 0)
        var r = try api.directUploadRequest(u, body: body)
        r.httpBody = try Data(contentsOf: body)
        let (d, resp) = try await api.send(r, retries: 1)
        guard asked == scope, api.accountSession == session else { return }
        let entry = try DrimeAPI.uploadResult(d, resp)
        guard try await api.verify(entry.id, sha256: sha) else { throw DrimeError.integrity }
        guard asked == scope, api.accountSession == session else { return }
        // Also when Drime numbered the new file's name ("fotos-devices (1).json"): numbered copies are read like any other
        try? await api.trash(old.filter { $0 != entry.id })
    }

    #if DEBUG
    /// As after an update from a version that knew no devices
    func sample(_ l: DeviceList, loose f: [String]) { list = l; loose = f }
    func forgetSettled() { UserDefaults.standard.removeObject(forKey: Key.settled) }
    #endif
}
