import SwiftUI

extension Notification.Name {
    /// Nach jeder Album-Änderung (anlegen, umbenennen, löschen, Fotos rein/raus) – Sammlungen laden neu.
    static let albumsChanged = Notification.Name("albumsChanged")
}

/// Albumnamen für angepinnte Alben (PinItem kennt nur die ID).
enum AlbumNames {
    nonisolated(unsafe) static var byID: [String: String] = [:]
    /// key photos, so that an album's page opens with its picture
    nonisolated(unsafe) static var covers: [String: String] = [:]
    static func update(_ albums: [AlbumDTO]) {
        byID = Dictionary(albums.map { ($0.id, $0.albumName) }, uniquingKeysWith: { x, _ in x })
        remember(albums)
    }
    static func remember(_ albums: [AlbumDTO]) {
        for a in albums { covers[a.id] = a.albumThumbnailAssetId }
    }
}

/// Sortierung der Albenliste („…“ in „Alben“), wie in Fotos.
enum AlbumSort: String, CaseIterable, Identifiable {
    case modified, name, newest, oldest
    var id: String { rawValue }
    var title: String {
        switch self {
        case .modified: String(localized: "Zuletzt geändert"); case .name: String(localized: "Name")
        case .newest: String(localized: "Neueste zuerst"); case .oldest: String(localized: "Älteste zuerst")
        }
    }
    func apply(_ l: [AlbumDTO]) -> [AlbumDTO] {
        switch self {
        case .modified: l.sorted { ($0.updatedAt ?? "") > ($1.updatedAt ?? "") }
        case .name: l.sorted { $0.albumName.localizedStandardCompare($1.albumName) == .orderedAscending }
        case .newest: l.sorted { ($0.endDate ?? "") > ($1.endDate ?? "") }
        case .oldest: l.sorted { ($0.endDate ?? "") < ($1.endDate ?? "") }
        }
    }
}

@MainActor
enum AlbumActions {
    static func changed() { NotificationCenter.default.post(name: .albumsChanged, object: nil) }

    static func rename(_ id: String, _ name: String) async {
        try? await ImmichClient.shared.updateAlbum(id, ["albumName": name]); changed()
    }
    static func delete(_ id: String) async {
        guard (try? await ImmichClient.shared.deleteAlbum(id)) != nil else { Haptics.error(); changed(); return }
        Haptics.success(); changed()
    }
    static func setCover(_ id: String, _ asset: String) async {
        try? await ImmichClient.shared.updateAlbum(id, ["albumThumbnailAssetId": asset]); changed()
    }
    static func add(_ id: String, _ ids: [String]) async {
        try? await ImmichClient.shared.addToAlbum(id, ids); changed()
    }
    static func remove(_ id: String, _ ids: [String]) async {
        try? await ImmichClient.shared.removeFromAlbum(id, ids); changed()
    }
    /// Asks first how: a link, people, or copies of everything.
    static func share(_ ref: AlbumRef, app: AppModel) async {
        let ids = ((try? await ImmichClient.shared.albumAssets(ref.id)) ?? []).map(\.id)
        guard !ids.isEmpty else { return }
        app.sheet = .shareAlbum(ref, ids)
    }
}

// MARK: - Album-Ansicht

/// Ein Album: the shared collection page (`AssetGridScreen`) plus the album's own menu, order, key photo and contents.
struct AlbumScreen: View {
    let ref: AlbumRef
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var assets: [Asset]?
    @State private var info: AlbumDTO?
    /// erstes Laden eines großen Albums läuft noch (Überschrift zeigt dann die Gesamtzahl)
    @State private var loadingRest = false
    @State private var picker = false
    /// sheets and questions of an album shared through Drime
    @State private var sharing: SharedAlbumStep?
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmDelete = false
    @State private var showMap = false
    @State private var markers: [MapMarkerDTO] = []

    private var name: String { info?.albumName ?? ref.name }
    /// iCloud Shared Album: view only (PhotoKit can't change it) – no adding, removing, renaming or deleting
    private var readOnly: Bool { info?.shared == true || PhotoIndex.shared.sharedAlbum(ref.id) != nil }
    private var ascending: Bool { (info?.order ?? "asc") == "asc" }
    private var sorted: [Asset] { CollectionOrder.sorted(assets ?? [], newestFirst: !ascending) }
    /// The tile this page zooms out of shows the same photo, so it is there from the first frame.
    private var cover: String? { info?.albumThumbnailAssetId ?? AlbumNames.covers[ref.id] }

    private var actions: AlbumGridActions {
        var a = AlbumGridActions(newestFirst: newestFirst, setCover: { setCover($0) })
        if !readOnly {
            a.remove = { remove($0) }
            a.add = { picker = true }
        } else {
            // shared through Drime: what this person may take out or add (an iCloud Shared Album allows neither)
            let id = ref.id
            a.remove = { sharing = .remove($0) }
            a.canRemove = { ids in !ids.isEmpty && SharedAlbums.shared.removable(ids, from: id).count == ids.count }
            if SharedAlbums.shared.canAdd(id) { a.add = { sharing = .add } }
        }
        return a
    }

    /// Each album keeps its own order.
    private var newestFirst: Binding<Bool> {
        Binding(get: { !ascending }, set: { newest in
            info?.order = newest ? "desc" : "asc"
            Task { try? await ImmichClient.shared.updateAlbum(ref.id, ["order": newest ? "desc" : "asc"]); await load() }
        })
    }

    var body: some View {
        AssetGridScreen(title: name, assets: assets ?? [], loading: assets == nil, total: loadingRest ? info?.assetCount : nil,
                        cover: cover,
                        menu: AnyView(Menu { albumMenu } label: { Image(systemName: "ellipsis") }
                            .accessibilityLabel(String(localized: "More")).accessibilityIdentifier("album.more")),
                        onRemove: { id in assets?.removeAll { $0.id == id } }, album: actions)
        .task { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .albumsChanged)) { _ in Task { await load() } }
        .onChange(of: app.selecting) { _, on in if !on { Task { await load() } } }
        .onChange(of: app.viewer == nil) { _, closed in if closed { Task { await load() } } }
        .sheet(isPresented: $picker) {
            PhotoPicker(exclude: Set((assets ?? []).map(\.id))) { ids in
                Task { await AlbumActions.add(ref.id, ids) }
                app.toast(ids.count == 1 ? String(localized: "1 Objekt hinzugefügt") : String(localized: "\(ids.count) Objekte hinzugefügt"))
            }
        }
        .alert(String(localized: "Album umbenennen"), isPresented: $renaming) {
            TextField(String(localized: "Titel"), text: $newName)
            Button(String(localized: "Sichern")) { let n = newName; Task { await AlbumActions.rename(ref.id, n) } }
            Button(String(localized: "Abbrechen"), role: .cancel) {}
        }
        .confirmationDialog(String(localized: "Möchtest du das Album „\(name)“ wirklich löschen?"), isPresented: $confirmDelete, titleVisibility: .visible) {
            Button(String(localized: "Album löschen"), role: .destructive) {
                Task { await AlbumActions.delete(ref.id) }
                app.toast(String(localized: "Album gelöscht")); dismiss()
            }
        } message: { Text(String(localized: "Die Fotos und Videos bleiben in deiner Mediathek.")) }
        .navigationDestination(isPresented: $showMap) { MapScreen(markers: markers) }
        .sharedAlbumSteps(ref.id, step: $sharing) { dismiss() }
    }

    /// Seitenweise wie bei Personen (GitHub #70): große Alben zeigen die ersten Fotos sofort.
    private func load() async {
        Task {
            if let found = (try? await ImmichClient.shared.albums())?.first(where: { $0.id == ref.id }) { info = found }
            else if let found = try? await ImmichClient.shared.album(ref.id) { info = found }   // shared album
        }
        if assets == nil { loadingRest = true }
        defer { loadingRest = false }
        var fresh: [Asset] = [], shown = false
        do {
            try await ImmichClient.shared.searchStream(filter: ["albumIds": ["any": [ref.id]]], order: ascending ? "asc" : "desc") { page in
                fresh += page.map(\.asset)
                // beim ersten Öffnen sofort zeigen; beim Auffrischen erst die fertige Liste tauschen (kein Springen)
                if assets == nil || shown { assets = fresh; shown = true }
            }
            assets = fresh
        } catch { if assets == nil { assets = [] } }
    }

    private func setCover(_ a: Asset) {
        Haptics.light()
        Task { await AlbumActions.setCover(ref.id, a.id) }
        app.toast(String(localized: "Schlüsselfoto festgelegt"))
    }

    private func remove(_ ids: [String]) {
        let gone = Set(ids)
        withAnimation(.snappy) { assets?.removeAll { gone.contains($0.id) } }
        Task { await AlbumActions.remove(ref.id, ids) }
        app.toast(ids.count == 1 ? String(localized: "Aus Album entfernt") : String(localized: "\(ids.count) aus Album entfernt"))
    }

    // MARK: Menüs

    @ViewBuilder private var albumMenu: some View {
        // Photos' menu of an album: Share, Show Map, Slideshow | what changes the album | Delete
        Section {
            Button("Share", systemImage: "square.and.arrow.up") {
                app.sheet = .shareAlbum(AlbumRef(id: ref.id, name: name), sorted.map(\.id))
            }
            .disabled(sorted.isEmpty || loadingRest)
            .accessibilityIdentifier("album.share")
            Button("Show Map", systemImage: "map") {
                Task {
                    markers = (try? await ImmichClient.shared.albumMarkers(ref.id)) ?? []
                    if markers.isEmpty { app.toast(String(localized: "Keine Fotos mit Ort in diesem Album")) } else { showMap = true }
                }
            }
            Button("Slideshow", systemImage: "play.rectangle") { app.sheet = .slideshow(sorted) }.disabled(sorted.isEmpty)
            Button("Play as Memory", systemImage: "play.rectangle.on.rectangle") {
                let picked = MemoryEngine.curate(sorted, max: 60)
                if let key = info?.albumThumbnailAssetId.flatMap({ id in picked.first { $0.id == id } }) ?? MemoryEngine.keyPhoto(picked) {
                    app.memory = Memory(id: "album-\(ref.id)", title: name, subtitle: MemoryEngine.range(picked), assets: picked,
                                        key: key, date: picked.last?.date ?? Date())
                } else { app.toast(String(localized: "Zu wenige Fotos für einen Rückblick")) }
            }
            .disabled(sorted.filter(\.isImage).count < 3)
        }
        Section {
            if readOnly {
                Button("Save All to Library", systemImage: "square.and.arrow.down") {
                    let ids = sorted.map(\.id)
                    Task { await SharedItems.save(ids, app: app) }
                }
                .disabled(sorted.isEmpty)
            } else {
                Button("Add Photos", systemImage: "plus") { picker = true }
                Button("Rename Album", systemImage: "pencil") { newName = name; renaming = true }
            }
        }
        SharedAlbumMenu(id: ref.id, step: $sharing)
        if !readOnly {
            Section { Button("Delete Album", systemImage: "trash", role: .destructive) { confirmDelete = true } }
        }
    }
}

// MARK: - Album-Karten (Sammlungen, Albenliste)

extension View {
    /// Langes Drücken auf ein Album wie in Fotos: Fotos teilen, Fotos hinzufügen, Titel bearbeiten, löschen, anpinnen.
    func albumContextMenu(_ album: AlbumDTO) -> some View { modifier(AlbumContextMenu(album: album)).modifier(AlbumDropTarget(album: album)) }
}

/// Fotos auf ein Album ziehen (REA: PXPhotoKitAssetCollectionDropAssetsActionPerformer): aus dem Raster gezogene
/// Objekte tragen „homeroll-asset:<id>“ (nur innerhalb der App) und landen im Album.
private struct AlbumDropTarget: ViewModifier {
    let album: AlbumDTO
    @Environment(AppModel.self) private var app
    @State private var over = false
    func body(content: Content) -> some View {
        content
            .overlay {
                if over { RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.accentColor, lineWidth: 3) }
            }
            // onDrop statt dropDestination: nimmt auch die NSString-Kennung der UIKit-Rasterzellen an
            .onDrop(of: [.plainText], isTargeted: $over) { providers in
                let name = album.albumName, id = album.id
                Task { @MainActor in
                    var ids: [String] = []
                    for p in providers {
                        let s: String? = await withCheckedContinuation { c in
                            _ = p.loadObject(ofClass: NSString.self) { obj, _ in c.resume(returning: (obj as? NSString) as String?) }
                        }
                        guard let s, s.hasPrefix("homeroll-asset:") else { continue }
                        ids.append(String(s.dropFirst(15)))
                    }
                    guard !ids.isEmpty else { return }
                    await AlbumActions.add(id, ids)
                    app.toast(ids.count == 1 ? String(localized: "Zu „\(name)“ hinzugefügt") : String(localized: "\(ids.count) Objekte zu „\(name)“ hinzugefügt"))
                }
                return true
            }
    }
}

private struct AlbumContextMenu: ViewModifier {
    let album: AlbumDTO
    @Environment(AppModel.self) private var app
    @AppStorage("pinned") private var pinnedRaw = PinItem.defaults
    @State private var picker = false
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmDelete = false

    private var pinned: Bool { PinItem.parse(pinnedRaw).contains(.album(album.id)) }

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Button(String(localized: "Fotos teilen"), systemImage: "square.and.arrow.up") { Task { await AlbumActions.share(AlbumRef(id: album.id, name: album.albumName), app: app) } }
                    .disabled(album.assetCount == 0)
                Button(String(localized: "Fotos hinzufügen"), systemImage: "plus") { picker = true }
                Divider()
                Button(String(localized: "Titel bearbeiten"), systemImage: "pencil") { newName = album.albumName; renaming = true }
                let folders = AlbumFolders.shared
                let current = folders.folder(of: album.id)
                if !folders.folders.isEmpty {
                    Menu {
                        ForEach(folders.folders.filter { $0.id != current?.id }) { f in
                            Button(f.name, systemImage: "folder") { withAnimation(.snappy) { folders.move(album.id, to: f.id) } }
                        }
                    } label: { Label("In Ordner bewegen", systemImage: "folder") }
                }
                if let current {
                    Button("Aus „\(current.name)“ entfernen", systemImage: "folder.badge.minus") {
                        withAnimation(.snappy) { folders.move(album.id, to: nil) }
                    }
                }
                Button(String(localized: "Album löschen"), systemImage: "trash", role: .destructive) { confirmDelete = true }
                Divider()
                Button(pinned ? String(localized: "Nicht mehr anpinnen") : String(localized: "Anpinnen"), systemImage: pinned ? "pin.slash" : "pin") {
                    var l = PinItem.parse(pinnedRaw)
                    if pinned { l.removeAll { $0 == .album(album.id) } } else { l.append(.album(album.id)) }
                    Haptics.light()
                    withAnimation(.snappy) { pinnedRaw = PinItem.join(l) }
                }
            }
            .sheet(isPresented: $picker) {
                PhotoPicker(exclude: []) { ids in
                    Task { await AlbumActions.add(album.id, ids) }
                    app.toast(String(localized: "Zu „\(album.albumName)“ hinzugefügt"))
                }
            }
            .alert(String(localized: "Album umbenennen"), isPresented: $renaming) {
                TextField(String(localized: "Titel"), text: $newName)
                Button(String(localized: "Sichern")) { let n = newName, id = album.id; Task { await AlbumActions.rename(id, n) } }
                Button(String(localized: "Abbrechen"), role: .cancel) {}
            }
            .confirmationDialog(String(localized: "Möchtest du das Album „\(album.albumName)“ wirklich löschen?"), isPresented: $confirmDelete,
                                titleVisibility: .visible) {
                Button(String(localized: "Album löschen"), role: .destructive) {
                    let id = album.id
                    Task { await AlbumActions.delete(id) }
                    pinnedRaw = PinItem.join(PinItem.parse(pinnedRaw).filter { $0 != .album(id) })
                }
            } message: { Text(String(localized: "Die Fotos und Videos bleiben in deiner Mediathek.")) }
    }
}

/// Tippen auf „Alben >“: alle Alben groß mit Anzahl, Sortierung und „Neues Album“.
/// Album-Ordner wie in Fotos (REA: PXPhotoKitCollectionListCreateCollection / Move / MoveOut / Rename / Delete).
/// Immich kennt keine Ordner (Alben haben kein Eltern-Feld) → die Einteilung lebt auf diesem Gerät, je Konto;
/// Alben auf dem Server bleiben unverändert, ein gelöschter Ordner gibt seine Alben wieder frei.
@MainActor @Observable
final class AlbumFolders {
    static let shared = AlbumFolders()
    struct Folder: Codable, Identifiable, Hashable { let id: String; var name: String; var albums: [String] }
    private(set) var folders: [Folder] = []
    private var account = ""

    private var key: String { "albumFolders.\(account)" }
    func use(_ account: String) {
        guard account != self.account else { return }
        self.account = account
        folders = UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([Folder].self, from: $0) } ?? []
    }
    private func save() { UserDefaults.standard.set(try? JSONEncoder().encode(folders), forKey: key) }

    func folder(of album: String) -> Folder? { folders.first { $0.albums.contains(album) } }
    func create(_ name: String) -> Folder {
        let f = Folder(id: UUID().uuidString, name: name, albums: [])
        folders.append(f); save(); return f
    }
    func rename(_ id: String, _ name: String) {
        guard let i = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[i].name = name; save()
    }
    func delete(_ id: String) { folders.removeAll { $0.id == id }; save() }
    /// nil = aus jedem Ordner nehmen (zurück nach „Alben“)
    func move(_ album: String, to folder: String?) {
        for i in folders.indices { folders[i].albums.removeAll { $0 == album } }
        if let folder, let i = folders.firstIndex(where: { $0.id == folder }) { folders[i].albums.append(album) }
        save()
    }
}

/// All shared albums (Collections → Shared Albums): the view-only ones from iCloud and those shared through Drime.
struct SharedAlbumsListScreen: View {
    let model: CollectionsModel
    @State private var newShared = false
    @AppStorage("albumSort") private var sortRaw = AlbumSort.modified.rawValue

    var body: some View {
        let list = (AlbumSort(rawValue: sortRaw) ?? .modified).apply(model.sharedAlbums)
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)], spacing: 18) {
                ForEach(list) { a in
                    CollectionTile(route: .album(AlbumRef(id: a.id, name: a.albumName)), place: "list") {
                        VStack(alignment: .leading, spacing: 4) {
                            Group { if let t = a.albumThumbnailAssetId { AssetThumb(id: t, size: .preview) } else { Color.appFill } }
                                .aspectRatio(1, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                                .tilePicture(radius: 18)
                            Text(a.albumName).font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                            Text("\(a.assetCount)").font(.system(size: 14)).foregroundStyle(.secondary)
                        }
                    }
                    .sharedAlbumContextMenu(a.id)
                }
            }
            .padding(20)
            .padding(.bottom, 90)
        }
        .background(Color.appBackground)
        .navigationTitle(String(localized: "Shared Albums"))
        .navigationBarTitleDisplayMode(.large)
        .overlay {
            if list.isEmpty {
                ContentUnavailableView(String(localized: "No Shared Albums"), systemImage: "person.2.crop.square.stack",
                                       description: Text(String(localized: "Albums shared with you through Drime or iCloud appear here.")))
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if DrimeAPI.shared.isConnected {
                        Button(String(localized: "New Shared Album"), systemImage: "person.2.badge.plus") { newShared = true }
                    }
                    Picker(String(localized: "Sortieren"), selection: $sortRaw) {
                        ForEach(AlbumSort.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .pickerStyle(.menu)
                } label: { Image(systemName: "ellipsis") }
            }
        }
        .task { await model.reloadAlbums(); await SharedAlbums.shared.refresh() }
        .refreshable { await SharedAlbums.shared.refresh(force: true); await model.reloadAlbums() }
        .onReceive(NotificationCenter.default.publisher(for: .albumsChanged)) { _ in Task { await model.reloadAlbums() } }
        .sheet(isPresented: $newShared) { NewSharedAlbumSheet() }
    }
}

struct AlbumsListScreen: View {
    let model: CollectionsModel
    /// nil = oberste Ebene (Ordner + Alben ohne Ordner), sonst Inhalt dieses Ordners
    var folderID: String? = nil
    @Environment(AppModel.self) private var app
    @AppStorage("albumSort") private var sortRaw = AlbumSort.modified.rawValue
    @State private var newAlbum = false
    @State private var naming: (id: String?, name: String)?
    @State private var folders = AlbumFolders.shared
    @State private var smart = SmartAlbums.shared
    @State private var editingSmart: SmartAlbum?

    private var folder: AlbumFolders.Folder? { folderID.flatMap { id in folders.folders.first { $0.id == id } } }
    private func visible(_ sort: AlbumSort) -> [AlbumDTO] {
        let all = sort.apply(model.albums)
        if let folder { return all.filter { folder.albums.contains($0.id) } }
        let filed = Set(folders.folders.flatMap(\.albums))
        return all.filter { !filed.contains($0.id) }
    }

    var body: some View {
        let sort = AlbumSort(rawValue: sortRaw) ?? .modified
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)], spacing: 18) {
                if folderID == nil {
                    ForEach(folders.folders) { f in folderTile(f) }
                    ForEach(smart.albums) { s in smartTile(s) }
                    // the folders of the Drime drive, as one tile
                    if !FolderStore.shared.paths.isEmpty {
                        let root = FolderStore.shared.root
                        CollectionTile(route: .folder(root), place: "list") { FolderTile(path: root) }
                    }
                }
                ForEach(visible(sort)) { a in
                    CollectionTile(route: .album(AlbumRef(id: a.id, name: a.albumName)), place: "list") {
                        VStack(alignment: .leading, spacing: 4) {
                            Group { if let t = a.albumThumbnailAssetId { AssetThumb(id: t, size: .preview) } else { Color.appFill } }
                                .aspectRatio(1, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                                .tilePicture(radius: 18)
                            Text(a.albumName).font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                            Text("\(a.assetCount)").font(.system(size: 14)).foregroundStyle(.secondary)
                        }
                    }
                    .albumContextMenu(a)
                }
            }
            .padding(20)
            .padding(.bottom, 90)
        }
        .background(Color.appBackground)
        .navigationTitle(folder?.name ?? String(localized: "Alben"))
        .navigationBarTitleDisplayMode(.large)
        .onAppear { folders.use(app.userID); smart.use(app.userID) }
        .sheet(item: $editingSmart) { s in SmartAlbumEditor(album: s) { smart.save($0) } }
        .overlay {
            if folderID != nil, visible(sort).isEmpty {
                ContentUnavailableView("Ordner ist leer", systemImage: "folder",
                                       description: Text("Alben lange drücken → „In Ordner bewegen“."))
            }
        }
        .alert(naming?.id == nil ? "Neuer Ordner" : "Ordner umbenennen",
               isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("Name", text: Binding(get: { naming?.name ?? "" }, set: { naming?.name = $0 }))
            Button("Abbrechen", role: .cancel) {}
            Button("Sichern") {
                guard let n = naming else { return }
                let name = n.name.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { return }
                if let id = n.id { folders.rename(id, name) } else { _ = folders.create(name) }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(String(localized: "Neues Album"), systemImage: "plus") { newAlbum = true }
                    if folderID == nil {
                        Button("Neuer Ordner", systemImage: "folder.badge.plus") { naming = (nil, "") }
                        Button(String(localized: "Neues intelligentes Album"), systemImage: "gearshape") { editingSmart = SmartAlbum() }
                    }
                    Picker(String(localized: "Sortieren"), selection: $sortRaw) {
                        ForEach(AlbumSort.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .pickerStyle(.menu)
                } label: { Image(systemName: "ellipsis") }
            }
        }
        .sheet(isPresented: $newAlbum) {
            NewAlbumSheet { created in if let folderID { folders.move(created.id, to: folderID) } }
        }
    }

    /// Kachel eines intelligenten Albums (Zahnrad wie in Fotos)
    private func smartTile(_ s: SmartAlbum) -> some View {
        CollectionTile(route: .smart(s.id), place: "list") {
            VStack(alignment: .leading, spacing: 4) {
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.appFill)
                    .aspectRatio(1, contentMode: .fit)
                    .overlay { Image(systemName: "gearshape").font(.system(size: 44)).foregroundStyle(.secondary) }
                    .tilePicture(radius: 18)
                Text(s.name).font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                Text(String(localized: "Intelligentes Album")).font(.system(size: 14)).foregroundStyle(.secondary)
            }
        }
        .contextMenu {
            Button(String(localized: "Regeln bearbeiten"), systemImage: "slider.horizontal.3") { editingSmart = s }
            Button(String(localized: "Intelligentes Album löschen"), systemImage: "trash", role: .destructive) { smart.delete(s.id) }
        }
    }

    /// Ordner-Kachel: bis zu vier Schlüsselfotos der Alben darin
    private func folderTile(_ f: AlbumFolders.Folder) -> some View {
        let covers = model.albums.filter { f.albums.contains($0.id) }.compactMap(\.albumThumbnailAssetId).prefix(4)
        return CollectionTile(route: .albumFolder(f.id), place: "list") {
            VStack(alignment: .leading, spacing: 4) {
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.appFill)
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        if covers.isEmpty {
                            Image(systemName: "folder").font(.system(size: 44)).foregroundStyle(.secondary)
                        } else {
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 4), GridItem(.flexible(), spacing: 4)], spacing: 4) {
                                ForEach(Array(covers), id: \.self) { AssetThumb(id: $0).aspectRatio(1, contentMode: .fill)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous)) }
                            }
                            .padding(8)
                        }
                    }
                    .tilePicture(radius: 18)
                Label(f.name, systemImage: "folder").font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                Text(f.albums.count == 1 ? "1 Album" : "\(f.albums.count) Alben").font(.system(size: 14)).foregroundStyle(.secondary)
            }
        }
        .contextMenu {
            Button("Umbenennen", systemImage: "pencil") { naming = (f.id, f.name) }
            Button("Ordner löschen", systemImage: "trash", role: .destructive) {
                folders.delete(f.id)
                app.toast(String(localized: "Ordner gelöscht – die Alben bleiben erhalten"))
            }
        }
    }
}

// MARK: - Neues Album / Fotos auswählen

/// „Neues Album“ wie in Fotos: Schlüsselfoto-Vorschau, „Fotos hinzufügen“, Albumname, „Erstellen“.
struct NewAlbumSheet: View {
    var initial: [String] = []
    var onCreated: (AlbumDTO) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @State private var name = ""
    @State private var ids: [String] = []
    @State private var picker = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                Group {
                    if let first = ids.first { AssetThumb(id: first, size: .preview).scaledToFill() }
                    else { Color.appFill2.overlay { Image(systemName: "photo").font(.system(size: 40)).foregroundStyle(.secondary) } }
                }
                .frame(width: 230, height: 230)
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    if ids.count > 1 {
                        Text("\(ids.count)").font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 9).frame(height: 26).background(Capsule().fill(.blue)).padding(10)
                    }
                }
                Button(String(localized: "Fotos hinzufügen")) { picker = true }
                    .font(.system(size: 16, weight: .semibold)).foregroundStyle(.blue)
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .buttonStyle(.glass)
                TextField(String(localized: "Albumname"), text: $name)
                    .font(.system(size: 20))
                    .padding(.horizontal, 22).frame(height: 62)
                    .background(Capsule().fill(Color.appFill))
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit(create)
                    .padding(.top, 30)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .navigationTitle(String(localized: "Neues Album"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Erstellen"), action: create).buttonStyle(.glassProminent)
                }
            }
        }
        .onAppear { if ids.isEmpty { ids = initial }; focused = true }
        .sheet(isPresented: $picker) {
            PhotoPicker(exclude: [], preselected: Set(ids)) { ids = $0 }
        }
    }

    private func create() {
        let n = name.trimmingCharacters(in: .whitespaces).isEmpty ? String(localized: "Neues Album") : name.trimmingCharacters(in: .whitespaces)
        let chosen = ids
        Task {
            if let a = try? await ImmichClient.shared.createAlbum(n, chosen) { onCreated(a) }
            AlbumActions.changed()
        }
        app.toast(String(localized: "Album „\(n)“ erstellt"))
        dismiss()
    }
}

/// Fotos aus der Mediathek auswählen (Neuestes unten wie in Fotos), blauer Haken übernimmt.
struct PhotoPicker: View {
    let exclude: Set<String>
    var preselected: Set<String> = []
    let onDone: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(TimelineStore.self) private var timeline
    @State private var chosen: Set<String> = []
    @State private var order: [String] = []

    var body: some View {
        let list = timeline.allLoaded
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 3), spacing: 2) {
                    ForEach(list) { a in
                        let already = exclude.contains(a.id)
                        Button { toggle(a.id) } label: {
                            GridCell(asset: a, selected: already || chosen.contains(a.id))
                                .opacity(already ? 0.4 : 1)
                        }
                        .buttonStyle(.plain)
                        .disabled(already)
                    }
                }
                .padding(.bottom, 20)
            }
            .defaultScrollAnchor(.bottom)
            .background(Color.appBackground)
            .navigationTitle(chosen.isEmpty ? String(localized: "Objekte auswählen") : chosen.count == 1 ? String(localized: "1 Objekt ausgewählt") : String(localized: "\(chosen.count) Objekte ausgewählt"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button { dismiss() } label: { Image(systemName: "xmark") } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { onDone(order.filter(chosen.contains)); dismiss() } label: { Image(systemName: "checkmark") }
                        .buttonStyle(.glassProminent)
                        .disabled(chosen.isEmpty)
                }
            }
        }
        .onAppear { chosen = preselected; order = Array(preselected) }
        .task { await timeline.loadAll() }
    }

    private func toggle(_ id: String) {
        if chosen.contains(id) { chosen.remove(id); order.removeAll { $0 == id } }
        else { chosen.insert(id); order.append(id) }
    }
}
