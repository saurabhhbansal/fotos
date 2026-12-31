import UIKit
import WidgetKit

/// Füllt den gemeinsamen Speicher für die Widgets (Rückblicke + ausgewählte Fotos) und gibt den Zugang
/// an die Teilen-Erweiterung weiter. Läuft beim Wechsel in den Hintergrund.
@MainActor
enum WidgetFeeder {
    private static var running = false
    private static var last = Date.distantPast
    /// Counts `clear()`: what was being made for the account before must not be written afterwards
    private static var cleared = 0

    /// Höchstens alle 30 min neu; beim Wechsel in den Hintergrund mit Schonfrist von iOS (sonst friert iOS die App mittendrin ein).
    static func update(timeline: TimelineStore, force: Bool = false) async {
        guard !running, force || Date().timeIntervalSince(last) > 1800 else { return }
        running = true; defer { running = false }
        let bg = UIApplication.shared.beginBackgroundTask(withName: "widget") {}
        defer { UIApplication.shared.endBackgroundTask(bg) }
        let turn = cleared
        await fill(timeline)
        if turn == cleared { last = Date() }
    }

    /// Disconnected: nothing of the account stays on the Home Screen. Filled again from this iPhone's photos when the app is left.
    static func clear() {
        cleared += 1
        last = .distantPast
        if let dir = WidgetSnapshot.folder { try? FileManager.default.removeItem(at: dir) }
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// Hidden a moment ago: off the Home Screen now, not with the next refill (at most every 30 minutes).
    static func remove(_ ids: Set<String>) {
        guard !ids.isEmpty, let dir = WidgetSnapshot.folder, let old = WidgetSnapshot.load() else { return }
        let new = without(ids, old)
        guard new.photos != old.photos || new.memories != old.memories else { return }
        new.save()
        let keep = Set((new.memories + new.photos).map(\.file))
        for i in old.memories + old.photos where !keep.contains(i.file) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(i.file)) }
        last = .distantPast   // refilled the next time the app is left
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// Also a memory whose cover is one of them.
    private static func without(_ ids: Set<String>, _ s: WidgetSnapshot) -> WidgetSnapshot {
        var s = s
        s.memories.removeAll { HiddenRules.shows(file: $0.file, ids) }
        s.photos.removeAll { ids.contains($0.id) || HiddenRules.shows(file: $0.file, ids) }
        return s
    }

    private static func fill(_ timeline: TimelineStore) async {
        guard let dir = WidgetSnapshot.folder else { return }
        let turn = cleared
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let center = MemoryCenter.shared
        if center.items.isEmpty, let server = try? await ImmichClient.shared.memories() {
            await center.rebuild(timeline: timeline, server: server)
        }
        center.removeUnavailable()   // hidden or deleted since the memories were made
        var snap = WidgetSnapshot()
        // Rückblicke: die „Heute vor …“ zuerst, dann die übrigen
        let mems = Array(center.items.prefix(6))
        let memFiles = await files(mems.map(\.key.id), dir)
        for (m, f) in zip(mems, memFiles) {
            if let f { snap.memories.append(.init(id: m.id, title: m.title, subtitle: m.subtitle, file: f, memory: true)) }
        }
        // Ausgewählte Fotos: Favoriten mit Vorschau, sonst zufällige Server-Auswahl
        let favs = timeline.shownLoaded.filter { $0.isFavorite && $0.isImage && ImageCache.shared.hash($0.id) != nil }.shuffled()
        var pool = Array(favs.prefix(12))
        if pool.count < 6, let r = try? await ImmichClient.shared.random(size: 12) { pool += r.map(\.asset).filter(\.isImage) }
        let photos = Array(pool.prefix(10))
        let photoFiles = await files(photos.map(\.id), dir)
        for (a, f) in zip(photos, photoFiles) {
            if let f { snap.photos.append(.init(id: a.id, title: Fmt.dayLongMonthYear.string(from: a.date), subtitle: a.city ?? "", file: f, memory: false)) }
        }
        guard turn == cleared else { try? FileManager.default.removeItem(at: dir); return }
        // hidden while the pictures were made
        snap = without(Set(PhotoIndex.shared.hiddenIDs).union(Ledger.shared.extras.filter { $0.value.hidden == true }.keys), snap)
        // alte Bilder wegräumen
        let keep = Set((snap.memories + snap.photos).map(\.file) + ["snapshot.json"])
        for f in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where !keep.contains(f) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
        }
        snap.save()
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// Mehrere Bilder gleichzeitig (Reihenfolge bleibt).
    private static func files(_ ids: [String], _ dir: URL) async -> [String?] {
        await withTaskGroup(of: (Int, String?).self) { g in
            for (i, id) in ids.enumerated() { g.addTask { (i, await write(id, to: dir)) } }
            var out = [String?](repeating: nil, count: ids.count)
            for await (i, f) in g { out[i] = f }
            return out
        }
    }

    /// Vorschau verkleinert (≤ 700 px) als JPEG – Widgets haben wenig Arbeitsspeicher.
    private static func write(_ id: String, to dir: URL) async -> String? {
        // another name once the picture was edited, so that the widget takes the new one
        let edition = (ImageCache.shared.version(id) ?? "v0").prefix(24).map { $0 == "/" ? "_" : $0 }
        let name = id + "-" + String(edition) + ".jpg"
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) { return name }
        guard let img = await ImageCache.shared.load(id, .preview) else { return nil }
        // in echten Pixeln (Faktor 1) – Widgets lehnen Bilder über ~1,2 Megapixel ab
        let px = CGSize(width: img.size.width * img.scale, height: img.size.height * img.scale)
        let s = min(1, 700 / max(px.width, px.height))
        let size = CGSize(width: (px.width * s).rounded(), height: (px.height * s).rounded())
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
        guard let d = small.jpegData(compressionQuality: 0.82) else { return nil }
        try? d.write(to: dir.appendingPathComponent(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return name
    }

    /// Zugang für die Teilen-Erweiterung aktuell halten.
    static func syncAccess() {
        let c = ImmichClient.shared
        let api = DrimeAPI.shared, folder = "\(BackupPlace.shared.path)/Shared"
        let account = DrimeAccountStore.account?.id
        if let u = c.baseURL, let t = c.token, Devices.shared.claimed {
            AppGroup.saveAccess(.init(server: u.absoluteString, token: t, folder: folder,
                                      expires: api.signedIn ? (api.oauth.expires ?? .distantPast).timeIntervalSince1970 : nil, account: account, workspace: BackupPlace.shared.workspace))
        } else if api.needsReconnect || c.token != nil {
            // No token: what is shared now waits in the inbox, until the user signed in again or for the app, which makes this device's
            // folder first (never into one that may be another device's)
            AppGroup.saveAccess(.init(server: DrimeAPI.base.absoluteString, token: "", folder: folder, expires: 0, account: account, workspace: BackupPlace.shared.workspace))
        }
        else { AppGroup.saveAccess(nil) }
    }
}
