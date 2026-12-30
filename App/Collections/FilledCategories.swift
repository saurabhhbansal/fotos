import Foundation

/// Which rows of Media Types and Utilities have something in them: as in Photos a kind shows up with its first item and
/// goes with its last. The owner's order and pins stay as they are meanwhile (`SectionOrder.merge`).
@MainActor @Observable
final class FilledCategories {
    static let shared = FilledCategories()

    /// Always there: behind their lock nobody can see whether anything is in them, and their absence would tell.
    static let always: Set<Category> = [.hidden, .trash]

    private(set) var filled: Set<Category>
    /// Counts what the library's version doesn't tell: the first photo looked at or shared, files looked into, an analysis that has ended
    private(set) var changes = 0
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var again = false
    @ObservationIgnored private var lookedAt = Date.distantPast
    @ObservationIgnored private var state = ""
    @ObservationIgnored private var duplicates: (sign: Int, any: Bool)?
    /// Pictures whose text was looked at for an identity document, and the one that was found
    @ObservationIgnored private var read = Set<String>()
    @ObservationIgnored private var document: String?

    /// From the last start, so that the page opens as it was left
    private static let key = "categories.filled"
    private init() {
        filled = Self.always.union((UserDefaults.standard.stringArray(forKey: Self.key) ?? []).compactMap(Category.init(rawValue:)))
    }

    func shows(_ c: Category) -> Bool { filled.contains(c) }

    func changed() { changes += 1 }

    /// Looks again after something changed, or when a page with the rows comes up. One look at a time, whichever page asks.
    func refresh() {
        guard job == nil else { again = true; return }
        job = Task {
            repeat { again = false; await look() } while again
            job = nil
        }
    }

    private func look() async {
        // Before the library is read everything looks empty, and the rows went away at each start. Its first build asks again.
        guard PhotoIndex.shared.ready else { return }
        let now = "\(PhotoIndex.shared.version) \(changes) \(VisionStore.shared.revision)"
        // (Recently Saved ends with time)
        guard now != state || Date().timeIntervalSince(lookedAt) > 3600 else { return }
        // while a backup or the first listing runs, the library changes several times a second
        if !state.isEmpty { try? await Task.sleep(for: .seconds(1)) }
        state = now; lookedAt = Date()

        let index = PhotoIndex.shared, items = index.items, marks = FileMarks.shared.all, tagged = Set(index.tagged.filter { !$0.value.isEmpty }.keys)
        let kinds = Category.mediaTypes + Category.others
        let extras = Ledger.shared.extras
        var out = await Task.detached(priority: .utility) { () -> Set<Category> in
            var out = Set<Category>()
            // set by the app itself, for example Edited
            var set = Set<Substring>()
            for (id, x) in extras { if let t = x.metadata["tags"], !t.isEmpty, items[id]?.asset.isHidden == false { set.formUnion(t.split(separator: "\n")) } }
            for c in kinds {
                guard let t = c.tag else { continue }
                let name = PhotoIndex.tagPrefix + t
                if tagged.contains(name) || set.contains(Substring(name)) || VisionStore.shared.members(t).contains(where: { items[$0]?.asset.isHidden == false }) { out.insert(c) }
            }
            let since = Date().addingTimeInterval(-30 * 86400)
            for it in items.values where !it.asset.isHidden {
                let a = it.asset
                if a.isVideo { out.insert(.videos) }
                if a.isFavorite { out.insert(.favorites) }
                if a.livePhotoVideoId != nil { out.insert(.livePhotos) }
                if it.taken >= since { out.insert(.recentlySaved) }
                if let la = it.latitude, let lo = it.longitude, la != 0 || lo != 0 { out.insert(.map) }
                if !out.contains(.capturedByMe), FileMarks.isCaptured(it, mark: marks[a.id]) { out.insert(.capturedByMe) }
            }
            return out
        }.value.union(Self.always)
        for c in [Category.recentlyViewed, .recentlyShared] where RecentStore.ids(c).contains(where: { items[$0]?.asset.isHidden == false }) { out.insert(c) }
        if await hasDocument() { out.insert(.identityDocuments) }
        // (comparing files takes longer: the others don't wait for it)
        if filled.contains(.duplicates) { out.insert(.duplicates) }
        show(out)
        if await hasDuplicates() { out.insert(.duplicates) } else { out.remove(.duplicates) }
        show(out)
    }

    private func show(_ out: Set<Category>) {
        guard out != filled else { return }
        filled = out
        UserDefaults.standard.set(out.map(\.rawValue).sorted(), forKey: Self.key)
    }

    /// Comparing files takes time: once for each set of photos that look the same, and only until the first pair.
    private func hasDuplicates() async -> Bool {
        let looks = await Duplicates.suspects()
        guard !looks.isEmpty else { return false }
        let sign = Set(looks.map { $0.sorted() }).hashValue
        if let d = duplicates, d.sign == sign { return d.any }
        let any = await !Duplicates.find(first: true).isEmpty
        duplicates = (sign, any)
        return any
    }

    private func hasDocument() async -> Bool {
        let items = PhotoIndex.shared.items, known = document, done = read
        let (found, seen) = await Task.detached(priority: .utility) { () -> (String?, [String]) in
            func fits(_ id: String, _ text: String) -> Bool {
                guard let a = items[id]?.asset, a.isImage, !a.isHidden else { return false }
                return CategoryRules.isIdentityDocument(text)
            }
            let all = VisionStore.shared.snapshot()
            var seen: [String] = []
            for (id, a) in all where id == known && fits(id, a.text) { return (id, []) }
            // (the one found before is gone: those looked at before that one are not known to have none)
            for (id, a) in all where known != nil || !done.contains(id) {
                if fits(id, a.text) { return (id, seen) }
                if items[id] != nil { seen.append(id) }
            }
            return (nil, seen)
        }.value
        document = found
        if found != nil { read = [] } else { read.formUnion(seen) }
        return found != nil
    }
}
