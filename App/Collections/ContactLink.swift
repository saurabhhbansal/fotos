import SwiftUI
import Contacts

/// A contact offered while a person's name is typed.
struct ContactMatch: Identifiable, Sendable, Equatable {
    let id: String               // CNContact.identifier
    let name: String
    let birthday: DateComponents?
    let thumbnail: Data?
    let hasPhoto: Bool

    /// "yyyy-MM-dd" like the people's birthDate, when the contact has a full birthday
    var birthDate: String? {
        guard let b = birthday, let y = b.year, let m = b.month, let d = b.day else { return nil }
        return String(format: "%04d-%02d-%02d", y, m, d)
    }
}

/// Searching the contacts by name (needs the Contacts permission, asked when the name field is first used).
enum ContactSearch {
    enum Access: Sendable { case unknown, allowed, denied }

    static var access: Access {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized, .limited: .allowed
        case .notDetermined: .unknown
        default: .denied
        }
    }

    /// Asks once (the system remembers the answer); afterwards only reads the state.
    static func requestAccess() async -> Access {
        guard access == .unknown else { return access }
        _ = try? await CNContactStore().requestAccess(for: .contacts)
        return access
    }

    /// Contacts whose name matches what was typed (any word of it), best first.
    static func find(_ text: String, limit: Int = 8) async -> [ContactMatch] {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, access == .allowed else { return [] }
        return await Task.detached(priority: .userInitiated) { () -> [ContactMatch] in
            let keys: [CNKeyDescriptor] = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                                           CNContactBirthdayKey as CNKeyDescriptor,
                                           CNContactThumbnailImageDataKey as CNKeyDescriptor,
                                           CNContactImageDataAvailableKey as CNKeyDescriptor]
            guard let found = try? CNContactStore().unifiedContacts(matching: CNContact.predicateForContacts(matchingName: q),
                                                                    keysToFetch: keys) else { return [] }
            let folded = SearchText.fold(q)
            let list = found.compactMap { c -> ContactMatch? in
                let name = CNContactFormatter.string(from: c, style: .fullName)
                    ?? [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " ")
                guard !name.isEmpty else { return nil }
                return ContactMatch(id: c.identifier, name: name, birthday: c.birthday,
                                    thumbnail: c.thumbnailImageData, hasPhoto: c.imageDataAvailable)
            }
            // names starting with what was typed first, then alphabetically
            return list.sorted {
                let a = SearchText.fold($0.name).hasPrefix(folded), b = SearchText.fold($1.name).hasPrefix(folded)
                return a != b ? a : $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            .prefix(limit).map { $0 }
        }.value
    }

    /// The linked contact's photo as a square JPEG for the person's picture (nil without access or photo).
    static func photo(_ contact: String, edge: CGFloat = 320) async -> Data? {
        guard access == .allowed else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> Data? in
            let keys: [CNKeyDescriptor] = [CNContactImageDataKey as CNKeyDescriptor, CNContactThumbnailImageDataKey as CNKeyDescriptor]
            guard let c = try? CNContactStore().unifiedContact(withIdentifier: contact, keysToFetch: keys),
                  let d = c.imageData ?? c.thumbnailImageData, let img = UIImage(data: d) else { return nil }
            let side = min(img.size.width, img.size.height)
            guard side > 0 else { return nil }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let scale = edge / side
            let size = CGSize(width: img.size.width * scale, height: img.size.height * scale)
            return UIGraphicsImageRenderer(size: CGSize(width: edge, height: edge), format: format).image { _ in
                img.draw(in: CGRect(x: (edge - size.width) / 2, y: (edge - size.height) / 2, width: size.width, height: size.height))
            }.jpegData(compressionQuality: 0.85)
        }.value
    }
}

/// Naming a person: what is typed, with matching contacts offered underneath (like Photos). Choosing a contact
/// takes its name (and birthday) and links it.
struct PersonNamePrompt: View {
    let title: String
    @State var text: String
    /// The name, and the contact when one was chosen.
    let onSave: (String, ContactMatch?) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var access = ContactSearch.access
    @State private var matches: [ContactMatch] = []

    init(title: String, text: String, onSave: @escaping (String, ContactMatch?) -> Void) {
        self.title = title
        _text = State(initialValue: text)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(String(localized: "Name"), text: $text)
                        .focused($focused)
                        .textContentType(.name)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(save)
                } footer: {
                    if access == .denied {
                        Text(String(localized: "Allow access to Contacts in Settings to choose a name from your contacts."))
                    }
                }
                if !matches.isEmpty {
                    Section(String(localized: "Contacts")) {
                        ForEach(matches) { m in
                            Button { choose(m) } label: { row(m) }
                                .buttonStyle(.plain)
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button(String(localized: "Abbrechen")) { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Sichern"), action: save).bold()
                        .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task { try? await Task.sleep(for: .milliseconds(350)); focused = true }
        // the permission is asked when the field is first used, not when the sheet opens
        .onChange(of: focused) { _, on in
            guard on, access == .unknown else { return }
            Task {
                access = await ContactSearch.requestAccess()
                if access == .allowed { ContactNaming.shared.refresh(rescan: true) }
            }
        }
        .task(id: "\(text)|\(access)") {
            guard access == .allowed else { matches = []; return }
            try? await Task.sleep(for: .milliseconds(150))   // typing: wait for a pause
            guard !Task.isCancelled else { return }
            let found = await ContactSearch.find(text)
            guard !Task.isCancelled else { return }
            matches = found
        }
    }

    private func row(_ m: ContactMatch) -> some View {
        HStack(spacing: 12) {
            Group {
                if let d = m.thumbnail, let img = UIImage(data: d) {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    Image(systemName: "person.crop.circle.fill").resizable().scaledToFit().foregroundStyle(.secondary)
                }
            }
            .frame(width: 36, height: 36).clipShape(Circle())
            Text(m.name).foregroundStyle(.primary)
            Spacer()
        }
        .contentShape(.rect)
    }

    private func save() {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        onSave(t, nil)   // typed: linked to no contact (only choosing one links it)
        dismiss()
    }

    private func choose(_ m: ContactMatch) {
        onSave(m.name, m); dismiss()
    }
}

// MARK: Names from the contacts' photos (ContactNaming)

/// "Is this …?" at the top of People: a face that looks like a contact's photo. Yes names the person, No is remembered.
struct PersonQuestionCard: View {
    @State private var naming = ContactNaming.shared

    var body: some View {
        if let q = naming.questions.first {
            HStack(spacing: 14) {
                PersonThumb(id: q.person).frame(width: 64, height: 64).clipShape(Circle())
                VStack(alignment: .leading, spacing: 10) {
                    Text("Is this \(q.card.name)?").font(.headline).lineLimit(2)
                    HStack(spacing: 10) {
                        Button { Haptics.light(); withAnimation(.snappy) { naming.refuse(q) } } label: {
                            Text(String(localized: "Nein")).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                        Button { Haptics.success(); withAnimation(.snappy) { naming.confirm(q) } } label: {
                            Text("Ja").bold().frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                    }
                }
            }
            .padding(16)
            .background(Color.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .id(q.id)
            .transition(.opacity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("person-question")
        }
    }
}

/// In the People menu: names from the contacts' photos on or off (asks for access to Contacts when first used).
struct ContactNamesToggle: View {
    @State private var naming = ContactNaming.shared
    @State private var access = ContactSearch.access

    var body: some View {
        if access != .denied {
            Toggle(isOn: Binding(get: { access == .allowed && naming.enabled }, set: { turn($0) })) {
                Label("Names from Contacts", systemImage: "person.crop.circle.badge.checkmark")
            }
        }
    }

    private func turn(_ on: Bool) {
        guard on, access == .unknown else { naming.enabled = on; return }
        Task {
            access = await ContactSearch.requestAccess()
            naming.enabled = access == .allowed
        }
    }
}

/// In a person's menu while the name came from a contact's photo: keep it or take it back.
struct AutomaticNameButtons: View {
    let person: String
    let name: String
    let undone: () -> Void
    @State private var naming = ContactNaming.shared

    var body: some View {
        if naming.automatic(person) != nil {
            Section("Named from Contacts") {
                Button("Yes, This Is \(name)", systemImage: "checkmark") {
                    Haptics.success(); ContactNaming.confirmName(person)
                }
                Button("This Is Not \(name)", systemImage: "xmark") {
                    Haptics.light(); naming.undoName(person); undone()
                }
            }
        }
    }
}
