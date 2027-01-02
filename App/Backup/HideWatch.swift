import Foundation

/// Why a hidden photo is still in iPhone Photos
enum HideTrouble: String {
    case record, photos, drime, preview, save, missing, upload, files, burst, held, wifi, compare, icloud, clouds, cloudCopy

    var text: String {
        switch self {
        case .record: String(localized: "Not in Drime yet")
        case .photos: String(localized: "Photos didn’t hand over the original in time. It may be in iCloud only.")
        case .drime: String(localized: "Drime didn’t confirm the file in time")
        case .preview: String(localized: "Photos didn’t deliver a picture for the preview")
        case .save: String(localized: "The preview couldn’t be saved on this iPhone")
        case .missing: String(localized: "Drime has no identical copy of the original")
        case .upload: String(localized: "The upload to Drime didn’t get on")
        case .files: String(localized: "An extra file (RAW, edit or burst) isn’t in Drime yet")
        case .burst: String(localized: "The burst isn’t complete on this iPhone")
        case .wifi: String(localized: "A very large video: needs Wi-Fi once, to compare it with its copy in Drime")
        case .compare: String(localized: "A very large video: comparing it with its copy in Drime isn’t finished")
        case .held: String(localized: "Not tried yet")
        case .icloud: String(localized: "The original is in iCloud and hasn’t arrived on this iPhone yet")
        case .clouds: String(localized: "Your library uses a cloud that isn’t connected in this app. Connect it, or update Fotos.")
        case .cloudCopy: String(localized: "Not copied to all your clouds yet")
        }
    }

    /// While it is being done
    var doing: String {
        switch self {
        case .icloud: String(localized: "Loading the original from iCloud")
        case .photos: String(localized: "Reading the original")
        case .upload, .record, .missing: String(localized: "Uploading to Drime")
        case .drime: String(localized: "Drime is checking its copy")
        case .compare, .wifi: String(localized: "Comparing with the copy in Drime")
        case .files, .burst: String(localized: "Saving its extra files")
        case .preview, .save, .held, .clouds, .cloudCopy: String(localized: "Keeping a preview")
        }
    }
    /// How much of the way for one photo lies behind it, `part` of this step being done
    func share(_ part: Double) -> Double {
        let p = min(max(part, 0), 1)
        return switch self {
        case .icloud: 0.3 * p
        case .photos: 0.3 + 0.3 * p
        case .upload: 0.6 * p
        case .drime: 0.62
        case .compare: 0.62 + 0.32 * p
        case .files: 0.94
        case .preview, .save: 0.97
        default: 0
        }
    }
}

/// What Hide is doing with each photo at this moment, whether that moves on, and why the last try failed. Without it a
/// photo that does not leave Photos is only a number that stands still.
final class HideWatch: @unchecked Sendable {
    static let shared = HideWatch()
    private static let key = "hidden.why"
    private let lock = NSLock()
    /// Photos being worked on: the step, how often something has moved, and whether it was given up
    private var active: [String: (step: HideTrouble, moves: Int, late: Bool, part: Double?, since: Date)] = [:]
    /// localIdentifier → `HideTrouble`, or "=" and a sentence
    private var why = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]

    struct Reason: Error { let trouble: HideTrouble; init(_ t: HideTrouble) { trouble = t } }

    func begin(_ id: String) { lock.withLock { active[id] = (.drime, 0, false, nil, Date()) } }
    func end(_ id: String, ok: Bool) { lock.withLock { active[id] = nil; if ok { why[id] = nil } } }
    func now(_ id: String, _ step: HideTrouble) {
        lock.withLock { active[id]?.step = step; active[id]?.moves += 1; active[id]?.part = nil }
    }
    func moved(_ id: String, part: Double? = nil) { lock.withLock { active[id]?.moves += 1; if let part { active[id]?.part = part } } }
    func moved(_ id: String, _ step: HideTrouble, part: Double?) {
        lock.withLock { active[id]?.moves += 1; active[id]?.step = step; active[id]?.part = part }
    }
    /// What is being worked on, the longest first
    var working: [(id: String, step: HideTrouble, part: Double?)] {
        lock.withLock { active.filter { !$0.value.late }.sorted { ($0.value.since, $0.key) < ($1.value.since, $1.key) }.map { ($0.key, $0.value.step, $0.value.part) } }
    }
    func moves(_ id: String) -> Int { lock.withLock { active[id]?.moves ?? 0 } }

    /// Given up: the step it was in is the reason, whatever its cancelled work still reports.
    func late(_ id: String) { lock.withLock { guard let a = active[id], !a.late else { return }; active[id]?.late = true; why[id] = a.step.rawValue } }
    /// Only of photos being hidden (the same work is done for other purposes, too).
    func failed(_ id: String, _ t: HideTrouble) { set(id, t.rawValue) }
    func failed(_ id: String, _ e: Error) {
        if e is CancellationError || (e as? URLError)?.code == .cancelled { return }
        let known: HideTrouble? = switch e {
        case let r as Reason: r.trouble
        case BackupEngine.BackupError.onlyInICloud, BackupEngine.BackupError.stalled, BackupEngine.BackupError.noOriginal: .photos
        case let u as URLError where u.code == .timedOut: .drime
        default: nil
        }
        set(id, known?.rawValue ?? "=" + BackupEngine.reason(e).text)
    }
    private func set(_ id: String, _ s: String) { lock.withLock { if let a = active[id], !a.late { why[id] = s } } }
    /// Not tried, or known by another ID
    func note(_ id: String, _ t: HideTrouble) { lock.withLock { why[id] = t.rawValue } }
    func copy(_ id: String, to others: [String]) { lock.withLock { for o in others where o != id { why[o] = why[id] } } }

    /// Whose last try failed for this reason
    func ids(_ t: HideTrouble) -> [String] { lock.withLock { why.filter { $0.value == t.rawValue }.map(\.key) } }

    func reason(_ ids: [String]) -> String {
        let s = lock.withLock { ids.compactMap { why[$0] }.first } ?? HideTrouble.held.rawValue
        return s.hasPrefix("=") ? String(s.dropFirst()) : (HideTrouble(rawValue: s) ?? .held).text
    }
    /// Keeps the reasons of these only, also for the next start.
    func save(_ still: Set<String>) {
        let all = lock.withLock { () -> [String: String] in why = why.filter { still.contains($0.key) }; return why }
        UserDefaults.standard.set(all, forKey: Self.key)
    }

    /// For the log: what is being done, and the reasons with how many each. No file names (iOS quotes them).
    var doing: String { Self.count(lock.withLock { active.values.map(\.step.rawValue) }) }
    func reasons(_ ids: [String]) -> String {
        Self.count(lock.withLock { ids.map { why[$0].map { !$0.hasPrefix("=") ? $0 : $0.contains("“") ? "file error" : "“\($0.dropFirst().prefix(80))”" } ?? "none" } })
    }
    private static func count(_ l: [String]) -> String {
        Dictionary(grouping: l, by: { $0 }).map { "\($0.key) \($0.value.count)" }.sorted().joined(separator: ", ")
    }
}
