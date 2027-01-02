import CoreSpotlight
import UniformTypeIdentifiers
import UIKit

/// iPhone-Suche (Spotlight) wie Fotos (REA: PXPhotoKitAssetSpotlightActionPerformer): Alben, benannte Personen und
/// Rückblicke sind dort auffindbar; Tippen öffnet sie hier (fotos://album|person|memory/<id>).
/// Nur Namen und Titel, keine Fotos – die bleiben auf dem Server. Je Konto: beim Wechsel wird alles ersetzt.
@MainActor
enum SpotlightIndex {
    private static let domain = "fotos"
    /// Entries of older versions ("homeroll") go with the first new ones, else everything would be found twice
    private static let domains = [domain, "homeroll"]

    /// A name in a link: "&" would end it ("Anna & Tom")
    private static let inQuery = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+#"))

    static func update(albums: [AlbumDTO], people: [PersonDTO], memories: [Memory], account: String) {
        guard !account.isEmpty else { return }
        var items: [CSSearchableItem] = []
        for a in albums {
            let attr = CSSearchableItemAttributeSet(contentType: .content)
            attr.title = a.albumName
            attr.contentDescription = String(localized: "Album in Fotos")
            attr.keywords = ["Album", a.albumName]
            items.append(item("album/\(a.id)", attr))
        }
        for p in people where !p.name.isEmpty {
            let attr = CSSearchableItemAttributeSet(contentType: .content)
            attr.title = p.name
            attr.contentDescription = String(localized: "Person in Fotos")
            attr.keywords = ["Person", "Photos of \(p.name)", p.name]
            items.append(item("person/\(p.id)?name=\(p.name.addingPercentEncoding(withAllowedCharacters: inQuery) ?? "")", attr))
        }
        for m in memories.prefix(30) {
            let attr = CSSearchableItemAttributeSet(contentType: .content)
            attr.title = m.title
            attr.contentDescription = String(localized: "Rückblick") + " · " + m.subtitle
            attr.keywords = ["Memory", m.title]
            items.append(item("memory/\(m.id)", attr))
        }
        let index = CSSearchableIndex.default(), d = UserDefaults.standard
        let now = Dictionary(items.map { ($0.uniqueIdentifier, $0.attributeSet.title ?? "") }, uniquingKeysWith: { a, _ in a })
        // another account, or an earlier version that didn't note what is in there: everything goes first
        let mark = domain + ":" + account
        guard d.string(forKey: accountKey) == mark, let before = d.dictionary(forKey: itemsKey) as? [String: String] else {
            index.deleteSearchableItems(withDomainIdentifiers: domains) { _ in index.indexSearchableItems(items) { _ in } }
            d.set(mark, forKey: accountKey); d.set(now, forKey: itemsKey); written = Date()
            return
        }
        // (they expire: once a day all of them again)
        guard before != now || Date().timeIntervalSince(written) > 86_400 else { return }
        // deleted, renamed, hidden or merged: not found any more
        let gone = before.keys.filter { now[$0] == nil }
        if !gone.isEmpty { index.deleteSearchableItems(withIdentifiers: gone) { _ in } }
        index.indexSearchableItems(items) { _ in }
        d.set(now, forKey: itemsKey); written = Date()
    }
    private static let accountKey = "spotlight.account", itemsKey = "spotlight.items"
    private static var written = Date.distantPast

    /// People were erased: their names are not found any more, whatever page is open.
    static func forgetPeople() {
        let d = UserDefaults.standard, all = d.dictionary(forKey: itemsKey) as? [String: String] ?? [:]
        let people = all.keys.filter { $0.hasPrefix("fotos://person/") }
        guard !people.isEmpty else { return }
        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: people) { _ in }
        d.set(all.filter { !$0.key.hasPrefix("fotos://person/") }, forKey: itemsKey)
    }

    /// Abmelden: nichts mehr in der iPhone-Suche
    static func clear() {
        for k in [accountKey, itemsKey] { UserDefaults.standard.removeObject(forKey: k) }
        CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: domains) { _ in }
    }

    private static func item(_ path: String, _ attr: CSSearchableItemAttributeSet) -> CSSearchableItem {
        let i = CSSearchableItem(uniqueIdentifier: "fotos://" + path, domainIdentifier: domain, attributeSet: attr)
        i.expirationDate = Date().addingTimeInterval(60 * 86_400)
        return i
    }
}
