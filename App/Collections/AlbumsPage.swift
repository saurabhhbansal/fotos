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
    @State private var showHidden = false
    @State private var naming: (id: String?, name: String)?
    @State private var folders = AlbumFolders.shared
    @State private var smart = SmartAlbums.shared
    @State private var editingSmart: SmartAlbum?

    init(model: CollectionsModel, tab: Tab) {
        self.model = model
        _tab = State(initialValue: tab)
    }

    @State private var access = PhotoAccess.shared
    private var noAlbums: Bool { tab == .personal && model.loaded && model.albums.isEmpty && folders.folders.isEmpty && smart.albums.isEmpty }
    private var sort: AlbumSort { AlbumSort(rawValue: sortRaw) ?? .modified }

    var body: some View {
        ScrollView {
            if tab != .activity, !noAlbums {
                PhotoAccessNote(text: "Albums from the Photos app can only be seen with access to all photos.").padding(.horizontal, 20).padding(.top, 8)
            }
            Group {
                switch tab {
                case .personal: AlbumTiles(asList: asList) { personal }
                case .shared:
                    SharedInvitations().padding(.horizontal, 16).padding(.top, 10)
                    AlbumTiles(asList: asList) { shared }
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
            if tab == .shared, model.sharedAlbums.isEmpty, SharedAlbums.shared.invitations.isEmpty {
                ContentUnavailableView(String(localized: "No Shared Albums"), systemImage: "person.2.crop.square.stack",
                                       description: Text(access.missing ? "Albums shared with you through Drime appear here. Those from iCloud can only be seen with access to all photos."
                                                         : "Albums shared with you through Drime or iCloud appear here."))
            } else if noAlbums {
                ContentUnavailableView {
                    Label("No Albums", systemImage: "rectangle.stack")
                } description: {
                    if access.missing { Text("Albums from the Photos app can only be seen with access to all photos.") }
                } actions: {
                    if access.missing { Button("Allow All Photos in Settings") { access.openSettings() } }
                }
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
        .sheet(isPresented: $showHidden) { NavigationStack { HiddenSharedPage() } }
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
            if tab == .shared, !AlbumGuard.shared.isEmpty {
                Section { Button("Blocked and Hidden", systemImage: "hand.raised") { showHidden = true }.accessibilityIdentifier("albums.hidden") }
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

/// Rows with a line between them: none below the last one, where it would stand alone in the middle of the page
struct LinedRows<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        LazyVStack(spacing: 0) {
            Group(subviews: content()) { rows in
                ForEach(rows) { row in
                    row.overlay(alignment: .bottom) { if row.id != rows.last?.id { Divider() } }
                }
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
            LinedRows(content: content).padding(.horizontal, 16).padding(.top, 6)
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
        let text = a.map { $0.mine ? Self.initials(DrimeConnection.shared.account?.email ?? "") : Self.initials($0.owner ?? "") } ?? ""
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
struct SharedActivityList: View {
    let albums: [AlbumDTO]

    struct Event: Identifiable {
        let id: String
        let album: AlbumRef
        let who: String
        /// Drime's number of the account; nil: nobody said
        let user: Int64?
        let day: Date
        let items: [String]
    }

    /// What to call somebody in an album
    @MainActor static func name(of user: Int64?, in a: SharedAlbums.Album, else other: String?) -> String {
        if let user, user == AlbumTalk.me { return "You" }
        if let user, let p = a.people.first(where: { $0.userID == user }) { return p.name ?? p.email }
        if let user, user == a.ownerID, let o = a.owner { return o }
        if user == nil, other == nil, a.mine { return "You" }
        return other ?? (a.mine ? "Someone" : a.owner ?? "Someone")
    }

    /// `only`: of one album
    @MainActor static func events(only: String? = nil) -> [Event] {
        var out: [Event] = []
        for a in SharedAlbums.shared.mine + SharedAlbums.shared.withMe where only == nil || a.id == only {
            struct Key: Hashable { let who: Int64?; let day: Date }
            let rows = a.rows.filter { $0.file.created != nil }
            for (key, list) in Dictionary(grouping: rows, by: { Key(who: $0.writer, day: Calendar.current.startOfDay(for: $0.file.created!)) }) {
                let who = key.who == nil && a.mine ? "You" : name(of: key.who, in: a, else: list.lazy.compactMap(\.writerName).first)
                let sorted = list.sorted { $0.file.created! > $1.file.created! }
                out.append(Event(id: "\(a.id)/\(key.who ?? 0)/\(key.day.timeIntervalSince1970)", album: AlbumRef(id: a.id, name: a.name), who: who, user: key.who,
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
            LinedRows {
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
        .contentShape(.rect)
    }
}

/// The speech bubble of a shared album: who shared what, newest first, each with a collage and a thumb below it.
/// Likes and comments are Drime's own comments (`AlbumTalk`); the page behind the heart lists them.
struct SharedAlbumActivity: View {
    let album: AlbumRef
    @Environment(AppModel.self) private var app
    @State private var commenting: CommentsPlace?

    var body: some View {
        let list = SharedActivityList.events(only: album.id)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 30) {
                ForEach(list) { post($0) }
            }
            .frame(maxWidth: 600)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 90)
        }
        .background(Color.appBackground)
        .overlay {
            if list.isEmpty {
                ContentUnavailableView("No Activity", systemImage: "bubble.left.and.bubble.right",
                                       description: Text("Photos that people add to this album appear here."))
            }
        }
        .navigationTitle(SharedAlbums.shared.album(album.id)?.name ?? album.name)
        .navigationSubtitle("Activity")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { SharedAlbumUpdates(album: album) } label: { UpdatesSymbol() }
                    .accessibilityLabel("Updates").accessibilityIdentifier("activity.updates")
            }
        }
        .sheet(item: $commenting) { CommentsSheet(place: $0) }
        .task { await AlbumTalk.shared.refresh(album.id) }
        .refreshable { await SharedAlbums.shared.refresh(force: true); await AlbumTalk.shared.refresh(album.id, force: true) }
    }

    private func post(_ e: SharedActivityList.Event) -> some View {
        let assets = e.items.compactMap { PhotoIndex.shared.anyItem($0)?.asset }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                let text = OwnerBadge.initials(e.who == "You" ? DrimeConnection.shared.account?.email ?? "" : e.who)
                Circle().fill(LinearGradient(colors: [Color(white: 0.66), Color(white: 0.5)], startPoint: .top, endPoint: .bottom))
                    .overlay { Text(text).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white) }
                    .frame(width: 36, height: 36)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    (Text(e.who).fontWeight(.semibold) + Text(" \(Self.shared(assets, count: e.items.count))"))
                        .font(.system(size: 15)).lineLimit(2)
                    Text(e.day.formatted(date: .abbreviated, time: .shortened)).font(.system(size: 13)).foregroundStyle(.secondary)
                }
            }
            if !assets.isEmpty { SharedCollage(assets: assets) { app.open(assets, at: $0) } }
            PostActions(event: e) { commenting = $0 }
        }
    }

    /// "shared a photo", "shared 3 videos", "shared 22 items"
    static func shared(_ list: [Asset], count n: Int) -> String {
        let all = list.count == n
        if all, list.allSatisfy(\.isVideo) { return n == 1 ? "shared a video" : "shared \(n) videos" }
        if all, list.allSatisfy(\.isImage) { return n == 1 ? "shared a photo" : "shared \(n) photos" }
        return n == 1 ? "shared 1 item" : "shared \(n) items"
    }
}

/// One photo as it is, two side by side, or a large one with two beside it and up to three below; "+ 16" for the rest.
private struct SharedCollage: View {
    let assets: [Asset]
    let open: (Int) -> Void
    private let gap: CGFloat = 3

    var body: some View {
        Group {
            switch assets.count {
            case 1: tile(0).aspectRatio(min(max(assets[0].ratio, 0.75), 1.8), contentMode: .fit)
            case 2: HStack(spacing: gap) { tile(0); tile(1) }.aspectRatio(2, contentMode: .fit)
            case 3: Color.clear.aspectRatio(1.5, contentMode: .fit).overlay { GeometryReader { g in top(g.size.height) } }
            default:
                Color.clear.aspectRatio(1, contentMode: .fit).overlay {
                    GeometryReader { g in
                        let small = (g.size.width - 2 * gap) / 3
                        VStack(spacing: gap) {
                            top(2 * small + gap)
                            HStack(spacing: gap) { ForEach(3..<min(6, assets.count), id: \.self) { tile($0) } }.frame(height: small)
                        }
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func top(_ height: CGFloat) -> some View {
        HStack(spacing: gap) {
            tile(0).frame(width: height)
            VStack(spacing: gap) { tile(1); tile(2) }
        }
        .frame(height: height)
    }

    private func tile(_ i: Int) -> some View {
        Button { open(i) } label: {
            Color.appFill
                .overlay { AssetThumb(id: assets[i].id, size: .preview) }
                .overlay {
                    if i == 5, assets.count > 6 {
                        Color.black.opacity(0.4)
                        Text("+ \(assets.count - 6)").font(.system(size: 24, weight: .semibold)).foregroundStyle(.white)
                    }
                }
                .clipped()
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(assets[i].isVideo ? "Video" : "Photo")
    }
}
