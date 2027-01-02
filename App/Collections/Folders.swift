import SwiftUI

/// The folders of the library in Drime, as they are there. Worked out from Drime's listing on this iPhone, so nothing is asked for.
@MainActor @Observable
final class LibraryFolders {
    static let shared = LibraryFolders()

    struct Folder: Sendable {
        /// Paths, by name
        var subfolders: [String] = []
        /// What lies in the folder itself, oldest first
        var photos: [String] = []
        /// The newest photo here or further down
        var newest = Date.distantPast
    }
    /// path → folder; "" is the top of the library
    private var tree: [String: Folder] = [:]
    /// Where the first page starts: folders with nothing but one other folder in them are passed over
    private(set) var top = ""
    private(set) var loaded = false
    var isEmpty: Bool { subfolders(of: top).isEmpty }

    func load() async {
        var folderOf: [Int64: String] = [:]
        for file in Ledger.shared.cloud.values { folderOf[file.entryID] = file.folder.split(separator: "/").joined(separator: "/") }
        let photos = PhotoIndex.shared.items.values.compactMap { item -> (id: String, folder: String, taken: Date)? in
            guard !item.asset.isHidden, let folder = item.entryID.flatMap({ folderOf[$0] }) else { return nil }
            return (item.asset.id, folder, item.taken)
        }
        // a folder in which every photo this iPhone shows is hidden is not listed: its name would give it away
        let hidden = PhotoIndex.shared.items.values.compactMap { $0.asset.isHidden ? $0.entryID.flatMap { folderOf[$0] } : nil }
        let all = Set(folderOf.values).subtracting(Set(hidden).subtracting(photos.map(\.folder)))
        let (tree, top) = await Task.detached(priority: .userInitiated) {
            let tree = Self.tree(of: all, photos: photos)
            return (tree, Self.start(tree))
        }.value
        (self.tree, self.top, loaded) = (tree, top, true)
    }

    /// Signed out: nothing of the account stays
    func forget() {
        (tree, top, loaded) = ([:], "", false)
    }

    // MARK: Looking things up

    func subfolders(of path: String, in order: FolderOrder = .nameAsc) -> [String] {
        let names = tree[path]?.subfolders ?? []
        func newest(_ p: String) -> Date { tree[p]?.newest ?? .distantPast }
        return switch order {
        case .nameAsc: names
        case .nameDesc: names.reversed()
        case .newest: names.sorted { newest($0) > newest($1) }
        case .oldest: names.sorted { newest($0) < newest($1) }
        }
    }

    /// The photos lying directly in a folder, oldest first. Hidden ones never show.
    func photos(in path: String) -> [Asset] {
        _ = PhotoIndex.shared.version       // whoever shows them hears of a photo hidden or deleted
        return (tree[path]?.photos ?? []).compactMap { PhotoIndex.shared.item($0)?.asset }.filter { !$0.isHidden }
    }
    func hasPhotos(_ path: String) -> Bool { tree[path]?.photos.isEmpty == false }

    /// Every folder from the first page on
    var everyFolder: [String] {
        var found: [String] = [], ahead = subfolders(of: top)
        while let next = ahead.popLast() {
            found.append(next)
            ahead += subfolders(of: next)
        }
        return found.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Pictures for a folder's tile: one, or up to four where there are folders in it
    func pictures(of path: String) -> [String] {
        let inside = subfolders(of: path)
        guard !inside.isEmpty else { return [cover(of: path)].compactMap { $0 } }
        var ids: [String] = []
        for p in inside where ids.count < 4 { if let id = cover(of: p) { ids.append(id) } }
        for a in photos(in: path).reversed() where ids.count < 4 && !ids.contains(a.id) { ids.append(a.id) }
        return ids
    }
    private func cover(of path: String) -> String? {
        if let own = photos(in: path).last { return own.id }
        for p in subfolders(of: path) { if let id = cover(of: p) { return id } }
        return nil
    }

    /// "3 Folders · 120 Items", of this level alone
    func contents(of path: String) -> String {
        let folders = subfolders(of: path).count, items = photos(in: path).count
        let inside = folders == 1 ? "1 Folder" : "\(folders) Folders"
        return folders == 0 ? Self.items(items) : items == 0 ? inside : inside + " · " + Self.items(items)
    }
    static func items(_ n: Int) -> String { n == 1 ? "1 Item" : "\(n) Items" }

    func title(_ path: String) -> String { path == top ? "Folders" : Self.name(path) }
    nonisolated static func name(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? path }
    nonisolated static func parent(_ path: String) -> String { path.split(separator: "/").dropLast().joined(separator: "/") }

    // MARK: Building

    nonisolated private static func tree(of folders: Set<String>, photos: [(id: String, folder: String, taken: Date)]) -> [String: Folder] {
        var tree = ["": Folder()]
        func add(_ path: String) {
            guard tree[path] == nil else { return }
            tree[path] = Folder()
            add(parent(path))
            tree[parent(path)]?.subfolders.append(path)
        }
        for f in folders where !isStorage(f) { add(f) }
        for p in photos.sorted(by: { $0.taken < $1.taken }) where tree[p.folder] != nil {
            tree[p.folder]?.photos.append(p.id)
            var up = p.folder
            tree[up]?.newest = p.taken          // sorted by time: the last one is the newest
            while !up.isEmpty { up = parent(up); tree[up]?.newest = p.taken }
        }
        for path in tree.keys {
            tree[path]?.subfolders.sort { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
        }
        return tree
    }

    nonisolated private static func start(_ tree: [String: Folder]) -> String {
        var at = ""
        while let here = tree[at], here.photos.isEmpty, here.subfolders.count == 1,
              let next = tree[here.subfolders[0]], next.photos.isEmpty, !next.subfolders.isEmpty { at = here.subfolders[0] }
        return at
    }

    /// Folders another photo server keeps its files in, copied to Drime as they were: nobody made them, and their names say nothing
    nonisolated private static func isStorage(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        return parts.contains("thumbs") || parts.contains("encoded-video")
            || zip(parts, parts.dropFirst()).contains { $0 == "upload" && UUID(uuidString: String($1)) != nil }
    }
}

/// The order of folders; the names are saved.
enum FolderOrder: String, CaseIterable, Identifiable {
    case nameAsc, nameDesc, newest, oldest
    static let key = "folderSort"
    var id: Self { self }
    var title: String {
        switch self {
        case .nameAsc: "Name (A–Z)"
        case .nameDesc: "Name (Z–A)"
        case .newest: "Newest First"
        case .oldest: "Oldest First"
        }
    }
}

// MARK: - Tiles

/// A folder in the row in Collections and among the pins
struct FolderCard: View {
    let path: String
    var body: some View {
        let store = LibraryFolders.shared, pictures = store.pictures(of: path)
        if pictures.count > 1 {
            MosaicCard(ids: pictures, title: store.title(path))
        } else {
            SmallCard(assetID: pictures.first, title: store.title(path), badge: store.subfolders(of: path).isEmpty ? nil : "folder.fill")
        }
    }
}

/// A tile on a folder's page: a square picture, a name and what is in it
private struct FolderTile<Picture: View>: View {
    let title: String
    var symbol: String?
    let detail: String
    @ViewBuilder let picture: Picture

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Color.card.aspectRatio(1, contentMode: .fit)
                .overlay { picture }
                .clipShape(.rect(cornerRadius: 18, style: .continuous))
                .tilePicture(radius: 18)
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol) }
                Text(title)
            }
            .font(.system(size: 16, weight: .semibold))
            Text(detail).font(.system(size: 14)).foregroundStyle(.secondary)
        }
        .foregroundStyle(.primary).lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

/// Four squares, the ones without a picture grey
private struct FourPictures: View {
    let ids: [String]
    var body: some View {
        VStack(spacing: 4) {
            ForEach([0, 2], id: \.self) { first in
                HStack(spacing: 4) {
                    ForEach(first..<first + 2, id: \.self) { i in
                        Color.raised.overlay { if ids.indices.contains(i) { AssetThumb(id: ids[i]) } }
                            .clipShape(.rect(cornerRadius: 8, style: .continuous))
                    }
                }
            }
        }
        .padding(8)
    }
}

// MARK: - Page

/// What is in a folder: the folders in it as tiles, or its photos where there are none.
struct FolderPage: View {
    let path: String
    @AppStorage(FolderOrder.key) private var order = FolderOrder.nameAsc
    @State private var photos: [Asset]?
    private var store: LibraryFolders { .shared }

    var body: some View {
        let inside = store.subfolders(of: path, in: order)
        Group {
            if inside.isEmpty {
                AssetGridScreen(title: store.title(path), assets: photos ?? [], loading: photos == nil)
            } else {
                tiles(inside)
            }
        }
        .task(id: PhotoIndex.shared.version) {
            await store.load()
            let now = store.photos(in: path)
            if !Task.isCancelled, now != photos { photos = now }
        }
    }

    private func tiles(_ inside: [String]) -> some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: 2), spacing: 18) {
                if store.hasPhotos(path) {
                    let own = store.photos(in: path)
                    CollectionTile(route: .folderPhotos(path), place: "folder") {
                        FolderTile(title: "Photos in This Folder", detail: LibraryFolders.items(own.count)) {
                            if let newest = own.last { AssetThumb(id: newest.id, size: .preview) }
                        }
                    }
                }
                ForEach(inside, id: \.self) { p in
                    CollectionTile(route: .folder(p), place: "folder") { tile(p) }
                }
            }
            .padding([.horizontal, .top], 20).padding(.bottom, 110)
        }
        .background(Color.page)
        .navigationTitle(store.title(path)).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("Sort", systemImage: "arrow.up.arrow.down") {
                    Picker("Sort", selection: $order) { ForEach(FolderOrder.allCases) { Text($0.title).tag($0) } }
                }
            }
        }
    }

    private func tile(_ p: String) -> some View {
        let pictures = store.pictures(of: p), hasFolders = !store.subfolders(of: p).isEmpty
        return FolderTile(title: store.title(p), symbol: hasFolders ? "folder" : nil, detail: store.contents(of: p)) {
            if pictures.count > 1 {
                FourPictures(ids: pictures)
            } else if let only = pictures.first {
                AssetThumb(id: only, size: .preview)
            } else {
                Image(systemName: hasFolders ? "folder" : "photo.on.rectangle").font(.system(size: 40)).foregroundStyle(.secondary)
            }
        }
    }
}
