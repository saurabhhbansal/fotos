import Foundation

/// Temporary files a killed app could not delete (iOS ends apps without running `defer`).
enum TempFiles {
    /// Judged by the time the file system last changed the file's entry: copies out of Photos can carry the photo's
    /// own dates, so a file written a second ago may claim to be years old.
    private static func age(_ u: URL) -> TimeInterval {
        let v = try? u.resourceValues(forKeys: [.attributeModificationDateKey])
        return v?.attributeModificationDate.map { Date().timeIntervalSince($0) } ?? 0
    }

    private static func clean(_ dir: URL, olderThan limit: TimeInterval, where match: (String) -> Bool = { _ in true }) {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        where match(f.lastPathComponent) && age(f) > limit { try? fm.removeItem(at: f) }
    }

    /// `uploads`: request bodies iOS is still sending. Off the main thread.
    static func sweep(uploads: Set<String>) {
        let hour: TimeInterval = 3600, day = 24 * hour
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        // copies of originals: being hashed or uploaded, or read by an open editor or share right now – hence the hours
        clean(fm.temporaryDirectory, olderThan: 6 * hour) { $0.hasPrefix("backup-") || $0.hasPrefix("original-") || $0.hasPrefix("captions-") }
        clean(fm.temporaryDirectory, olderThan: day) {
            $0.hasPrefix("frame-") || $0.hasPrefix("new-") || $0.hasPrefix("analysis-") || $0.hasPrefix("hidden-")
                || $0.hasPrefix("notes-") || $0.hasPrefix("devices-") || $0.hasPrefix("shared-hidden-")
                || $0 == "move-out" || $0 == "kuerzen" || $0.hasPrefix("rueckblick")
        }
        // an export the other app sent here: removed once read, left behind when iOS ends the app before that
        clean(URL.documentsDirectory.appendingPathComponent("Inbox"), olderThan: day) { $0.lowercased().hasSuffix(".fotosmove") }
        clean(BackgroundUploader.bodies, olderThan: hour) { !uploads.contains($0) }
        // compressed copies made for Photos (Free Up Space): moved into Photos at once, left only by a killed run
        clean(StandIn.folder, olderThan: day)
        // Live Photo motion prepared for playing: made again on demand
        clean(caches.appendingPathComponent("live"), olderThan: 7 * day)
    }
}
