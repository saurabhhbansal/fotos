import Foundation

/// Decisions of the backup, without PhotoKit or the network (checked on their own: scripts/check-backup.swift).
/// What a run uploads and what the screens count as "not backed up" come from the same rules, so the two cannot drift apart.
enum BackupRules {
    /// What an item of the iPhone's library needs.
    enum Need: Equatable {
        case nothing
        /// No record yet: the original (with Live Photo motion and edit)
        case original
        /// Changed in Photos since its backup: `afterChange` tells an edit from a mere favorite or caption
        case changed
    }

    /// `record`: Photos' modification date at the time of its backup, nil when it was never backed up.
    static func need(modified: Double?, record: Double?, freed: Bool, compressedCopy: Bool, sharedAlbum: Bool) -> Need {
        if compressedCopy || sharedAlbum { return .nothing }
        guard let record else { return .original }
        if freed { return .nothing }
        guard let modified, modified > record + 1 else { return .nothing }
        return .changed
    }

    enum Change: Equatable { case upload, noteOnly }
    /// Photos moves the modification date for favorites, albums, places and its own analysis too: without a rendered
    /// edit there is nothing to upload. A file list without the original is not trusted (Photos could not read it now).
    static func afterChange(hasOriginal: Bool, hasRendition: Bool) -> Change {
        hasOriginal && !hasRendition ? .noteOnly : .upload
    }

    /// Automatic runs try a failing item again after 15 min, 1 h, 4 h, 16 h, then daily; a lost connection at once.
    /// "Back Up Now" tries everything.
    static func retryDelay(_ kind: BackupIssue.Kind, attempts: Int) -> TimeInterval {
        if kind == .network { return 0 }
        return min(24 * 3600, 900 * pow(4, Double(max(0, min(attempts, 10) - 1))))
    }

    /// The rest of the run would fail the same way: stop after a few in a row instead of failing every item.
    static func endsRun(_ kind: BackupIssue.Kind, inARow: Int) -> Bool {
        switch kind {
        case .network, .server, .phoneStorage: inARow >= 4
        case .icloud, .file, .other: false
        }
    }

    /// Why an item failed, in words the owner can act on.
    static func reason(domain: String, code: Int, text: String) -> (kind: BackupIssue.Kind, text: String) {
        switch (domain, code) {
        case ("PHPhotosErrorDomain", 3164), ("PHPhotosErrorDomain", 3169):
            return (.icloud, "The original is in iCloud and couldn’t be downloaded")
        case ("PHPhotosErrorDomain", 3302), ("PHPhotosErrorDomain", 3303), ("PHPhotosErrorDomain", 3201):
            return (.file, "Photos can’t deliver the original file")
        case ("PHPhotosErrorDomain", 3305), (NSCocoaErrorDomain, 640), (NSPOSIXErrorDomain, 28):
            return (.phoneStorage, "Not enough free space on this iPhone to prepare the upload")
        case ("PHPhotosErrorDomain", 3310), ("PHPhotosErrorDomain", 3311):
            return (.file, "Photos doesn’t give this app access to the item")
        case (NSURLErrorDomain, -999):
            return (.network, "The upload was interrupted")
        case (NSURLErrorDomain, _):
            return (.network, "Connection lost during the upload")
        default:
            if domain.contains("CloudPhotoLibrary") || domain.contains("CKError") {
                return (.icloud, "The original is in iCloud and couldn’t be downloaded")
            }
            return (.other, text.isEmpty ? "Unknown error (\(domain) \(code))" : text)
        }
    }

    /// A name Drime accepts: never empty, always with an extension (it decides there whether a file is a photo).
    static func uploadName(_ name: String, ext: String?, fallback: String) -> String {
        var n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty || n.hasPrefix(".") { n = fallback + n }
        if (n as NSString).pathExtension.isEmpty, let ext, !ext.isEmpty { n += ".\(ext)" }
        return n
    }
}

/// Why an item is not in Drime yet. Kept until it is (new fields must be Optional, like all stored structs).
struct BackupIssue: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case network, server, icloud, file, phoneStorage, other }
    var localID: String
    var name: String
    var kind: Kind
    var reason: String
    var attempts: Int
    var last: Date
    var id: String { localID }

    func due(_ now: Date) -> Bool { now.timeIntervalSince(last) >= BackupRules.retryDelay(kind, attempts: attempts) }
}

/// The file in "Camera uploads" that keeps the hidden list (`HiddenSync`).
enum HiddenListFile {
    /// The upload strips a leading dot (`safeFilename`), so this is the name Drime really stores.
    static let name = "drime-photos-hidden.json"

    /// Exactly this file, with or without the dot – never another file whose name merely starts like it.
    static func matches(_ n: String) -> Bool { n == name || n == "." + name }

    /// The copy written last: by its own date, then by entry ID.
    static func newest(_ files: [(id: Int64, modified: Int64?)]) -> Int64? {
        files.max { ($0.modified ?? 0, $0.id) < ($1.modified ?? 0, $1.id) }?.id
    }
}
