import SwiftUI

/// "Albums ›" as in Photos: Personal, Shared and Activity under one switch, as a list or as covers.
struct AlbumsPage: View {
    enum Tab: String, CaseIterable { case personal = "Personal", shared = "Shared", activity = "Activity" }
    /// What the list shows ("Filter" in the menu)
    enum Kind: String, CaseIterable { case all = "All", albums = "Albums", folders = "Folders", smart = "Smart Albums" }

    let model: CollectionsModel
    @State var tab: Tab
    @Environment(AppModel.self) private var app
    @AppStorage("albumSort") private var sortRaw = AlbumSort.modified.rawValue
    @AppStorage("albums.list") private var asList = true
    @State private var kind = Kind.all
    @State private var newAlbum = false
    @State private var newShared = false
    @State private var naming: (id: String?, name: String)?
    @State private var folders = AlbumFolders.shared
    @State private var smart = SmartAlbums.shared
    @State private var editingSmart: SmartAlbum?

    init(model: CollectionsModel, tab: Tab) {
        self.model = model
        _tab = State(initialValue: tab)
    }

    private var sort: AlbumSort { AlbumSort(rawValue: sortRaw) ?? .modified }

    var body: some View {
        ScrollView {
            Group {
                switch tab {
                case .personal: AlbumTiles(asList: asList) { personal }
                case .shared: AlbumTiles(asList: asList) { shared }
                case .activity: SharedActivityList(albums: model.sharedAlbums)
                }
            }
            .padding(.bottom, 90)
        }
        .safeAreaBar(edge: .top) {
            GlassSegments(items: Tab.allCases, selection: $tab) { $0.rawValue }
                .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 6)
        }
        .background(Color.appBackground)
        .overlay {
            if tab == .shared, model.sharedAlbums.isEmpty {
                ContentUnavailableView(String(localized: "No Shared Albums"), systemImage: "person.2.crop.square.stack",
                                       description: Text(String(localized: "Albums shared with you through Drime or iCloud appear here.")))
            } else if tab == .personal, model.loaded, model.albums.isEmpty, folders.folders.isEmpty, smart.albums.isEmpty, FolderStore.shared.paths.isEmpty {
                ContentUnavailableView("No Albums", systemImage: "rectangle.stack")
            }
        }
        .navigationTitle(String(localized: "Alben"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                addMenu
                if tab != .activity { viewMenu }
            }
        }
        .onAppear { folders.use(app.userID); smart.use(app.userID) }
        .task { await model.reloadAlbums(); await SharedAlbums.shared.refresh() }
        .refreshable { await SharedAlbums.shared.refresh(force: true); await model.reloadAlbums() }
        .onReceive(NotificationCenter.default.publisher(for: .albumsChanged)) { _ in Task { await model.reloadAlbums() } }
        .sheet(isPresented: $newAlbum) { NewAlbumSheet() }
        .sheet(isPresented: $newShared) { NewSharedAlbumSheet() }
        .sheet(item: $editingSmart) { s in SmartAlbumEditor(album: s) { smart.save($0) } }
        .modifier(FolderNaming(naming: $naming))
    }

    // MARK: Content

    @ViewBuilder private var personal: some View {
        if kind == .all || kind == .folders {
            ForEach(folders.folders) { f in
                let covers = model.albums.filter { f.albums.contains($0.id) }.compactMap(\.albumThumbnailAssetId)
                AlbumTile(route: .albumFolder(f.id), title: f.name, detail: f.albums.count == 1 ? "1 Album" : "\(f.albums.count) Albums",
                          asList: asList) { MosaicPicture(ids: covers, icon: "folder") }
                    .contextMenu {
                        Button("Rename", systemImage: "pencil") { naming = (f.id, f.name) }
                        Button("Delete Folder", systemImage: "trash", role: .destructive) {
                            folders.delete(f.id)
                            app.toast(String(localized: "Ordner gelöscht – die Alben bleiben erhalten"))
                        }
                    }
            }
            // the folders of the Drime drive, as one row
            if !FolderStore.shared.paths.isEmpty {
                let root = FolderStore.shared.root
                AlbumTile(route: .folder(root), title: FolderStore.shared.title(root), detail: "Folders in Drime", asList: asList) { DrimeFolderPicture(path: root) }
            }
        }
        if kind == .all || kind == .smart {
            ForEach(smart.albums) { s in
                AlbumTile(route: .smart(s.id), title: s.name, detail: String(localized: "Intelligentes Album"), asList: asList) {
                    Color.appFill.overlay { Image(systemName: "gearshape").font(.system(size: 30)).foregroundStyle(.secondary) }
                }
                .contextMenu {
                    Button(String(localized: "Regeln bearbeiten"), systemImage: "slider.horizontal.3") { editingSmart = s }
                    Button(String(localized: "Intelligentes Album löschen"), systemImage: "trash", role: .destructive) { smart.delete(s.id) }
                }
            }
        }
        if kind == .all || kind == .albums {
            let filed = kind == .all ? Set(folders.folders.flatMap(\.albums)) : []
            ForEach(sort.apply(model.albums).filter { !filed.contains($0.id) }) { a in
                AlbumTile(album: a, asList: asList).albumContextMenu(a)
            }
        }
    }

    @ViewBuilder private var shared: some View {
        ForEach(sort.apply(model.sharedAlbums)) { a in
            AlbumTile(album: a, asList: asList, owner: true).sharedAlbumContextMenu(a.id)
        }
    }

    // MARK: Menus

    private var addMenu: some View {
        Menu {
            Button("New Album", systemImage: "rectangle.stack.badge.plus") { newAlbum = true }
            Button("New Folder", systemImage: "folder.badge.plus") { naming = (nil, "") }
            Button("New Smart Album", systemImage: "gearshape") { editingSmart = SmartAlbum() }
            if DrimeAPI.shared.isConnected {
                Section { Button("New Shared Album", systemImage: "person.2.badge.plus") { newShared = true } }
            }
        } label: { Image(systemName: "plus") }
            .accessibilityLabel("Add")
            .accessibilityIdentifier("albums.add")
    }

    /// Photos' menu: Album Cover / List View | the order | Filter
    private var viewMenu: some View {
        Menu {
            ControlGroup {
                Toggle("Album Cover", systemImage: "photo", isOn: Binding(get: { !asList }, set: { _ in asList = false }))
                Toggle("List View", systemImage: "list.bullet", isOn: Binding(get: { asList }, set: { _ in asList = true }))
            }
            .controlGroupStyle(.menu)
            Section {
                Picker("Sort", selection: $sortRaw) {
                    ForEach(AlbumSort.offered) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.inline).labelsHidden()
            }
            if tab == .personal {
                Picker("Filter", selection: $kind) {
                    ForEach(Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.menu)
            }
        } label: { Image(systemName: "ellipsis") }
            .accessibilityLabel(String(localized: "More"))
            .accessibilityIdentifier("albums.more")
    }
}

/// The albums of one folder, drawn like the page above.
struct AlbumFolderPage: View {
    let model: CollectionsModel
    let folderID: String
    @AppStorage("albumSort") private var sortRaw = AlbumSort.modified.rawValue
    @AppStorage("albums.list") private var asList = true
    @State private var folders = AlbumFolders.shared
    @State private var newAlbum = false

    var body: some View {
        let folder = folders.folders.first { $0.id == folderID }
        let list = (AlbumSort(rawValue: sortRaw) ?? .modified).apply(model.albums.filter { folder?.albums.contains($0.id) == true })
        ScrollView {
            AlbumTiles(asList: asList) { ForEach(list) { a in AlbumTile(album: a, asList: asList).albumContextMenu(a) } }
                .padding(.bottom, 90)
        }
        .background(Color.appBackground)
        .overlay {
            if list.isEmpty {
                ContentUnavailableView("Ordner ist leer", systemImage: "folder", description: Text("Alben lange drücken → „In Ordner bewegen“."))
            }
        }
        .navigationTitle(folder?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("New Album", systemImage: "plus") { newAlbum = true }
            }
        }
        .sheet(isPresented: $newAlbum) { NewAlbumSheet { folders.move($0.id, to: folderID) } }
    }
}

/// Name of a folder, new or changed.
private struct FolderNaming: ViewModifier {
    @Binding var naming: (id: String?, name: String)?
    func body(content: Content) -> some View {
        content.alert(naming?.id == nil ? "New Folder" : "Rename Folder", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("Name", text: Binding(get: { naming?.name ?? "" }, set: { naming?.name = $0 }))
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                guard let n = naming else { return }
                let name = n.name.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { return }
                if let id = n.id { AlbumFolders.shared.rename(id, name) } else { _ = AlbumFolders.shared.create(name) }
            }
        }
    }
}

/// The rows of a list, or the covers in two columns
struct AlbumTiles<Content: View>: View {
    let asList: Bool
    @ViewBuilder let content: () -> Content
    var body: some View {
        if asList {
            LazyVStack(spacing: 0, content: content).padding(.horizontal, 16).padding(.top, 6)
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 18, content: content)
                .padding(.horizontal, 16).padding(.top, 10)
        }
    }
}

/// An album in the list: picture 88 with name and count beside it, 116 from row to row; or a cover with both below.
struct AlbumTile<Picture: View>: View {
    let route: CollectionRoute
    let title: String
    let detail: String
    let asList: Bool
    var owner: String?
    @ViewBuilder let picture: () -> Picture

    var body: some View {
        CollectionTile(route: route, place: "list") {
            if asList {
                HStack(spacing: 12) {
                    picture().frame(width: 88, height: 88)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .tilePicture()
                        .overlay(alignment: .bottomTrailing) { if let owner { OwnerBadge(album: owner, size: 28).offset(x: 1, y: 1) } }
                    names
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 14)
                .overlay(alignment: .bottom) { Divider() }
                .contentShape(.rect)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Color.clear.aspectRatio(1, contentMode: .fit).overlay { picture() }
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .tilePicture()
                        .overlay(alignment: .topTrailing) { if let owner { OwnerBadge(album: owner, size: 28).padding(8) } }
                    names
                }
                .contentShape(.rect)
            }
        }
        .accessibilityIdentifier("album.tile")
    }

    private var names: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: asList ? 17 : 15)).foregroundStyle(.primary).lineLimit(asList ? 2 : 1)
            Text(detail).font(.system(size: asList ? 17 : 15)).foregroundStyle(.secondary).lineLimit(1)
        }
        .multilineTextAlignment(.leading)
    }
}

extension AlbumTile where Picture == AlbumPicture {
    init(album a: AlbumDTO, asList: Bool, owner: Bool = false) {
        self.init(route: .album(AlbumRef(id: a.id, name: a.albumName)), title: a.albumName, detail: a.assetCount.formatted(),
                  asList: asList, owner: owner ? a.id : nil) { AlbumPicture(id: a.albumThumbnailAssetId) }
    }
}

struct AlbumPicture: View {
    let id: String?
    var body: some View {
        if let id { AssetThumb(id: id, size: .preview) } else {
            Color.appFill.overlay { Image(systemName: "photo.on.rectangle").font(.system(size: 26)).foregroundStyle(.secondary) }
        }
    }
}

/// Up to four pictures of what is inside
struct MosaicPicture: View {
    let ids: [String]
    let icon: String
    var body: some View {
        Color.appFill.overlay {
            if ids.isEmpty {
                Image(systemName: icon).font(.system(size: 30)).foregroundStyle(.secondary)
            } else {
                Grid(horizontalSpacing: 3, verticalSpacing: 3) {
                    ForEach(0..<2, id: \.self) { r in
                        GridRow {
                            ForEach(0..<2, id: \.self) { c in
                                let i = r * 2 + c
                                Color.appFill2.overlay { if i < ids.count { AssetThumb(id: ids[i]) } }
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                        }
                    }
                }
                .padding(6)
            }
        }
    }
}

private struct DrimeFolderPicture: View {
    let path: String
    @State private var covers: [String] = []
    var body: some View {
        MosaicPicture(ids: covers, icon: "folder").task { covers = await FolderStore.shared.mosaic(path) }
    }
}

/// Whose album it is: the initials in a small circle on the picture, as in Photos. iCloud doesn't tell apps the owner.
struct OwnerBadge: View {
    let album: String
    let size: CGFloat

    static func initials(_ name: String) -> String {
        let words = name.split(separator: "@").first.map(String.init) ?? name
        let parts = words.split { !$0.isLetter && !$0.isNumber }
        return parts.prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
    }

    var body: some View {
        let a = SharedAlbums.shared.album(album)
        let text = a.map { $0.mine ? Self.initials(DrimeAccountStore.account?.email ?? "") : Self.initials($0.owner ?? "") } ?? ""
        Circle().fill(LinearGradient(colors: [Color(white: 0.66), Color(white: 0.5)], startPoint: .top, endPoint: .bottom))
            .overlay {
                if text.isEmpty { Image(systemName: "person.2.fill").font(.system(size: size * 0.38)) }
                else { Text(text).font(.system(size: size * 0.4, weight: .semibold)) }
            }
            .foregroundStyle(.white)
            .overlay { Circle().stroke(.white, lineWidth: 1.5) }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Who added what to the albums shared through Drime, newest first. (iCloud keeps this from other apps.)
private struct SharedActivityList: View {
    let albums: [AlbumDTO]

    struct Event: Identifiable {
        let id: String
        let album: AlbumRef
        let who: String
        let day: Date
        let items: [String]
    }

    @MainActor static func events() -> [Event] {
        let me = DrimeAccountStore.account?.id
        var out: [Event] = []
        for a in SharedAlbums.shared.mine + SharedAlbums.shared.withMe {
            struct Key: Hashable { let who: Int64?; let day: Date }
            let rows = a.rows.filter { $0.file.created != nil }
            for (key, list) in Dictionary(grouping: rows, by: { Key(who: $0.writer, day: Calendar.current.startOfDay(for: $0.file.created!)) }) {
                let who: String
                if let w = key.who, w == me || (key.who == nil && a.mine) { who = "You" }
                else if let p = a.people.first(where: { $0.userID != nil && $0.userID == key.who }) { who = p.name ?? p.email }
                else if key.who == nil, a.mine { who = "You" }
                else { who = a.owner ?? "Someone" }
                let sorted = list.sorted { $0.file.created! > $1.file.created! }
                out.append(Event(id: "\(a.id)/\(key.who ?? 0)/\(key.day.timeIntervalSince1970)", album: AlbumRef(id: a.id, name: a.name), who: who,
                                 day: sorted[0].file.created!, items: sorted.map { SharedAlbums.itemID($0.file.id) }))
            }
        }
        return Array(out.sorted { $0.day > $1.day }.prefix(80))
    }

    var body: some View {
        let list = Self.events()
        if list.isEmpty {
            ContentUnavailableView("No Activity", systemImage: "bubble.left.and.bubble.right",
                                   description: Text("Photos that people add to albums shared through Drime appear here."))
                .padding(.top, 120)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(list) { e in
                    NavigationLink(value: CollectionRoute.album(e.album)) { row(e) }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16).padding(.top, 6)
        }
    }

    private func row(_ e: Event) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                OwnerBadge(album: e.album.id, size: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(e.items.count == 1 ? "\(e.who) added 1 item to “\(e.album.name)”" : "\(e.who) added \(e.items.count) items to “\(e.album.name)”")
                        .font(.system(size: 15, weight: .medium)).lineLimit(2)
                    Text(e.day, format: .relative(presentation: .named)).font(.system(size: 13)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 4) {
                ForEach(e.items.prefix(4), id: \.self) { id in
                    Color.appFill.aspectRatio(1, contentMode: .fit).overlay { AssetThumb(id: id) }
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                if e.items.count < 4 { ForEach(e.items.count..<4, id: \.self) { _ in Color.clear.aspectRatio(1, contentMode: .fit) } }
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) { Divider() }
        .contentShape(.rect)
    }
}
