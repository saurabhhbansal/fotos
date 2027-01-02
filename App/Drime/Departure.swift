import Foundation

/// A deletion, written down before iOS asks about it: the app can be ended right after Photos let go of the photos, or Drime can be out of
/// reach by then, and nobody else would remember that their files in Drime were to go as well. Foundation only – tested by scripts/check-backup.swift.
/// Kept in the ledger's table `departure`: new fields must be Optional.
struct Departure: Codable, Equatable, Sendable {
    /// What the library shows as one item
    struct Item: Codable, Equatable, Sendable {
        /// What Photos holds of it: the original, or the compressed copies of a freed one (localIdentifiers). Empty: only in Drime.
        var photos: [String]
        /// Its records in the ledger (localIdentifiers)
        var records: [String]
        /// Its files in Drime
        var files: [Int64]
        /// It was hidden: recovered in Drime, these IDs are hidden still
        var hidden: [String]
    }
    var id: String
    /// Seconds since 1970
    var at: Double
    var items: [Item]
    /// Photos has removed them. false: iOS had not answered when this was written.
    var removed = false

    /// What is to be finished. `present`: which of `photos` the library has now, everything in it visible. A photo that is there was never
    /// deleted, or was recovered since: it keeps its files. What is only in Drime goes along with the others, never on its own account.
    func due(present: Set<String>) -> [Item] {
        let all = items.flatMap(\.photos), gone = removed || (!all.isEmpty && present.isDisjoint(with: all))
        return items.filter { $0.photos.isEmpty ? gone : present.isDisjoint(with: $0.photos) }
    }
}
