import Foundation

/// Which rows of Media Types and Utilities have something in them: as in Photos a kind shows up with its first item and
/// goes with its last. The owner's order and pins stay as they are meanwhile (`SectionOrder.merge`).
@MainActor @Observable
final class FilledCategories {
    static let shared = FilledCategories()

    /// Always there: behind their lock nobody can see whether anything is in them, and their absence would tell.
    static let always: Set<Category> = [.hidden, .trash]

    private(set) var filled: Set<Category>
    @ObservationIgnored private var lookedAt = Date.distantPast
    @ObservationIgnored private var version = -1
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

    /// Looks again after the library changed, or when a page with the rows comes up. Cancelled with its page.
    func refresh(_ timeline: TimelineStore) async {
        let now = PhotoIndex.shared.version
        guard now != version || Date().timeIntervalSince(lookedAt) > 5 else { return }
        // while a backup or the first listing runs, the library changes several times a second
        if version >= 0, now != version { try? await Task.sleep(for: .seconds(1)) }
        guard !Task.isCancelled else { return }
        var out = Self.always
        for c in Category.mediaTypes + Category.others where !Self.always.contains(c) {
            if await has(c, timeline) { out.insert(c) }
            guard !Task.isCancelled else { return }
        }
        version = now; lookedAt = Date()
        guard out != filled else { return }
        filled = out
        UserDefaults.standard.set(out.map(\.rawValue).sorted(), forKey: Self.key)
    }

    private func has(_ c: Category, _ timeline: TimelineStore) async -> Bool {
        let index = PhotoIndex.shared
        switch c {
        case .map: return !((try? await ImmichClient.shared.mapMarkers()) ?? []).isEmpty
        case .duplicates: return await hasDuplicates()
        case .capturedByMe:
            let items = index.items, marks = FileMarks.shared.all
            return await Task.detached(priority: .utility) {
                items.values.contains { !$0.asset.isHidden && FileMarks.isCaptured($0, mark: marks[$0.asset.id]) }
            }.value
        case .identityDocuments: return await hasDocument()
        default: return await !CategoryLoader.load(c, timeline: timeline, most: 1).isEmpty
        }
    }

    /// Comparing files takes time: once for each set of photos that look the same.
    private func hasDuplicates() async -> Bool {
        let looks = await Duplicates.suspects()
        guard !looks.isEmpty else { return false }
        let sign = Set(looks.map { $0.sorted() }).hashValue
        if let d = duplicates, d.sign == sign { return d.any }
        let any = await !Duplicates.find().isEmpty
        guard !Task.isCancelled else { return filled.contains(.duplicates) }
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
