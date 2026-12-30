import SwiftUI

/// People who are in photos together ("Groups" in Photos): suggested by the app, or put together by hand.
struct PeopleGroup: Codable, Hashable, Identifiable {
    let id: String
    /// ids of the people
    var people: [String]
    /// only for groups made by hand
    var name: String?

    static func key(_ people: [String]) -> String { people.sorted().joined(separator: "+") }

    func title(_ all: [PersonDTO]) -> String {
        if let name, !name.isEmpty { return name }
        let names = people.compactMap { p in all.first { $0.id == p }?.name }.filter { !$0.isEmpty }
        return names.isEmpty ? "Group" : names.formatted(.list(type: .and))
    }
}

@MainActor @Observable
final class PeopleGroups {
    static let shared = PeopleGroups()
    private(set) var made: [PeopleGroup]
    private(set) var suggested: [PeopleGroup] = []
    private var removed: Set<String>
    /// the newest photo with all of them
    private var covers: [String: String] = [:]
    @ObservationIgnored private var working = false

    // Apple's people (iOS 27) are others than the ones before
    private static let madeKey = FaceStore.usesApple ? "people.groups.apple" : "people.groups", removedKey = madeKey + ".removed"

    private init() {
        let d = UserDefaults.standard
        made = d.data(forKey: Self.madeKey).flatMap { try? JSONDecoder().decode([PeopleGroup].self, from: $0) } ?? []
        removed = Set(d.stringArray(forKey: Self.removedKey) ?? [])
    }

    var all: [PeopleGroup] {
        let own = Set(made.map { PeopleGroup.key($0.people) })
        return made + suggested.filter { !own.contains($0.id) && !removed.contains($0.id) }
    }

    func create(_ people: [String]) {
        let key = PeopleGroup.key(people)
        guard people.count > 1, !made.contains(where: { PeopleGroup.key($0.people) == key }) else { return }
        made.insert(PeopleGroup(id: UUID().uuidString.lowercased(), people: people), at: 0)
        save()
    }

    func rename(_ g: PeopleGroup, _ name: String) {
        if let i = made.firstIndex(where: { $0.id == g.id }) { made[i].name = name }
        else { made.insert(PeopleGroup(id: UUID().uuidString.lowercased(), people: g.people, name: name), at: 0) }
        save()
    }

    func remove(_ g: PeopleGroup) {
        made.removeAll { $0.id == g.id }
        removed.insert(PeopleGroup.key(g.people))
        save()
    }

    /// Merged people live on in the one they went into.
    func merged(_ others: [String], into target: String) {
        for i in made.indices {
            var seen = Set<String>()
            made[i].people = made[i].people.map { others.contains($0) ? target : $0 }.filter { seen.insert($0).inserted }
        }
        made.removeAll { $0.people.count < 2 }
        save()
    }

    /// Everything about people was deleted.
    func forgetAll() {
        made = []; suggested = []; removed = []; covers = [:]
        for k in [Self.madeKey, Self.removedKey, "people.groups", "people.groups.removed"] { UserDefaults.standard.removeObject(forKey: k) }
    }

    private func save() {
        let d = UserDefaults.standard
        if let data = try? JSONEncoder().encode(made) { d.set(data, forKey: Self.madeKey) }
        d.set(Array(removed), forKey: Self.removedKey)
    }

    /// Named people who are in at least ten photos with nobody else named, the most frequent first. Only photos the
    /// library shows count: a hidden photo must not give anyone away.
    func suggest(_ people: [PersonDTO]) async {
        guard !working else { return }
        working = true
        defer { working = false }
        let known = Set(people.filter { !$0.name.isEmpty && $0.isHidden != true }.map(\.id))
        guard known.count > 1 else { suggested = []; return }
        let visible = VisionIndexer.library()
        let found = await Task.detached(priority: .utility) { () -> [PeopleGroup] in
            var inPhoto: [String: Set<String>] = [:]
            for f in FaceStore.shared.allFaces() {
                if let p = f.person, known.contains(p), visible.contains(f.asset) { inPhoto[f.asset, default: []].insert(p) }
            }
            var count: [Set<String>: Int] = [:]
            for s in inPhoto.values where (2...5).contains(s.count) { count[s, default: 0] += 1 }
            return count.filter { $0.value >= 10 }
                .sorted { ($0.value, PeopleGroup.key(Array($1.key))) > ($1.value, PeopleGroup.key(Array($0.key))) }
                .prefix(8).map { PeopleGroup(id: PeopleGroup.key(Array($0.key)), people: $0.key.sorted()) }
        }.value
        if found != suggested { suggested = found }
    }

    func cover(_ g: PeopleGroup) async -> String? {
        let key = PeopleGroup.key(g.people)
        if let c = covers[key], PhotoIndex.shared.anyItem(c)?.asset.isHidden == false { return c }
        let c = (try? await ImmichClient.shared.search(filter: ["personIds": ["all": g.people]], size: 1))?.first?.id
        if let c { covers[key] = c }
        return c
    }
}

/// The newest photo of a group; without one the people's faces side by side
struct PeopleGroupPicture: View {
    let group: PeopleGroup
    @State private var cover: String?
    @State private var asked = false
    var body: some View {
        Color.appFill2
            .overlay {
                if let cover { AssetThumb(id: cover, size: .preview).id(cover) } else if asked {
                    HStack(spacing: 0) { ForEach(group.people.prefix(3), id: \.self) { PersonThumb(id: $0) } }
                }
            }
            .overlay { LinearGradient(colors: [.clear, .black.opacity(0.35)], startPoint: .center, endPoint: .bottom) }
            .clipped()
            .task(id: group) { cover = await PeopleGroups.shared.cover(group); asked = true }
    }
}

private struct GroupCard: View {
    let group: PeopleGroup
    let people: [PersonDTO]
    let place: String
    @State private var naming = false
    @State private var name = ""
    var body: some View {
        CollectionTile(route: .group(group), place: place) {
            PeopleGroupPicture(group: group)
                .aspectRatio(369 / 278, contentMode: .fit)
                .overlay(alignment: .bottomLeading) { CardLabel(group.title(people)) }
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .tilePicture(radius: 22)
        }
        .contextMenu {
            Button("Rename", systemImage: "pencil") { name = group.name ?? ""; naming = true }
            Button("Remove Group", systemImage: "trash", role: .destructive) { withAnimation(.snappy) { PeopleGroups.shared.remove(group) } }
        }
        .alert("Rename Group", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let n = name.trimmingCharacters(in: .whitespaces)
                if !n.isEmpty { PeopleGroups.shared.rename(group, n) }
            }
        }
        .accessibilityIdentifier("people.group")
    }
}

/// "Groups ›": all of them, one below the other
struct PeopleGroupsScreen: View {
    let people: [PersonDTO]
    @State private var groups = PeopleGroups.shared
    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12)], spacing: 12) {
                ForEach(groups.all) { GroupCard(group: $0, people: people, place: "allGroups") }
            }
            .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 90)
        }
        .background(Color.appBackground)
        .overlay { if groups.all.isEmpty { ContentUnavailableView("No Groups", systemImage: "person.2.crop.square.stack") } }
        .navigationTitle("Groups")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// "People ›" as in Photos: groups on top, below everyone in three columns of upright tiles. "Edit" chooses several
/// to favour, merge, group or hide.
struct PeopleScreen: View {
    enum Order: String, CaseIterable { case automatic = "Automatic", name = "Name" }

    let people: [PersonDTO]
    @Environment(AppModel.self) private var app
    @AppStorage("people.sort") private var order = Order.automatic
    @State private var all: [PersonDTO]?
    @State private var groups = PeopleGroups.shared
    @State private var showHidden = false
    @State private var editing = false
    @State private var chosen: [String] = []
    @State private var confirmMerge = false

    /// Like Photos: favourites first, then those with a name, then the others
    private var list: [PersonDTO] {
        let src = (all ?? people).filter { showHidden || $0.isHidden != true }
        let named = src.filter { $0.isFavorite != true && !$0.name.isEmpty }, favorites = src.filter { $0.isFavorite == true }
        let unnamed = src.filter { $0.isFavorite != true && $0.name.isEmpty }
        guard order == .name else { return favorites + named + unnamed }
        return (favorites + named).filter { !$0.name.isEmpty }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            + src.filter(\.name.isEmpty)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if !groups.all.isEmpty { groupsRow.padding(.bottom, 28) }
                PersonQuestionCard().padding(.horizontal, 16).padding(.bottom, 16)
                if FaceConsent.shared.allowed != true, VisionIndexer.shared.enabled { PeopleOffer().padding(.bottom, 20) }
                HStack {
                    Text("People").font(.system(size: 22, weight: .bold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    sortMenu
                }
                .frame(height: 28).padding(.horizontal, 16)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 105, maximum: 170), spacing: 8)], spacing: 8) {
                    ForEach(list) { p in tile(p) }
                }
                .padding(.horizontal, 16).padding(.top, 23)
            }
            .padding(.top, 14).padding(.bottom, 110)
        }
        .background(Color.appBackground)
        .navigationTitle("People")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if editing {
                ToolbarItem(placement: .topBarTrailing) { Button("Cancel") { edit(false) }.accessibilityIdentifier("people.cancel") }
            } else {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("New Group", systemImage: "plus") { edit(true) }.labelStyle(.iconOnly)
                    Button("Edit") { edit(true) }.accessibilityIdentifier("people.edit")
                }
            }
            if editing { editBar }
        }
        .confirmationDialog("Merge \(chosen.count) People?", isPresented: $confirmMerge, titleVisibility: .visible) {
            Button("Merge") { merge() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("They become one person with all their photos.") }
        .onDisappear { if editing { app.hideTabBar = false } }
        .onAppear { if editing { app.hideTabBar = true } }
        .task { await reload() }
        // new people grouped while the screen is open (faces recognised again, the night's analysis)
        .onReceive(NotificationCenter.default.publisher(for: .peopleChanged)) { _ in Task { await reload() } }
    }

    private func reload() async {
        if let p = try? await ImmichClient.shared.allPeople(withHidden: true) { all = p }
        await groups.suggest(all ?? people)
    }

    private var groupsRow: some View {
        VStack(alignment: .leading, spacing: 21) {
            NavigationLink(value: CollectionRoute.allGroups) {
                HStack(spacing: 7) {
                    Text("Groups").font(.system(size: 22, weight: .bold))
                    Image(systemName: "chevron.right").font(.system(size: 17, weight: .semibold)).foregroundStyle(.secondary)
                }
                .foregroundStyle(.primary).contentShape(.rect)
            }
            .buttonStyle(.plain).frame(height: 28).padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(groups.all) { g in
                        GroupCard(group: g, people: all ?? people, place: "groups")
                            .containerRelativeFrame(.horizontal) { w, _ in min(w, 369) }
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .disabled(editing)
        }
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort", selection: $order) { ForEach(Order.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.inline)
            Section {
                Toggle("Show Hidden", systemImage: "eye", isOn: $showHidden)
                ContactNamesToggle()
            }
        } label: {
            Text("Sort").font(.system(size: 13, weight: .semibold)).foregroundStyle(.blue)
        }
        .buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.small)
        .accessibilityIdentifier("people.sort")
    }

    @ViewBuilder private func tile(_ p: PersonDTO) -> some View {
        if editing {
            let on = chosen.contains(p.id)
            Button {
                Haptics.selection()
                if on { chosen.removeAll { $0 == p.id } } else { chosen.append(p.id) }
            } label: {
                PersonTile(person: p).overlay {
                    if on {
                        RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.black.opacity(0.35))
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if on {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 23)).symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .blue).background(Circle().fill(.white).padding(-1.5)).padding(9)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(on ? .isSelected : [])
            .accessibilityIdentifier("people.choose")
        } else {
            CollectionTile(route: .person(PersonRef(id: p.id, name: p.name)), place: "list") { PersonTile(person: p).tilePicture() }
                .accessibilityIdentifier("people.tile")
        }
    }

    // MARK: Editing

    private func edit(_ on: Bool) {
        withAnimation(.smooth(duration: 0.3)) { editing = on; chosen = [] }
        app.hideTabBar = on
    }

    /// Heart | how many | "…" in the system's own bottom bar
    @ToolbarContentBuilder private var editBar: some ToolbarContent {
        let source = all ?? people
        let allFavorite = !chosen.isEmpty && chosen.allSatisfy { id in source.contains { $0.id == id && $0.isFavorite == true } }
        let allHidden = !chosen.isEmpty && chosen.allSatisfy { id in source.contains { $0.id == id && $0.isHidden == true } }
        ToolbarItem(placement: .bottomBar) {
            Button { change(["isFavorite": !allFavorite]) } label: { Image(systemName: allFavorite ? "heart.fill" : "heart") }
                .disabled(chosen.isEmpty)
                .accessibilityLabel(allFavorite ? "Unfavourite" : "Favourite")
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Text(chosen.isEmpty ? "Select People" : chosen.count == 1 ? "1 Person Selected" : "\(chosen.count) People Selected")
                .font(.system(size: 17, weight: .medium)).fixedSize()
                .accessibilityIdentifier("people.selected")
        }
        .sharedBackgroundVisibility(.hidden)
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Menu {
                Button("Merge", systemImage: "arrow.triangle.merge") { confirmMerge = true }.disabled(chosen.count < 2)
                Button("Create New Group", systemImage: "person.2.crop.square.stack") { groups.create(chosen); edit(false) }
                    .disabled(chosen.count < 2)
                if allHidden {
                    Button("Unhide", systemImage: "eye") { change(["isHidden": false]) }
                } else {
                    Button("Hide", systemImage: "eye.slash") { change(["isHidden": true]) }
                }
            } label: { Image(systemName: "ellipsis") }
                .disabled(chosen.isEmpty)
                .accessibilityLabel("More")
                .accessibilityIdentifier("people.editMore")
        }
    }

    private func change(_ fields: [String: Bool]) {
        let ids = chosen
        edit(false)
        Task {
            for id in ids { try? await ImmichClient.shared.updatePerson(id, fields) }
            await reload()
            NotificationCenter.default.post(name: .peopleChanged, object: nil)
        }
    }

    /// Into the one with a name (the first chosen if several have one)
    private func merge() {
        let named = Set((all ?? people).filter { !$0.name.isEmpty }.map(\.id))
        guard let target = chosen.first(where: named.contains) ?? chosen.first else { return }
        let others = chosen.filter { $0 != target }
        edit(false)
        Task {
            do { try await ImmichClient.shared.mergePeople(into: target, others) } catch { app.toast("Couldn’t merge these people") }
            await reload()
            NotificationCenter.default.post(name: .peopleChanged, object: nil)
        }
    }
}

/// Upright face with the name at the lower left (117.6 × 157 in Photos)
private struct PersonTile: View {
    let person: PersonDTO
    var body: some View {
        Color.clear.aspectRatio(3 / 4, contentMode: .fit)
            .overlay { PersonThumb(id: person.id) }
            .overlay { LinearGradient(colors: [.clear, .black.opacity(0.35)], startPoint: .center, endPoint: .bottom) }
            .overlay(alignment: .bottomLeading) {
                if !person.name.isEmpty {
                    Text(person.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                        .lineLimit(2).multilineTextAlignment(.leading).shadow(color: .black.opacity(0.4), radius: 4).padding(12)
                }
            }
            .overlay(alignment: .topTrailing) {
                if person.isFavorite == true {
                    Image(systemName: "heart.fill").font(.system(size: 14)).foregroundStyle(.white).shadow(radius: 3).padding(10)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(.rect)
            .opacity(person.isHidden == true ? 0.45 : 1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(person.name.isEmpty ? "Unnamed" : person.name)
    }
}
