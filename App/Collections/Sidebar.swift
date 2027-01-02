import SwiftUI

/// A page the sidebar of a wide iPad window opens directly, below Library, Collections and Search – as in Photos.
struct SideItem: Identifiable {
    /// What the selection remembers. The same album can stand under Pinned and under Albums; a new name changes nothing.
    struct Key: Hashable { let place: String; let id: String }
    let key: Key
    let title: String
    let icon: String
    let route: CollectionRoute
    var id: Key { key }

    init(_ place: String, _ id: String, _ title: String, _ icon: String, _ route: CollectionRoute) {
        key = Key(place: place, id: id); self.title = title; self.icon = icon; self.route = route
    }

    /// At most this many albums: the rest are one tap away under All Albums.
    static let most = 30

    @MainActor static func pinned(_ raw: String, _ model: CollectionsModel) -> [SideItem] {
        PinItem.parse(raw).map { SideItem("pinned", $0.key, $0.title, $0.icon, $0.route(model)) }
    }
    static func albums(_ list: [AlbumDTO], shared: Bool, open: Key?) -> [SideItem] {
        let place = shared ? "shared" : "albums"
        let all = SideItem(place, "all", shared ? "All Shared Albums" : "All Albums", shared ? "person.2.crop.square.stack" : "square.stack",
                           shared ? .allSharedAlbums : .allAlbums)
        // the open one stays, even when newer ones push it out of the list
        let shown = list.prefix(most) + list.dropFirst(most).filter { open == Key(place: place, id: $0.id) }
        return [all] + shown.map {
            SideItem(place, $0.id, $0.albumName, "rectangle.stack", .album(AlbumRef(id: $0.id, name: $0.albumName)))
        }
    }
    /// Only kinds with something in them; the page that is open stays, also when its last item goes.
    @MainActor static func categories(_ place: String, _ list: CategoryList, _ raw: String, open: SideItem.Key?) -> [SideItem] {
        list.items(raw).filter { FilledCategories.shared.shows($0) || open?.place == place && open?.id == $0.rawValue }.map { SideItem(place, $0.rawValue, $0.title, $0.icon, .category($0)) }
    }
}

/// One page of the sidebar: the page Collections would open, with a stack of its own.
struct SidePage: View {
    let item: SideItem
    let model: CollectionsModel
    @State private var path = NavigationPath()
    @Namespace private var space

    var body: some View {
        NavigationStack(path: $path) {
            CollectionPage(route: item.route, model: model)
                .navigationDestination(for: CollectionRoute.self) { r in CollectionPage(route: r, model: model).surelySwipesBack() }
                .navigationDestination(for: CollectionLink.self) { l in
                    CollectionPage(route: l.route, model: model).grown(from: l.source, in: space).surelySwipesBack()
                }
        }
        .environment(\.collectionSpace, space)
        // the row tapped again: back to its first page
        .onReceive(NotificationCenter.default.publisher(for: .collectionsReselected)) { n in
            if n.object as? SideItem.Key == item.key, !path.isEmpty { path = NavigationPath() }
        }
    }
}

/// Any page of Collections
struct CollectionPage: View {
    let route: CollectionRoute
    let model: CollectionsModel
    @AppStorage("pinned") private var pinnedRaw = PinItem.defaults

    var body: some View {
        if route == .allPinned { PinnedScreen(items: PinItem.parse(pinnedRaw), model: model) }
        else { CollectionDetail(route: route, model: model) }
    }
}

/// Fills the model behind Collections and the sidebar and keeps it up to date. Only one of the two does it.
struct CollectionsFeed: ViewModifier {
    let model: CollectionsModel
    let on: Bool
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    private var memories: MemoryCenter { .shared }

    private struct Turn: Equatable { let on: Bool, version: Int }

    /// In the iPhone's own search
    private func findable() {
        guard model.loaded else { return }
        SpotlightIndex.update(albums: model.albums, people: model.people, memories: memories.items, account: app.userID)
    }

    func body(content: Content) -> some View {
        content
            .task(id: on) {
                guard on else { return }
                await PhotoIndex.shared.settled()
                model.restore(account: timeline.account)
                memories.restore(account: timeline.account)
                if !model.loaded { await model.load() }
                await timeline.loadAll()
                await memories.rebuild(timeline: timeline, server: model.memories)
                findable()
                AlbumFolders.shared.use(app.userID)
                SmartAlbums.shared.use(app.userID)
            }
            // signed in or disconnected while the app is open
            .onChange(of: app.userID) { old, new in
                AlbumFolders.shared.use(new)
                SmartAlbums.shared.use(new)
                guard on, !old.isEmpty else { return }   // the start itself: the task above
                Task {
                    await model.load()
                    await timeline.loadAll()
                    await memories.rebuild(timeline: timeline, server: model.memories)
                    findable()
                }
            }
            .task(id: Turn(on: on, version: timeline.version)) { if on { await model.rebuildDerived(timeline) } }
            .onChange(of: [on ? 1 : 0, PhotoIndex.shared.version, FilledCategories.shared.changes], initial: true) { if on { FilledCategories.shared.refresh() } }
            .onChange(of: PhotoIndex.shared.version) {
                guard on else { return }
                model.featured.removeAll { !CollectionsModel.offers($0.id) }
                memories.removeUnavailable()
                Task { await model.reloadAlbums(); findable() }
            }
            // (a change seldom comes alone, and a large library has many places)
            .task(id: Turn(on: on, version: PhotoIndex.shared.version)) {
                guard on, model.loaded else { return }
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { await model.reloadMarkers() }
            }
            .onChange(of: timeline.totalCount) {
                if on { Task { await memories.rebuild(timeline: timeline, server: model.memories) } }
            }
            .onChange(of: PhotoIndex.shared.leftOut) {
                guard on, model.loaded else { return }
                model.featured.removeAll { !CollectionsModel.offers($0.id) }
                Task { await memories.rebuild(timeline: timeline, server: model.memories) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .albumsChanged)) { _ in
                if on { Task { await model.reloadAlbums(); findable() } }
            }
            // people found by the on-device analysis show up while the app is open
            .onReceive(NotificationCenter.default.publisher(for: .peopleChanged)) { _ in
                if on { Task { await model.reloadPeople(); findable() }; FilledCategories.shared.refresh() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .notFeaturedChanged)) { _ in
                guard on else { return }
                Task { await model.load(); await memories.rebuild(timeline: timeline, server: model.memories, force: true) }
            }
    }
}
