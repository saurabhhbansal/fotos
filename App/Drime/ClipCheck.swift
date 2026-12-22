import SwiftUI

/// Looks into the small movies that are only in Drime and have no photo beside them: is one the clip of a Live Photo
/// (its photo was never uploaded, from a shared album say)? The start and the end of the file tell; each file is asked
/// once and the answer stays in the ledger (`ItemExtra.motion`). Wi-Fi only, one after the other: Drime turns away many
/// questions at once. No answer is not a "no" – such a file stays a video and is asked again later.
@MainActor
final class ClipCheck {
    static let shared = ClipCheck()
    private var job: Task<Void, Never>?
    private var failed: Set<String> = []
    private var notBefore = Date.distantPast

    func kick() {
        guard job == nil, Date() >= notBefore, DrimeAPI.shared.isConnected, Connectivity.shared.previewNetworkOK else { return }
        let list = PhotoIndex.shared.unsureClips.filter { !failed.contains($0.asset.id) }.sorted { ($0.size ?? 0) < ($1.size ?? 0) }
        guard !list.isEmpty else { return }
        job = Task {
            let found = await run(list)
            job = nil
            if found { PhotoIndex.shared.rebuildSoon(after: 0.2) }
        }
    }

    private func run(_ list: [CatalogItem]) async -> Bool {
        var found = 0, asked = 0, misses = 0
        for it in list {
            guard DrimeAPI.shared.isConnected, Connectivity.shared.previewNetworkOK,
                  UIApplication.shared.applicationState == .active, let hash = it.entryHash else { break }
            if let clip = await DrimeAPI.shared.isLiveClip(hash) {
                misses = 0; asked += 1
                // (disconnected or deleted meanwhile: nothing to remember)
                guard let e = it.entryID, Ledger.shared.cloud[e]?.hash == hash else { continue }
                Ledger.shared.updateExtra(it.asset.id) { $0.motion = clip }
                if clip { found += 1 }
            } else {
                failed.insert(it.asset.id); misses += 1
                // Drime has enough for now
                if misses >= 3 { failed.subtract(list.map(\.asset.id)); notBefore = Date().addingTimeInterval(600); break }
            }
            try? await Task.sleep(for: .seconds(1))
        }
        Log.note("clips without a photo: \(found) of \(asked) movies looked into, \(list.count - asked) left")
        return found > 0
    }
}

extension DrimeAPI {
    /// Is this movie the clip of a Live Photo? nil: Drime didn't say. Asks the storage only, so no token goes along.
    func isLiveClip(_ entryHash: String) async -> Bool? {
        guard let r = try? await pieceRequest(entryHash), r.url?.host != DrimeAPI.base.host else { return nil }
        func part(_ range: String) async -> Data? {
            var q = r
            q.setValue(range, forHTTPHeaderField: "Range")
            q.timeoutInterval = 20
            guard let (d, a) = try? await session.data(for: q), let h = a as? HTTPURLResponse, h.statusCode == 206, d.count > 100 else { return nil }
            return d
        }
        guard let tail = await part("bytes=-262144") else { return nil }
        if CatalogRules.isLiveClip(head: Data(), tail: tail) { return true }
        guard tail.range(of: Data("mvhd".utf8)) == nil else { return false }
        guard let head = await part("bytes=0-131071") else { return nil }
        return CatalogRules.isLiveClip(head: head, tail: Data())
    }
}

/// Live Photo clips whose photo is not in the library: to look at, to delete, or to have back among the videos.
struct ClipsPage: View {
    @State private var index = PhotoIndex.shared
    @State private var confirm = false

    var body: some View {
        AssetGridScreen(title: "Live Photo Clips", subtitle: "Their photos aren’t in your library",
                        assets: index.clips.values.map(\.asset).sorted { ($0.date, $0.id) < ($1.date, $1.id) },
                        menu: index.clips.isEmpty ? nil : AnyView(menu))
            .confirmationDialog("Show these clips as videos?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Show as Videos") {
                    for id in index.clips.keys { Ledger.shared.updateExtra(id) { $0.motion = false } }
                    index.rebuild()
                }
            } message: { Text("They appear in your library and under Videos again.") }
    }

    private var menu: some View {
        Menu { Button("Show as Videos", systemImage: "video") { confirm = true } } label: { Image(systemName: "ellipsis") }
            .accessibilityLabel("More")
    }
}
