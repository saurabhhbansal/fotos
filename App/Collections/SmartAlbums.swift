import SwiftUI

/// An album that fills itself: everything all of its rules fit. The names of the fields are saved, never change them.
struct SmartAlbum: Codable, Identifiable, Hashable {
    var id = UUID().uuidString
    var name = ""
    var conditions = [Condition()]

    struct Condition: Codable, Hashable, Identifiable {
        var id = UUID().uuidString
        var field = Field.favorite
        // what the rule compares with; each field looks at its own of these
        var text = ""
        var number = 30
        var date = Date()
        var date2 = Date()
        var flag = true
    }

    enum Field: String, Codable, CaseIterable, Identifiable {
        case favorite, photo, video, live, lastDays, between, person, city, country, make, model, lens, filename, tag
        var id: Self { self }

        /// What has to be given for it
        enum Input { case nothing, yesOrNo, days, range, person, keyword, words }

        private var row: (title: String, input: Input) {
            switch self {
            case .favorite: ("Favorite", .yesOrNo)
            case .photo: ("Media type: Photo", .nothing)
            case .video: ("Media type: Video", .nothing)
            case .live: ("Live Photo", .yesOrNo)
            case .lastDays: ("Taken in the last … days", .days)
            case .between: ("Taken between", .range)
            case .person: ("Person", .person)
            case .city: ("Place (city)", .words)
            case .country: ("Country", .words)
            case .make: ("Camera make", .words)
            case .model: ("Camera model", .words)
            case .lens: ("Lens", .words)
            case .filename: ("Filename contains", .words)
            case .tag: ("Keyword/Category", .keyword)
            }
        }
        var title: String { row.title }
        var input: Input { row.input }
    }

    /// The rules as the search of the library takes them (`LocalServer`). A rule whose field was left empty counts for nothing.
    var filter: [String: Any] {
        var all: [String: Any] = [:]
        func every(_ kind: String, _ value: String) {       // several of a kind: all of them apply
            let before = (all[kind] as? [String: [String]])?["all"] ?? []
            all[kind] = ["all": before + [value]]
        }
        for c in conditions where !c.isBlank {
            switch c.field {
            case .favorite: all["isFavorite"] = ["eq": c.flag]
            case .live: all["isMotion"] = ["eq": c.flag]
            case .photo: all["type"] = ["eq": "IMAGE"]
            case .video: all["type"] = ["eq": "VIDEO"]
            case .lastDays, .between:
                // several of them: what all allow. (All are written alike, so the later of two "from" is the greater text.)
                var span = all["takenAt"] as? [String: String] ?? [:]
                for (end, date) in c.span { span[end] = span[end].map { end == "gte" ? max($0, date) : min($0, date) } ?? date }
                all["takenAt"] = span
            case .person: every("personIds", c.text)
            case .tag: every("tagIds", c.text)
            case .city: all["city"] = ["eq": c.text]
            case .country: all["country"] = ["eq": c.text]
            case .make: all["make"] = ["eq": c.text]
            case .model: all["model"] = ["eq": c.text]
            case .lens: all["lensModel"] = ["eq": c.text]
            case .filename: all["originalFileName"] = ["like": "%" + c.text + "%"]
            }
        }
        return all
    }
}

private extension SmartAlbum.Condition {
    var isBlank: Bool {
        switch field.input {
        case .person, .keyword, .words: text.isEmpty
        case .nothing, .yesOrNo, .days, .range: false
        }
    }
    /// When a photo has to be taken: from … on, and before …
    var span: [String: String] {
        let calendar = Calendar.current
        if field == .lastDays { return ["gte": Date(timeIntervalSinceNow: -86_400 * Double(number)).ISO8601Format()] }
        let last = calendar.startOfDay(for: date2)
        return ["gte": calendar.startOfDay(for: date).ISO8601Format(),
                "lt": (calendar.date(byAdding: .day, value: 1, to: last) ?? last).ISO8601Format()]
    }
}

/// The smart albums of the account in use, kept on this iPhone. What is in them is looked up each time.
@MainActor @Observable
final class SmartAlbums {
    static let shared = SmartAlbums()
    private static let list = "smartAlbums"
    private var account = ""
    private(set) var albums: [SmartAlbum] = []

    func use(_ account: String) {
        guard self.account != account else { return }
        self.account = account
        let saved = AccountLists.data(Self.list, account)
        albums = saved.flatMap { try? JSONDecoder().decode([SmartAlbum].self, from: $0) } ?? []
    }
    subscript(id: String) -> SmartAlbum? { albums.first { $0.id == id } }

    func keep(_ album: SmartAlbum) {
        change { all in
            if let old = all.firstIndex(where: { $0.id == album.id }) { all[old] = album } else { all.append(album) }
        }
    }
    func drop(_ id: String) { change { $0.removeAll { $0.id == id } } }

    private func change(_ edit: (inout [SmartAlbum]) -> Void) {
        edit(&albums)
        if let data = try? JSONEncoder().encode(albums) { UserDefaults.standard.set(data, forKey: "\(Self.list).\(account)") }
    }
}

// MARK: - Editing the rules

struct SmartAlbumEditor: View {
    @State var album: SmartAlbum
    let done: (SmartAlbum) -> Void
    @Environment(\.dismiss) private var dismiss
    /// What can be chosen from
    @State private var people: [PersonDTO] = []
    @State private var keywords: [(id: String, title: String)] = []
    /// How many photos fit right now
    @State private var fits: Int?

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $album.name)
                Section {
                    ForEach($album.conditions) { RuleRow(rule: $0, people: people, keywords: keywords) }
                        .onDelete(perform: remove)
                    Button("Add Condition", systemImage: "plus.circle") { album.conditions.append(SmartAlbum.Condition()) }
                } header: {
                    Text("Match all conditions")
                } footer: {
                    if let fits { Text(fits == 1 ? "1 item matches" : "\(fits) items match") }
                }
            }
            .navigationTitle("Smart Album").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { done(album); dismiss() }.fontWeight(.bold)
                        .disabled(album.name.allSatisfy(\.isWhitespace))
                }
            }
        }
        .task { await loadChoices() }
        .task(id: album.conditions) {
            guard (try? await Task.sleep(for: .seconds(0.4))) != nil else { return }        // not after every letter
            let found = try? await ImmichClient.shared.search(filter: album.filter, size: 1000)
            if !Task.isCancelled { fits = found?.count }
        }
    }

    /// An album without a rule would be the whole library: one is always there.
    private func remove(at rows: IndexSet) {
        album.conditions.remove(atOffsets: rows)
        if album.conditions.isEmpty { album.conditions.append(SmartAlbum.Condition()) }
    }

    private func loadChoices() async {
        if let all = try? await ImmichClient.shared.people() { people = all.filter { !$0.name.isEmpty } }
        if let all = try? await ImmichClient.shared.tags() {
            keywords = all.map { ($0.id, Category.title(ofTag: $0.value)) }.sorted { $0.title < $1.title }
        }
    }
}

private struct RuleRow: View {
    @Binding var rule: SmartAlbum.Condition
    let people: [PersonDTO]
    let keywords: [(id: String, title: String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Condition", selection: $rule.field) {
                ForEach(SmartAlbum.Field.allCases) { Text($0.title).tag($0) }
            }
            input
        }
    }

    @ViewBuilder private var input: some View {
        switch rule.field.input {
        case .nothing: EmptyView()
        case .yesOrNo:
            Picker("Value", selection: $rule.flag) {
                Text("Yes").tag(true)
                Text("No").tag(false)
            }
            .pickerStyle(.segmented)
        case .days:
            // day by day up to a month, then a month at a time
            Stepper("\(rule.number) days", value: $rule.number, in: 1...3650, step: rule.number >= 30 ? 30 : 1)
        case .range:
            DatePicker("From", selection: $rule.date, displayedComponents: .date)
            DatePicker("To", selection: $rule.date2, displayedComponents: .date)
        case .person: choice("Person", people.map { ($0.id, $0.name) })
        case .keyword: choice("Keyword", keywords)
        case .words:
            TextField("Value", text: $rule.text).autocorrectionDisabled().textInputAutocapitalization(.never)
        }
    }

    private func choice(_ title: LocalizedStringKey, _ options: [(id: String, title: String)]) -> some View {
        Picker(title, selection: $rule.text) {
            Text("Choose …").tag("")
            ForEach(options, id: \.id) { Text(verbatim: $0.title).tag($0.id) }
        }
    }
}
