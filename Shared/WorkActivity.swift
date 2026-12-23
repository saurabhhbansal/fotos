import ActivityKit
import Foundation

/// The app's own Live Activity (Lock Screen, Dynamic Island). Shown where iOS does not run and show the work itself
/// (`LongWork`). Never holds names or pictures: anyone can see a Lock Screen.
struct WorkAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title: String
        var detail: String
        var symbol: String
        /// 0…1, nil: how much there is isn't known
        var fraction: Double?
        /// Nothing goes on until the app is opened
        var paused = false
    }
}

/// How the backup stands, for the status widget. The app writes it, the widget only reads it.
struct BackupGlance: Codable, Equatable {
    enum State: String, Codable { case upToDate, working, waiting, paused, problem, off }
    var state = State.off
    /// "Backing Up 12 Items", "Up to Date"
    var title = ""
    var detail = ""
    var left: Int?
    var lastRun: Date?
    var saved: Int?

    /// not in the folder "widget": `WidgetFeeder` clears that one
    private static var file: URL? { AppGroup.container?.appendingPathComponent("backup.json") }
    static func load() -> BackupGlance? {
        guard let f = file, let d = try? Data(contentsOf: f) else { return nil }
        return try? JSONDecoder().decode(BackupGlance.self, from: d)
    }
    func save() {
        guard let f = Self.file, let d = try? JSONEncoder().encode(self) else { return }
        try? d.write(to: f, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
