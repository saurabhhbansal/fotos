import Foundation

/// Which contact is which person, from the contacts' photos: the mathematics only (`ContactNaming` reads the contacts
/// and applies the result). One contact photo is compared with the looks of each person nobody named yet.
enum ContactMatcher {
    struct Card: Sendable, Equatable {
        let id: String               // CNContact.identifier
        let name: String
        var birthDate: String?       // yyyy-MM-dd
        let vector: [Float]
    }

    struct Match: Sendable, Equatable {
        let person: String
        let card: Card
        let score: Float
        /// Clear enough to give the name without asking.
        let certain: Bool
    }

    /// Nobody else's contact photo may come this close when a name is given without asking / when asking.
    private static let certainLead: Float = 0.08
    private static let askLead: Float = 0.03

    /// `refused`: contacts each person is not. The surest match per contact may be certain; other people matching the
    /// same contact (someone split in two) are asked about.
    static func match(_ cards: [Card], _ looks: [String: [PeopleClusterer.Look]], refused: [String: Set<String>] = [:],
                      tuning t: FaceModel.Tuning) -> [Match] {
        var found: [Match] = []
        for (person, list) in looks {
            var best: (card: Card, score: Float)?
            var scores: [(card: Card, score: Float)] = []
            for c in cards where !(refused[person]?.contains(c.id) ?? false) {
                let s = list.map { FaceGrouping.average(c.vector, 1, $0.sum, $0.count) }.max() ?? -1
                scores.append((c, s))
                if s > best?.score ?? t.nameSuggest || (s == best?.score && c.id < best!.card.id) { best = (c, s) }
            }
            guard let best else { continue }
            // the same person may be in the contacts twice
            let next = scores.filter { $0.card.name != best.card.name }.map(\.score).max() ?? -1
            guard best.score - next >= askLead else { continue }
            found.append(Match(person: person, card: best.card, score: best.score,
                               certain: best.score >= t.nameByItself && best.score - next >= certainLead))
        }
        found.sort { $0.score != $1.score ? $0.score > $1.score : $0.person < $1.person }
        var named = Set<String>()
        return found.map { m in
            guard m.certain, !named.insert(m.card.name).inserted else { return m }
            return Match(person: m.person, card: m.card, score: m.score, certain: false)
        }
    }
}
