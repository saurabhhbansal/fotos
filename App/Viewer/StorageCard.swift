import SwiftUI
import Photos

/// Info panel: the two places a photo can be in, side by side – this iPhone and Drime – each with what is kept there and
/// how much space it takes. A green check at Drime means: the original is safe there.
///
/// - On the iPhone: the original is in Photos; iOS draws the previews from it (nothing extra stored).
/// - Freed (Free Up Space): the original is in Drime; a compressed copy in Photos serves as preview.
/// - Only in Drime: the app stores a small preview, and a large one once the photo was opened (a cache with a limit).
struct StorageCard: View {
    let asset: Asset
    @State private var info: Info?
    @State private var engine = BackupEngine.shared

    struct Place {
        enum Mark { case safe, missing, sending(Double) }
        var symbol: String
        /// Holds the original (else the symbol is dimmed)
        var original = true
        var mark: Mark?
        var title: String
        var detail: String
        var more: String?
    }
    struct Info {
        var phone: Place
        var drime: Place?
        /// Something unusual, in words
        var note: String?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let info {
                HStack(alignment: .top, spacing: 0) {
                    place(info.phone).accessibilityLabel(Text("On this iPhone: \(spoken(info.phone))"))
                    if let d = info.drime {
                        Divider()
                        place(d).accessibilityLabel(Text("In Drime: \(spoken(d))"))
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                if let n = info.note {
                    Divider().padding(.leading, 14)
                    Text(n).font(.system(size: 13)).foregroundStyle(.secondary).padding(.horizontal, 14).padding(.vertical, 10)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity).frame(height: 66)
            }
        }
        .background(Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255))   // the info cards' grey
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityIdentifier("info.storage")
        .task(id: "\(asset.id)-\(engine.uploading.count)-\(Ledger.shared.revision)") { info = await Self.load(asset.id) }
    }

    private func place(_ p: Place) -> some View {
        HStack(spacing: 12) {
            Image(systemName: p.symbol).font(.system(size: 26, weight: .light))
                .foregroundStyle(p.original ? .primary : .tertiary)
                .frame(width: 38, height: 38)
                .overlay(alignment: .bottomTrailing) { mark(p.mark) }
            VStack(alignment: .leading, spacing: 2) {
                Text(live(p)?.title ?? p.title).font(.system(size: 15, weight: .semibold)).monospacedDigit()
                Text(p.detail).font(.system(size: 13)).foregroundStyle(.secondary)
                if let m = p.more { Text(m).font(.system(size: 12)).foregroundStyle(.tertiary) }
            }
            .lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
    }

    @ViewBuilder private func mark(_ m: Place.Mark?) -> some View {
        switch m {
        case .safe: badge("checkmark.circle.fill", .green)
        case .missing: badge("exclamationmark.circle.fill", .orange)
        case .sending(let first):
            let p = progress ?? first
            Circle().stroke(Color.blue.opacity(0.3), lineWidth: 2.5)
                .overlay { Circle().trim(from: 0, to: max(0.03, p)).stroke(.blue, style: .init(lineWidth: 2.5, lineCap: .round)).rotationEffect(.degrees(-90)) }
                .frame(width: 14, height: 14)
        case nil: EmptyView()
        }
    }
    private func badge(_ symbol: String, _ tint: Color) -> some View {
        Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).symbolRenderingMode(.palette)
            .foregroundStyle(.white, tint)
            .background(Circle().fill(Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255)).padding(-1.5))
    }

    /// An upload goes on while the panel is open
    private var progress: Double? { PhotoIndex.shared.ownItem(asset.id)?.localID.flatMap { engine.uploading[$0] } }
    private func live(_ p: Place) -> Place? {
        guard case .sending = p.mark, let now = progress else { return nil }
        var x = p; x.title = Self.percent(now); return x
    }
    private func spoken(_ p: Place) -> String { [p.title, p.detail, p.more].compactMap { $0 }.joined(separator: ", ") }

    // MARK: What is where

    private static func percent(_ p: Double) -> String { p.formatted(.percent.precision(.fractionLength(0))) }
    private static func text(_ bytes: Int64?) -> String {
        bytes.flatMap { $0 > 0 ? ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) : nil } ?? "–"
    }

    static func load(_ id: String) async -> Info? {
        if PhotoIndex.shared.isShared(id) {   // not part of the library, so there is no backup state to show
            return Info(phone: Place(symbol: "person.2", title: String(localized: "Shared Album"), detail: String(localized: "Not in your library")))
        }
        guard let it = PhotoIndex.shared.ownItem(id), var info = await details(id, it) else { return nil }
        // compressed copies in Photos that belong to this photo but are not needed any more (left by an earlier Free Up)
        if !it.copies.isEmpty {
            let lids = it.copies
            let bytes = await Task.detached(priority: .utility) { () -> Int64 in
                var n: Int64 = 0
                PHAsset.fetchAssets(withLocalIdentifiers: lids, options: PhotoIndex.fetchOptions(hidden: true))
                    .enumerateObjects { a, _, _ in n += FreeUp.size(of: a) }
                return n
            }.value
            info.note = String(localized: "An extra compressed copy is in your Photos library (\(text(bytes))).")
            if bytes == 0 { info.note = String(localized: "An extra compressed copy is in your Photos library.") }
        }
        return info
    }

    private static func details(_ id: String, _ it: CatalogItem) async -> Info? {
        let original = String(localized: "Original")
        switch it.source {
        case .local(let lid):
            let a = MediaSource.shared.phAsset(id)
            let bytes = await FreeUp.sizes(of: [a].compactMap { $0 })[lid]
            let record = Ledger.shared.record(local: lid)
            var drime = Place(symbol: "icloud", title: text(bytes), detail: original)
            if let p = BackupEngine.shared.uploading[lid] {
                drime.original = false; drime.mark = .sending(p)
                drime.title = percent(p); drime.detail = String(localized: "Uploading")
            } else if let a, record != nil, BackupEngine.shared.currentVersionBackedUp(a) {
                drime.mark = .safe
            } else if record == nil, BackupEngine.shared.leftOut.contains(lid) {
                drime.original = false   // by choice: nothing is missing
                drime.title = String(localized: "Left Out"); drime.detail = String(localized: "Not in your backup")
            } else {
                drime.original = record != nil; drime.mark = .missing
                drime.title = record != nil ? String(localized: "Edited") : String(localized: "Not Yet")
                drime.detail = record != nil ? String(localized: "Edit not backed up") : String(localized: "Not backed up")
            }
            return Info(phone: Place(symbol: "iphone", title: text(bytes), detail: original), drime: drime)

        case .freed(let lid):
            let r = Ledger.shared.record(local: lid)
            let phone = it.standIn != nil
                ? Place(symbol: "iphone", original: false, title: text(r?.standInSize), detail: String(localized: "Compressed Copy"))
                : previews(id)
            return Info(phone: phone, drime: Place(symbol: "icloud", mark: .safe, title: text(r?.size ?? it.size), detail: original))

        case .cloud:
            return Info(phone: previews(id), drime: Place(symbol: "icloud", mark: .safe, title: text(it.size), detail: original))
        }
    }

    /// What the app itself keeps of a photo whose original is in Drime
    private static func previews(_ id: String) -> Place {
        let s = OfflineStore.shared
        let large = s.size(.preview, id).map(Int64.init), small = s.size(.thumbnail, id).map(Int64.init)
        var p = Place(symbol: "iphone", original: false, title: text((large ?? 0) + (small ?? 0)), detail: String(localized: "Previews"))
        switch (large, small) {
        case (let l?, let s?): p.more = String(localized: "Large \(text(l)) · Small \(text(s))")
        case (_?, nil): p.detail = String(localized: "Large Preview")
        case (nil, _?): p.detail = String(localized: "Small Preview")
        case (nil, nil): p.title = String(localized: "Nothing Stored"); p.detail = String(localized: "Loads from Drime")
        }
        return p
    }
}
