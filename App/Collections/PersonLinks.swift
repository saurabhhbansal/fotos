import SwiftUI
import Contacts
import ContactsUI

/// Which contact a person is, noted on this iPhone. The contact's name and birthday are taken over once, when it is chosen.
enum ContactLinks {
    /// person → identifier of the contact
    private static let key = "contactLinks"
    /// People whose picture is the contact's photo and not their face
    private static let photoKey = "contactLinks.photo"
    private static var defaults: UserDefaults { .standard }

    static func contact(for person: String) -> String? { defaults.dictionary(forKey: key)?[person] as? String }
    static func set(_ contact: String?, for person: String) {
        var all = defaults.dictionary(forKey: key) ?? [:]
        all[person] = contact
        defaults.set(all, forKey: key)
        if contact == nil { setUsesPhoto(false, for: person) }
    }

    static func usesPhoto(_ person: String) -> Bool { defaults.stringArray(forKey: photoKey)?.contains(person) == true }
    static func setUsesPhoto(_ on: Bool, for person: String) {
        let others = (defaults.stringArray(forKey: photoKey) ?? []).filter { $0 != person }
        defaults.set(on ? others + [person] : others, forKey: photoKey)
    }

    static func forgetAll() {
        defaults.removeObject(forKey: key); defaults.removeObject(forKey: photoKey)
    }
}

/// Apple's own page to choose a contact. It runs outside the app, so it needs no access to the contacts. Shown by UIKit:
/// inside a sheet of SwiftUI it stays empty.
@MainActor
final class ContactPicker: NSObject, @preconcurrency CNContactPickerDelegate {
    /// The page keeps its delegate only weakly
    private static var open: ContactPicker?
    private let chosen: (ContactMatch) -> Void
    private init(_ chosen: @escaping (ContactMatch) -> Void) { self.chosen = chosen }

    static func show(_ chosen: @escaping (ContactMatch) -> Void) {
        let page = CNContactPickerViewController(), picker = ContactPicker(chosen)
        page.delegate = picker
        open = picker
        AppWindow.key?.rootViewController?.inFront.present(page, animated: true)
    }

    func contactPicker(_ page: CNContactPickerViewController, didSelect c: CNContact) {
        let name = [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
        chosen(ContactMatch(id: c.identifier, name: name, birthday: c.birthday, thumbnail: nil, hasPhoto: false))
        Self.open = nil
    }
    func contactPickerDidCancel(_ page: CNContactPickerViewController) { Self.open = nil }
}

/// "Don't Feature This Person": people whose photos are left out of memories and Featured Photos. Kept on this iPhone.
@MainActor
enum NotFeatured {
    private static let key = "people.notFeatured"
    /// Their photos, looked up once while the app runs
    private static var photosOf: [String: Set<String>] = [:]
    private static var cachedRevision = -1

    static var people: Set<String> { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
    static func contains(_ person: String) -> Bool { people.contains(person) }

    static func set(_ person: String, _ on: Bool, app: AppModel) {
        let others = people.subtracting([person])
        UserDefaults.standard.set((on ? others.union([person]) : others).sorted(), forKey: key)
        photosOf[person] = nil
        app.toast(on ? "Won't appear in memories and featured photos anymore" : "Will be featured again")
        NotificationCenter.default.post(name: .notFeaturedChanged, object: nil)
    }

    static func photos() async -> Set<String> {
        let rev = FaceStore.shared.revision
        if cachedRevision != rev { photosOf = [:]; cachedRevision = rev }
        var all = Set<String>()
        for person in people {
            if photosOf[person] == nil {
                let found = try? await ImmichClient.shared.search(filter: ["personIds": ["any": [person]]], size: 200_000)
                photosOf[person] = found.map { Set($0.map(\.id)) }      // asked again next time when it failed
            }
            all.formUnion(photosOf[person] ?? [])
        }
        return all
    }
}
