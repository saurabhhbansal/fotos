import Foundation
import Observation
import Contacts
import ImageIO
import CryptoKit

/// Names people by themselves, like Photos does with the contacts' pictures: the face in a contact's photo is compared
/// with the people nobody named yet. A clear match gives the name (marked as automatic, taken back with one tap), a
/// likely one is asked: "Is this …?". Answers are remembered with the person.
/// Everything happens on this iPhone, only with access to Contacts. Contact photos and their vectors are never uploaded.
@MainActor @Observable
final class ContactNaming {
    static let shared = ContactNaming()

    struct Question: Identifiable, Equatable, Sendable {
        let person: String
        let card: ContactMatcher.Card
        var id: String { person + "|" + card.id }
    }
    /// "Is this …?", the likeliest first.
    private(set) var questions: [Question] = []
    private var answers = 0

    private static let key = "people.contactNames"
    /// On unless switched off; does nothing without access to Contacts.
    var enabled = UserDefaults.standard.object(forKey: ContactNaming.key) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.key)
            if enabled { refresh(rescan: true) } else { questions = [] }
        }
    }

    @ObservationIgnored private var cards: [ContactMatcher.Card]?
    @ObservationIgnored private var cardsModel = ""
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var again = false

    private init() {}

    /// After people were grouped, or the contacts were allowed (`rescan`: read the contacts again).
    func refresh(rescan: Bool = false) {
        if rescan { cards = nil }
        guard enabled, ContactSearch.access == .allowed, VisionIndexer.recognisesFaces else { questions = []; return }
        guard task == nil else { again = true; return }
        task = Task {
            await run()
            task = nil
            if again { again = false; refresh() }
        }
    }

    private func run() async {
        let model = FaceModel.current
        if cards == nil || cardsModel != model.id {
            cards = await Self.readCards(model)
            cardsModel = model.id
            Log.note("people: \(cards?.count ?? 0) contacts with a recognisable photo")
        }
        guard let cards, !cards.isEmpty else { questions = []; return }
        let library = VisionIndexer.library()
        let matches = await Task.detached(priority: .utility) { () -> [ContactMatcher.Match] in
            let store = FaceStore.shared
            let unnamed = store.shown(withHidden: false, visible: library).filter { $0.name.isEmpty }
            guard !unnamed.isEmpty else { return [] }
            let ids = Set(unnamed.map(\.id))
            let looks = PeopleSuggestions.looks(store, library, model).filter { ids.contains($0.key) }
            let refused = Dictionary(uniqueKeysWithValues: unnamed.map { ($0.id, Set($0.notContacts ?? [])) })
            return ContactMatcher.match(cards, looks, refused: refused, tuning: model.tuning)
        }.value
        guard enabled, VisionIndexer.recognisesFaces else { return }
        var ask: [Question] = [], named = 0
        for m in matches {
            // named or answered while this ran
            guard let p = FaceStore.shared.person(m.person), p.name.isEmpty,
                  !(p.notContacts ?? []).contains(m.card.id) else { continue }
            if m.certain, Self.owner(of: m.card, besides: m.person) == nil {
                Self.name(m.person, m.card, automatic: true)
                named += 1
            } else {
                ask.append(Question(person: m.person, card: m.card))
            }
        }
        questions = ask
        if named > 0 {
            Log.note("people: \(named) named from contacts, \(ask.count) to ask")
            Self.changed()
        }
    }

    // MARK: Answers

    /// Yes: the name is given for good. If the contact is somebody already, both are the same person.
    func confirm(_ q: Question) {
        questions.removeAll { $0.id == q.id }
        guard FaceStore.shared.person(q.person) != nil else { return }
        if let owner = Self.owner(of: q.card, besides: q.person) {
            FaceStore.shared.merge(into: owner, [q.person])
            FaceStore.shared.updatePerson(owner) { $0.autoContact = nil }
            PersonThumbs.forget(owner)
        } else {
            Self.name(q.person, q.card, automatic: false)
        }
        Self.changed()
    }

    /// No: never asked again about this contact.
    func refuse(_ q: Question) {
        questions.removeAll { $0.id == q.id }
        Self.refuse(q.person, q.card.id)
        VisionSync.exportSoon()
    }

    /// The contact whose photo named this person, while nobody confirmed it.
    func automatic(_ person: String) -> String? {
        _ = answers      // menus showing this follow the answer
        return FaceStore.shared.person(person)?.autoContact
    }

    static func confirmName(_ person: String) {
        FaceStore.shared.updatePerson(person) { $0.autoContact = nil }
        changed()
    }

    /// Takes the automatic name back; this contact is not proposed for the person again.
    func undoName(_ person: String) {
        guard let p = FaceStore.shared.person(person), let contact = p.autoContact else { return }
        let born = cards?.first { $0.id == contact }?.birthDate
        FaceStore.shared.updatePerson(person) {
            $0.name = ""; $0.autoContact = nil
            if let born, $0.birthDate == born { $0.birthDate = nil }
        }
        Self.refuse(person, contact)
        if ContactLinks.contact(for: person) == contact { ContactLinks.set(nil, for: person) }
        Self.changed()
    }

    private static func refuse(_ person: String, _ contact: String) {
        FaceStore.shared.updatePerson(person) {
            var l = $0.notContacts ?? []
            if !l.contains(contact) { l.append(contact) }
            $0.notContacts = l
        }
    }

    private static func name(_ person: String, _ card: ContactMatcher.Card, automatic: Bool) {
        FaceStore.shared.updatePerson(person) {
            $0.name = card.name
            $0.autoContact = automatic ? card.id : nil
            $0.birthDate = $0.birthDate ?? card.birthDate
        }
        ContactLinks.set(card.id, for: person)
    }

    /// Somebody who already is this contact, or has its name.
    private static func owner(of card: ContactMatcher.Card, besides person: String) -> String? {
        let name = SearchText.fold(card.name)
        return FaceStore.shared.allPeople()
            .filter { $0.id != person && !$0.name.isEmpty }
            .sorted { $0.id < $1.id }
            .first { $0.autoContact == card.id || ContactLinks.contact(for: $0.id) == card.id || SearchText.fold($0.name) == name }?.id
    }

    private static func changed() {
        shared.answers += 1
        VisionSync.exportSoon()
        NotificationCenter.default.post(name: .peopleChanged, object: nil)
    }

    // MARK: Contacts

    /// The vectors of the contacts' photos go, too.
    func forgetFaces() {
        cards = nil; questions = []
        try? FileManager.default.removeItem(at: Self.file)
    }

    /// Face vectors of the contacts' photos, kept so a contact is read once per photo (this iPhone only, not backed up).
    private struct Stored: Codable { var hash: String; var model: String; var vector: String? }

    nonisolated private static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drime", isDirectory: true).appendingPathComponent("contact-faces.json")
    }

    private struct Entry: Sendable { let id: String; let name: String; let birthDate: String?; let hash: String }

    nonisolated private static func readCards(_ model: FaceModel) async -> [ContactMatcher.Card] {
        let entries = withPhotos()
        let old = (try? JSONDecoder().decode([String: Stored].self, from: Data(contentsOf: file))) ?? [:]
        var new: [String: Stored] = [:]
        var cards: [ContactMatcher.Card] = []
        for e in entries {
            var s: Stored
            if let o = old[e.id], o.hash == e.hash, o.model == model.id { s = o } else {
                s = Stored(hash: e.hash, model: model.id, vector: nil)
                if let image = picture(e.id) {
                    s.vector = await VisionWork.run { face(in: image, model) }.map(DetectedFace.pack)
                }
            }
            new[e.id] = s
            if let v = s.vector.flatMap(DetectedFace.unpack) {
                cards.append(ContactMatcher.Card(id: e.id, name: e.name, birthDate: e.birthDate, vector: v))
            }
        }
        if let d = try? JSONEncoder().encode(new) {
            try? d.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var url = file, values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        }
        return cards
    }

    /// Every contact with a photo and a name. The thumbnail tells whether the photo changed.
    nonisolated private static func withPhotos() -> [Entry] {
        let request = CNContactFetchRequest(keysToFetch: [CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                                                          CNContactBirthdayKey as CNKeyDescriptor,
                                                          CNContactImageDataAvailableKey as CNKeyDescriptor,
                                                          CNContactThumbnailImageDataKey as CNKeyDescriptor])
        var out: [Entry] = []
        try? CNContactStore().enumerateContacts(with: request) { c, _ in
            guard c.imageDataAvailable, let thumb = c.thumbnailImageData,
                  let name = CNContactFormatter.string(from: c, style: .fullName), !name.isEmpty else { return }
            let match = ContactMatch(id: c.identifier, name: name, birthday: c.birthday, thumbnail: nil, hasPhoto: true)
            let hash = SHA256.hash(data: thumb).prefix(8).map { String(format: "%02x", $0) }.joined()
            out.append(Entry(id: c.identifier, name: name, birthDate: match.birthDate, hash: hash))
        }
        return out
    }

    nonisolated private static func picture(_ contact: String) -> CGImage? {
        let keys = [CNContactImageDataKey as CNKeyDescriptor, CNContactThumbnailImageDataKey as CNKeyDescriptor]
        guard let c = try? CNContactStore().unifiedContact(withIdentifier: contact, keysToFetch: keys),
              let d = c.imageData ?? c.thumbnailImageData,
              let src = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                                            kCGImageSourceThumbnailMaxPixelSize: 1024] as CFDictionary)
    }

    /// The one face of the photo; a couple's picture names nobody.
    nonisolated private static func face(in image: CGImage, _ model: FaceModel) -> [Float]? {
        let found = ((try? VisionAnalyzer.faces(image)) ?? []).filter { $0.comparable(model) }.sorted { $0.w > $1.w }
        guard let first = found.first, found.count < 2 || found[1].w < first.w * 0.6 else { return nil }
        return first.embedding
    }
}
