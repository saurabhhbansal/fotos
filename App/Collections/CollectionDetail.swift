import SwiftUI
import MapKit

/// Lädt die Inhalte einer Sammlung und zeigt sie als Raster.
struct CollectionDetail: View {
    let route: CollectionRoute
    let model: CollectionsModel
    @Environment(TimelineStore.self) private var timeline
    @Environment(AppModel.self) private var app
    @State private var loaded: [Asset]?
    /// Person umbenannt: neuer Titel ohne Neuladen
    @State private var renamed: String?
    /// How many it will be, while only the first photos of a person are there
    @State private var total: Int?
    @AppStorage("collections.newestFirst") private var newestFirst = true

    var body: some View {
        switch route {
        case .category(.map): MapScreen(markers: model.markers)
        case .category(.duplicates): DuplicatesScreen()
        case .category(.largeVideos): LargeVideosScreen()
        case .category(.hidden): LockGate(title: Category.hidden.title) { HiddenAlbum() }
        case .category(.trash): LockGate(title: Category.trash.title) { RecentlyDeletedAlbum() }.task { TrashStore.shared.prefetch() }
        case .allMemories: MemoriesScreen()
        case .allMediaTypes: CategoryListScreen(.mediaTypes)
        case .allOthers: CategoryListScreen(.utilities)
        case .allAlbums: AlbumsPage(model: model, tab: .personal)
        case .allSharedAlbums: AlbumsPage(model: model, tab: .shared)
        case .sharedActivity: AlbumsPage(model: model, tab: .activity)
        case .albumFolder(let id): AlbumFolderPage(model: model, folderID: id)
        case .allDays: DaysScreen(model: model)
        case .allTrips: TripsScreen(model: model)
        case .allGroups: PeopleGroupsScreen(people: model.people)
        case .album(let a): AlbumScreen(ref: a)
        case .folder(let p): FolderPage(path: p)
        case .allPeople:
            PeopleScreen(people: model.people)
        default: grid
        }
    }

    /// The photos a page starts from: other ones, and it is loaded again (a photo taken out of Featured Photos)
    private var fixed: [String] {
        switch route {
        case .assets(_, let ids): ids
        case .featured: model.featured.map(\.id)
        default: []
        }
    }

    private var grid: some View {
        AssetGridScreen(title: renamed ?? title, subtitle: subtitle, assets: loaded ?? known ?? [], loading: loaded == nil && known == nil,
                        total: total, symbol: symbol, menu: extraMenu,
                        onRemove: { id in withAnimation(.snappy) { loaded?.removeAll { $0.id == id } } })
            .task(id: fixed) {
                switch route {
                case .person(let p): if loaded == nil { await loadPerson(p.id) }
                case .featured:
                    // on the way back the page stays as it is until the new list is there
                    await FeaturedPage.load(row: model.featured, timeline: timeline) { now in if now != loaded { loaded = now } }
                case .trip, .day: if loaded == nil { loaded = await load() }
                default:
                    // a page of the sidebar stays open behind the others: what came in meanwhile is added on the way back
                    let now = await load()
                    if !Task.isCancelled, now != loaded { loaded = now }
                }
            }
            // deleted or hidden meanwhile (selection bar, viewer): gone here too; favourites and edits follow
            .onChange(of: PhotoIndex.shared.version) { _, _ in
                if let now = loaded { loaded = PhotoIndex.shared.current(now) }
            }
            // more photos of this person were confirmed, or another one joined them
            .onReceive(NotificationCenter.default.publisher(for: .peopleChanged)) { _ in
                if case .person(let p) = route, loaded != nil { Task { await loadPerson(p.id) } }
            }
    }

    private var extraMenu: AnyView? {
        if case .category(let c) = route, c == .recentlyViewed || c == .recentlyShared {
            // wie Apple: Verlauf von „Zuletzt angesehen/geteilt“ löschen
            return AnyView(Menu {
                Button(String(localized: "Verlauf löschen"), systemImage: "clock.badge.xmark", role: .destructive) {
                    RecentStore.clear(c); withAnimation(.snappy) { loaded = [] }
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .accessibilityLabel(String(localized: "More")))
        }
        guard case .person(let p) = route else { return nil }
        return AnyView(PersonMenu(person: p) { renamed = $0.isEmpty ? String(localized: "Unbenannt") : $0 })
    }

    /// What the tile already had: the page grows out of it with its photos in place
    private var known: [Asset]? {
        switch route {
        case .trip(let t): t.assets
        case .day(let d): d.assets
        case .featured: model.featured
        default: nil
        }
    }

    private var symbol: String {
        switch route {
        case .category(let c): c.icon
        case .person: "person.crop.square"
        case .group: "person.2.crop.square.stack"
        case .smart: "gearshape"
        default: "photo.on.rectangle.angled"
        }
    }

    private var subtitle: String {
        if case .trip(let t) = route { return CollectionText.range(t.start, t.end) }
        if case .day(let d) = route { return Fmt.weekdayDay.string(from: d.day) }
        return ""
    }

    private var title: String {
        switch route {
        case .trip(let t): t.title
        case .day(let d): d.title
        case .category(let c): c.title
        case .album(let a): a.name
        case .person(let p): p.name.isEmpty ? String(localized: "Unbenannt") : p.name
        case .assets(let t, _): t
        case .featured: String(localized: "Empfohlene Fotos")
        case .folderPhotos(let p): LibraryFolders.name(p)
        case .smart(let id): SmartAlbums.shared[id]?.name ?? ""
        case .group(let g): g.title(model.people)
        default: ""
        }
    }

    private func loadPerson(_ id: String) async {
        let api = ImmichClient.shared
        let counting = Task { let n = await api.personCount(id); if !Task.isCancelled { total = n } }
        let all = try? await api.matches(["personIds": ["any": [id]]], newestFirst: newestFirst) { if loaded == nil { loaded = $0 } }
        if all != loaded { loaded = all ?? loaded ?? [] }
        counting.cancel()
        total = nil         // from here on the photos themselves are counted: one may be taken out
    }

    private func load() async -> [Asset] {
        let c = ImmichClient.shared
        let all = timeline.allLoaded
        switch route {
        case .category(let cat): return await CategoryLoader.load(cat, timeline: timeline)
        case .group(let g):
            return ((try? await c.search(filter: ["personIds": ["all": g.people]], size: 200_000, order: "asc")) ?? []).map(\.asset)
        case .album(let a):
            return ((try? await c.search(filter: ["albumIds": ["any": [a.id]]], size: 200_000, order: "asc")) ?? []).map(\.asset)
        case .person(let p):
            return ((try? await c.search(filter: ["personIds": ["any": [p.id]]], size: 200_000, order: "asc")) ?? []).map(\.asset)
        case .assets(_, let ids):
            let set = Set(ids); return all.filter { set.contains($0.id) }
        case .folderPhotos(let p): return await LibraryFolders.shared.photos(in: p)
        case .trip(let t): return t.assets
        case .day(let d): return d.assets
        case .smart(let id):
            let rules = SmartAlbums.shared[id]?.filter
            guard let rules, let found = try? await c.search(filter: rules, size: 2000) else { return [] }
            return found.map(\.asset)
        default: return []
        }
    }
}

extension CollectionsModel {
    /// The people row again, after People was grouped anew (`peopleChanged`): named first, like `load()`.
    func reloadPeople() async {
        guard let p = try? await ImmichClient.shared.people() else { return }
        people = p.filter { !$0.name.isEmpty } + p.filter { $0.name.isEmpty }
    }
}

/// „…“ einer Person wie in Fotos: benennen, Favorit, zusammenführen, ausblenden.
struct PersonMenu: View {
    let person: PersonRef
    let renamed: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @State private var askName = false
    @State private var merging = false
    @State private var reviewing = false
    @State private var askBirthday = false
    @State private var birthday: Date?
    @State private var birthdayDraft = Date()
    @State private var favorite = false
    @State private var hidden = false
    /// a contact is linked
    @State private var linked = false
    @State private var contactPhoto = false
    @State private var notFeatured = false

    var body: some View {
        Menu {
            Section {
                AutomaticNameButtons(person: person.id, name: person.name) { linked = false; contactPhoto = false; renamed("") }
                Button(person.name.isEmpty ? String(localized: "Name hinzufügen") : String(localized: "Umbenennen"), systemImage: "pencil") { askName = true }
            }
            Section {
                Button(String(localized: "Mit Person zusammenführen …"), systemImage: "person.2.badge.plus") { merging = true }
                Button(String(localized: "Weitere Fotos prüfen"), systemImage: "person.crop.circle.badge.questionmark") { reviewing = true }
            }
            Section {
                Button(favorite ? String(localized: "Kein Favorit") : String(localized: "Als Favorit"), systemImage: favorite ? "heart.slash" : "heart") {
                    favorite.toggle()
                    let on = favorite
                    Task { try? await ImmichClient.shared.updatePerson(person.id, ["isFavorite": on]) }
                }
                Button(birthday == nil ? String(localized: "Geburtstag hinzufügen") : String(localized: "Geburtstag ändern"), systemImage: "gift") {
                    birthdayDraft = birthday ?? Calendar.current.date(byAdding: .year, value: -30, to: Date())!; askBirthday = true
                }
                if linked {
                    // the person's picture: the linked contact's photo or their face (needs access to Contacts)
                    if ContactSearch.access == .allowed {
                        Button(contactPhoto ? String(localized: "Use Face as Picture") : String(localized: "Use Contact Photo"),
                               systemImage: contactPhoto ? "face.smiling" : "person.crop.square") {
                            contactPhoto.toggle()
                            ContactLinks.setUsesPhoto(contactPhoto, for: person.id)
                            PersonThumbs.forget(person.id); ImageCache.shared.bumpPerson(person.id)
                        }
                    }
                    Button("Unlink Contact", systemImage: "person.crop.circle.badge.xmark") {
                        let hadPhoto = contactPhoto
                        ContactLinks.set(nil, for: person.id); linked = false; contactPhoto = false
                        if hadPhoto { PersonThumbs.forget(person.id); ImageCache.shared.bumpPerson(person.id) }
                        app.toast("Contact unlinked")
                    }
                } else {
                    Button("Link Contact", systemImage: "person.crop.circle.badge.plus") { ContactPicker.show { link($0, name: $0.name) } }
                }
            }
            Section {
                Button(notFeatured ? "Feature This Person Again" : "Don't Feature This Person", systemImage: notFeatured ? "star" : "star.slash") {
                    notFeatured.toggle()
                    NotFeatured.set(person.id, notFeatured, app: app)
                }
                Button(hidden ? String(localized: "Wieder anzeigen") : String(localized: "Aus „Personen“ ausblenden"), systemImage: hidden ? "eye" : "eye.slash") {
                    hidden.toggle()
                    let on = hidden
                    Task { try? await ImmichClient.shared.updatePerson(person.id, ["isHidden": on]) }
                    app.toast(on ? String(localized: "Ausgeblendet") : String(localized: "Wird wieder angezeigt"))
                    if on { dismiss() }
                }
            }
        } label: {
            Image(systemName: "ellipsis")   // in the system bar, which draws the glass
        }
        .accessibilityLabel(String(localized: "More"))
        .sheet(isPresented: $askName) {
            // typing offers matching contacts; choosing one names the person and links the contact
            PersonNamePrompt(title: person.name.isEmpty ? String(localized: "Name hinzufügen") : String(localized: "Umbenennen"),
                             text: person.name) { n, contact in
                if let contact {
                    link(contact, name: n)
                } else {
                    Task { try? await ImmichClient.shared.updatePerson(person.id, ["name": n]) }
                    renamed(n)
                }
            }
        }
        .sheet(isPresented: $merging) { MergePeopleSheet(target: person) { dismiss() } }
        .sheet(isPresented: $reviewing) { FaceReviewSheet(person: person) }
        .sheet(isPresented: $askBirthday) {
            NavigationStack {
                DatePicker(String(localized: "Geburtstag"), selection: $birthdayDraft, in: ...Date(), displayedComponents: .date)
                    .datePickerStyle(.wheel).labelsHidden().padding()
                    .navigationTitle(String(localized: "Geburtstag")).navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) { Button(String(localized: "Abbrechen")) { askBirthday = false } }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button(String(localized: "Sichern")) {
                                let d = DateParsing.dayText(here: birthdayDraft); birthday = birthdayDraft; askBirthday = false
                                Task { try? await ImmichClient.shared.updatePerson(person.id, ["birthDate": d]) }
                                app.toast(String(localized: "Geburtstag gesichert – erscheint in Rückblicken"))
                            }.bold()
                        }
                    }
            }
            .presentationDetents([.medium])
        }
        .task {
            notFeatured = NotFeatured.contains(person.id)
            linked = ContactLinks.contact(for: person.id) != nil
            contactPhoto = linked && ContactLinks.usesPhoto(person.id)
            if let all = try? await ImmichClient.shared.allPeople(withHidden: true), let me = all.first(where: { $0.id == person.id }) {
                favorite = me.isFavorite == true; hidden = me.isHidden == true
                birthday = me.birthDate.flatMap(DateParsing.here)
            }
        }
    }
}

extension PersonMenu {
    /// The person is this contact from now on: with the name chosen, and the contact's birthday if it has a full one.
    fileprivate func link(_ contact: ContactMatch, name: String) {
        ContactLinks.set(contact.id, for: person.id)
        linked = true
        var news: [String: String] = [:]
        if !name.isEmpty { news["name"] = name; renamed(name) }
        if let day = contact.birthDate { news["birthDate"] = day; birthday = contact.birthday.flatMap { Calendar.current.date(from: $0) } }
        let id = person.id, fields = news
        if !fields.isEmpty { Task { try? await ImmichClient.shared.updatePerson(id, fields) } }
        app.toast("Linked to contact")
    }
}

/// "Review More Photos": groups and single faces that look like this person. What is tapped joins them, and so do later
/// photos of the same group.
struct FaceReviewSheet: View {
    let person: PersonRef
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @State private var matches: [PeopleSuggestions.Match]?
    @State private var chosen: Set<String> = []
    @State private var no: Set<String> = []
    @State private var indexer = VisionIndexer.shared
    @AppStorage("faces.rejected") private var rejectedRaw = ""

    private var name: String { person.name.isEmpty ? "this person" : person.name }
    private var shown: [PeopleSuggestions.Match] { (matches ?? []).filter { !no.contains($0.id) } }

    var body: some View {
        NavigationStack {
            ScrollView {
                // as wide as the page also without content: what lies over it would have no room otherwise
                Color.clear.frame(maxWidth: .infinity).frame(height: 0)
                if !shown.isEmpty {
                    VStack(spacing: 10) {
                        PersonThumb(id: person.id).frame(width: 84, height: 84).clipShape(Circle())
                        Text("Tap everyone who is \(name)").font(.headline).multilineTextAlignment(.center)
                    }
                    .padding(.vertical, 12)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 12)], spacing: 14) {
                        ForEach(shown) { m in tile(m) }
                    }
                    .padding(.horizontal, 16)
                    if indexer.looking { ProgressView().padding(24) }
                }
            }
            .overlay {
                if shown.isEmpty {
                    if matches == nil || indexer.looking { LoadingIndicator(label: "Looking for similar faces…") } else {
                        ContentUnavailableView("Nothing to Review", systemImage: "person.crop.circle.badge.checkmark",
                                               description: Text("Similar faces in new photos show up here."))
                    }
                }
            }
            .navigationTitle("Review More Photos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add", systemImage: "checkmark") { add() }.disabled(chosen.isEmpty).accessibilityIdentifier("review.add")
                }
                if !shown.isEmpty, chosen.isEmpty {
                    ToolbarItem(placement: .bottomBar) { Button("None of These") { decline(shown) } }
                }
            }
        }
        .task {
            await load()
            // iOS 27: whoever this app has not looked at yet, this person first; suggestions come in meanwhile
            guard FaceStore.usesApple else { return }
            let work = Task { await indexer.lookAtPeople(first: person.id) }
            repeat { try? await Task.sleep(for: .seconds(2)); await load() } while indexer.looking && !Task.isCancelled
            work.cancel()
        }
    }

    private func tile(_ m: PeopleSuggestions.Match) -> some View {
        let on = chosen.contains(m.id)
        return Button { if on { chosen.remove(m.id) } else { chosen.insert(m.id) } } label: {
            VStack(spacing: 5) {
                FaceCut(face: m.face).aspectRatio(1, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.system(size: 24))
                            .symbolRenderingMode(.palette).foregroundStyle(.white, on ? .blue : .clear).shadow(radius: 2).padding(7)
                    }
                if m.photos > 1 { Text("\(m.photos.formatted()) photos").font(.caption).foregroundStyle(.secondary) }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(m.photos > 1 ? "\(m.photos) photos" : "Photo").accessibilityAddTraits(on ? .isSelected : [])
        .contextMenu { Button("Not \(person.name.isEmpty ? "This Person" : person.name)", systemImage: "person.crop.circle.badge.xmark") { decline([m]) } }
    }

    private func load() async {
        let id = person.id, library = LocalServer.shared.visibleIDs, rejected = Set(rejectedRaw.split(separator: ",").map(String.init))
        var new = await Task.detached(priority: .userInitiated) { PeopleSuggestions.review(id, library: library) }.value.filter { !rejected.contains($0.id) }
        #if DEBUG
        // tests: every other face, the few sample pictures hold nobody twice
        if ProcessInfo.processInfo.environment["HR_TEST_FACES"] == "1" {
            new = FaceStore.shared.allFaces().filter { $0.person != id && !rejected.contains($0.id) }.map { .init(face: $0, person: nil, photos: 1, score: 0.5) }
        }
        #endif
        guard !Task.isCancelled else { return }
        // what is on screen keeps its place
        let known = Set((matches ?? []).map(\.id))
        matches = (matches ?? []) + new.filter { !known.contains($0.id) }
    }

    private func decline(_ list: [PeopleSuggestions.Match]) {
        let id = person.id
        no.formUnion(list.map(\.id)); chosen.subtract(list.map(\.id))
        let others = list.compactMap(\.person)
        if !others.isEmpty { FaceStore.shared.updatePerson(id) { $0.notPeople = Array(Set(($0.notPeople ?? []) + others)).sorted() } }
        for m in list where m.person == nil {
            rejectedRaw = (rejectedRaw.isEmpty ? "" : rejectedRaw + ",") + m.face.id
            FaceStore.shared.refuse(m.face.id, person: id)
        }
    }

    private func add() {
        let picked = shown.filter { chosen.contains($0.id) }, id = person.id, count = picked.map(\.photos).reduce(0, +)
        Task {
            let groups = picked.compactMap(\.person)
            if !groups.isEmpty { try? await ImmichClient.shared.mergePeople(into: id, groups) }
            for m in picked where m.person == nil { try? await ImmichClient.shared.assignFace(m.face.id, to: id) }
            NotificationCenter.default.post(name: .peopleChanged, object: nil)
        }
        app.toast(count == 1 ? "1 photo added" : "\(count.formatted()) photos added")
        dismiss()
    }
}

/// One face, cut from its photo
private struct FaceCut: View {
    let face: FaceRecord
    @State private var image: UIImage?
    var body: some View {
        Color.raised.overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .task(id: face.id) { image = await PersonThumbs.cut(face) }
    }
}

/// Andere Personen auswählen, die dieselbe sind – sie gehen in `target` auf (Immich: zusammenführen).
struct MergePeopleSheet: View {
    let target: PersonRef
    let done: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @State private var people: [PersonDTO] = []
    @State private var chosen: Set<String> = []
    @State private var confirm = false

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 18) {
                    ForEach(people.filter { $0.id != target.id }) { p in
                        Button { if chosen.contains(p.id) { chosen.remove(p.id) } else { chosen.insert(p.id) } } label: {
                            VStack(spacing: 6) {
                                PersonThumb(id: p.id).aspectRatio(1, contentMode: .fit).clipShape(Circle())
                                    .overlay(alignment: .bottomTrailing) {
                                        if chosen.contains(p.id) {
                                            Image(systemName: "checkmark.circle.fill").font(.system(size: 24))
                                                .symbolRenderingMode(.palette).foregroundStyle(.white, .blue)
                                        }
                                    }
                                Text(p.name.isEmpty ? String(localized: "Unbenannt") : p.name).font(.system(size: 13)).lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(20)
            }
            .navigationTitle(String(localized: "Gleiche Person auswählen"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button(String(localized: "Abbrechen")) { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { Button(String(localized: "Zusammenführen")) { confirm = true }.bold().disabled(chosen.isEmpty) }
            }
            .confirmationDialog(chosen.count == 1 ? String(localized: "Diese Person ist „\(target.name.isEmpty ? String(localized: "Unbenannt") : target.name)“?")
                                                  : String(localized: "Diese \(chosen.count) Personen sind „\(target.name.isEmpty ? String(localized: "Unbenannt") : target.name)“?"),
                                isPresented: $confirm, titleVisibility: .visible) {
                Button(String(localized: "Zusammenführen")) {
                    let ids = Array(chosen)
                    Task { try? await ImmichClient.shared.mergePeople(into: target.id, ids) }
                    app.toast(String(localized: "Zusammengeführt"))
                    dismiss(); done()
                }
            } message: { Text(String(localized: "Alle Fotos dieser Personen erscheinen danach unter einem Namen.")) }
        }
        .task {
            let all = (try? await ImmichClient.shared.allPeople(withHidden: false)) ?? []
            people = all
            // the most alike first: usually the one looked for
            let id = target.id, library = LocalServer.shared.visibleIDs
            let alike = await Task.detached(priority: .userInitiated) { () -> [String] in
                PeopleSuggestions.alike(id, library: library)
                    .filter { $0.score >= FaceModel.current.tuning.suggest }.map { $0.person }
            }.value
            let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let first = alike.compactMap { byID[$0] }, ids = Set(first.map(\.id))
            people = first + all.filter { !ids.contains($0.id) }
        }
    }
}

/// Karte wie in Fotos: Fotos als Vorschaubilder, je nach Zoomstufe zusammengefasst;
/// Tippen öffnet das Raster der Fotos an diesem Ort.
struct MapScreen: View {
    let markers: [MapMarkerDTO]
    /// Without what was deleted or hidden since they were loaded
    @State private var shown: [MapMarkerDTO] = []
    @Environment(TimelineStore.self) private var timeline
    @State private var position: MapCameraPosition = .automatic
    @State private var groups: [MapGroup] = []
    @State private var clustering: Task<Void, Never>?
    @State private var region: MKCoordinateRegion?
    @AppStorage("map.kind") private var kind = Kind.explore
    @AppStorage("map.flat") private var flat = false

    /// The maps to choose from; the numbers are saved
    enum Kind: Int, CaseIterable, Identifiable {
        case explore = 0, satellite, hybrid
        var id: Self { self }
        var label: some View {
            switch self {
            case .explore: Label("Explore", systemImage: "map")
            case .satellite: Label("Satellite", systemImage: "globe.europe.africa")
            case .hybrid: Label("Hybrid", systemImage: "globe.europe.africa.fill")
            }
        }
    }
    private var style: MapStyle {
        let height: MapStyle.Elevation = flat ? .flat : .realistic
        return switch kind {
        case .explore: .standard(elevation: height, pointsOfInterest: .excludingAll)
        case .satellite: .imagery(elevation: height)
        case .hybrid: .hybrid(elevation: height, pointsOfInterest: .excludingAll)
        }
    }
    @State private var opened: MapGroup?

    struct MapGroup: Identifiable, Hashable {
        let id: String
        let coord: CLLocationCoordinate2D
        let ids: [String]
        let title: String
        static func == (a: MapGroup, b: MapGroup) -> Bool { a.id == b.id }
        func hash(into h: inout Hasher) { h.combine(id) }
    }

    var body: some View {
        Map(position: $position) {
            ForEach(groups) { g in
                Annotation("", coordinate: g.coord, anchor: .bottom) {
                    Button { opened = g } label: { pin(g) }.buttonStyle(.plain)
                }
            }
        }
        .mapStyle(style)
        .mapControls { MapCompass() }
        .onMapCameraChange(frequency: .onEnd) { ctx in recluster(ctx.region) }
        .ignoresSafeArea()
        .navigationTitle(String(localized: "Karte"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("Map Type", systemImage: kind == .explore ? "map" : "globe.europe.africa") {
                    Picker("Map Type", selection: $kind) { ForEach(Kind.allCases) { $0.label.tag($0) } }
                    Picker("View", selection: $flat) {
                        Text("3D").tag(false)
                        Text("2D").tag(true)
                    }
                }
            }
        }
        .task {
            // with many photos this takes a moment: not on the main thread
            look()
            let start = await Task.detached(priority: .userInitiated) { [shown] in Self.start(of: shown) }.value
            position = .region(start)
            recluster(start)
        }
        .onChange(of: markers) { look() }
        .onChange(of: PhotoIndex.shared.version) { look() }
        .navigationDestination(item: $opened) { g in
            AssetGridScreen(title: g.title, assets: assets(for: g.ids))
        }
    }

    private func pin(_ g: MapGroup) -> some View {
        AssetThumb(id: g.ids[0])
            .frame(width: 58, height: 58)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white, lineWidth: 2.5))
            .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
            .overlay(alignment: .topTrailing) {
                if g.ids.count > 1 {
                    Text("\(g.ids.count)").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 7).frame(minWidth: 22, minHeight: 22)
                        .background(Capsule().fill(.blue)).offset(x: 9, y: -9)
                }
            }
    }

    /// Where the map opens: around the place with the most photos, or the whole world when no photo has one.
    nonisolated static func start(of markers: [MapMarkerDTO]) -> MKCoordinateRegion {
        struct Square: Hashable { let lat: Int, lon: Int }          // one degree wide and high
        struct Sum { var n = 0.0, lat = 0.0, lon = 0.0 }
        var squares: [Square: Sum] = [:]
        for m in markers {
            let at = Square(lat: Int(m.lat.rounded(.down)), lon: Int(m.lon.rounded(.down)))
            squares[at, default: Sum()].n += 1
            squares[at]!.lat += m.lat; squares[at]!.lon += m.lon
        }
        func region(_ lat: Double, _ lon: Double, _ size: Double) -> MKCoordinateRegion {
            MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: lat, longitude: lon), span: MKCoordinateSpan(latitudeDelta: size, longitudeDelta: size))
        }
        guard let most = squares.values.max(by: { $0.n < $1.n }) else { return region(20, 0, 120) }
        return region(most.lat / most.n, most.lon / most.n, 6)
    }

    /// Every pin is a picture of its own: more of them, and the map stutters
    private nonisolated static let mostPins = 120

    /// Im Hintergrund neu zusammenfassen, sobald die Karte steht; ältere Rechnungen verwerfen.
    private func recluster(_ r: MKCoordinateRegion) {
        region = r
        clustering?.cancel()
        let shown = shown
        clustering = Task {
            let g = await Task.detached(priority: .userInitiated) { Self.cluster(shown, r) }.value
            guard !Task.isCancelled else { return }
            groups = g
        }
    }

    /// Zusammenfassen auf ein Raster, das mit der Zoomstufe mitwächst (~6 Felder über die Bildhöhe). Nur der sichtbare
    /// Bereich mit etwas Rand, Zahlen statt Text als Zellschlüssel, Überlappende (≈ 1/8 der Höhe) nur mit Nachbarzellen
    /// verschmelzen: 85 000 Orte in < 10 ms statt Sekunden auf dem Hauptthread (Anstoß: Fork vands2013).
    nonisolated static func cluster(_ markers: [MapMarkerDTO], _ r: MKCoordinateRegion) -> [MapGroup] {
        let span = max(r.span.latitudeDelta, 0.002)
        let cellSize = span / 6, near = span / 8
        let all = span >= 30 || r.span.longitudeDelta >= 90          // Weltansicht: nichts wegfiltern
        let latHalf = span * 0.75, lonHalf = max(r.span.longitudeDelta, span) * 0.75   // more than is seen: dragging the map a little shows no gaps
        func key(_ y: Int, _ x: Int) -> Int64 { Int64(y) << 32 | Int64(UInt32(truncatingIfNeeded: x)) }
        struct Cell { var idx: [Int] = []; var lat = 0.0; var lon = 0.0 }
        var cells: [Int64: Cell] = [:]
        for (i, m) in markers.enumerated() {
            if !all {
                var dl = m.lon - r.center.longitude
                if dl > 180 { dl -= 360 } else if dl < -180 { dl += 360 }
                guard abs(m.lat - r.center.latitude) <= latHalf, abs(dl) <= lonHalf else { continue }
            }
            let k = key(Int(floor(m.lat / cellSize)), Int(floor(m.lon / cellSize)))
            cells[k, default: Cell()].idx.append(i)
            cells[k]!.lat += m.lat; cells[k]!.lon += m.lon
        }
        let keys = Array(cells.keys)
        var pos: [Int64: Int] = [:]
        for (n, k) in keys.enumerated() { pos[k] = n }
        var parent = Array(keys.indices)
        func find(_ x: Int) -> Int { var x = x; while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }; return x }
        func center(_ c: Cell) -> (Double, Double) { (c.lat / Double(c.idx.count), c.lon / Double(c.idx.count)) }
        for (n, k) in keys.enumerated() {
            let a = center(cells[k]!)
            let y = Int(Int32(truncatingIfNeeded: k >> 32)), x = Int(Int32(truncatingIfNeeded: k))
            for dy in -1...1 { for dx in -1...1 where dy != 0 || dx != 0 {
                let nk = key(y + dy, x + dx)
                guard let m = pos[nk], let c = cells[nk] else { continue }
                let b = center(c)
                if abs(a.0 - b.0) < near && abs(a.1 - b.1) < near { parent[find(n)] = find(m) }
            } }
        }
        var merged: [Int: [Int]] = [:]
        for (n, k) in keys.enumerated() { merged[find(n), default: []] += cells[k]!.idx }
        return merged.values.sorted { $0.count > $1.count }.prefix(mostPins).map { idx in
            var lat = 0.0, lon = 0.0, first = markers[idx[0]].id
            var places: [String: Int] = [:]
            for i in idx {
                let m = markers[i]
                lat += m.lat; lon += m.lon
                if m.id < first { first = m.id }
                if let c = m.city { places[c, default: 0] += 1 }
            }
            return MapGroup(id: "\(first)@\(cellSize)",
                            coord: CLLocationCoordinate2D(latitude: lat / Double(idx.count), longitude: lon / Double(idx.count)),
                            ids: idx.map { markers[$0].id },
                            title: places.max { $0.value < $1.value }?.key ?? String(localized: "Fotos"))
        }
    }

    private func look() {
        let now = markers.filter { PhotoIndex.shared.shows($0.id) }
        guard now != shown else { return }
        shown = now
        // (no pin shows a hidden photo for as long as the new ones are made)
        let ids = Set(now.map(\.id))
        groups.removeAll { !ids.contains($0.ids[0]) }
        if let region { recluster(region) }
    }

    private func assets(for ids: [String]) -> [Asset] {
        timeline.assets(ids)
    }
}

