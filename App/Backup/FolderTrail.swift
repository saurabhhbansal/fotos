import Foundation

/// Whether a file in Drime can be reached from the top: nobody knows if Drime lists or marks the files inside a folder that was moved to
/// the trash, so the app follows the folders itself. Without the network (checked by scripts/check-backup.swift); `DrimeNow` asks.
struct FolderTrail: Sendable {
    enum Folder: Equatable, Sendable {
        /// Out of the trash, in this folder (nil: at the top)
        case inside(Int64?)
        /// In the trash, marked as deleted, or not to be found
        case gone
    }
    enum Step: Equatable { case there, gone, ask(Int64) }

    private var known: [Int64: Folder] = [:]

    /// `trashed`: what the trash lists, files and folders
    init(trashed: Set<Int64> = []) { for id in trashed { known[id] = .gone } }

    mutating func learn(_ id: Int64, _ f: Folder) { if known[id] != .gone { known[id] = f } }

    /// For a file in `parent`: there, gone, or the next folder to ask about.
    func next(from parent: Int64?) -> Step {
        var at = parent, seen = Set<Int64>()
        while let id = at {
            guard seen.insert(id).inserted, seen.count <= 60 else { return .gone }     // a ring leads to no top
            switch known[id] {
            case nil: return .ask(id)
            case .gone: return .gone
            case .inside(let above): at = above
            }
        }
        return .there
    }
}
