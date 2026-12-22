import SwiftUI
import Photos

/// Info panel: where the item is kept and how much space each version takes – the original, the large preview
/// (full screen) and the small preview (grid) – plus whether it is backed up to Drime.
///
/// - On the iPhone: the original is in Photos; iOS draws both previews from it (nothing extra stored).
/// - Freed (Free Up Space): the original is in Drime; a compressed copy in Photos is the large preview and iOS
///   makes the small one from it.
/// - Only in Drime: the small preview is stored by this app, the large one once the photo was opened (a cache with a limit).
struct StorageCard: View {
    let asset: Asset
    @State private var info: Info?
    @State private var engine = BackupEngine.shared

    struct Row: Hashable {
        var title: String
        var detail: String
        var size: Int64?
    }
    struct Info {
        var backup: (icon: String, text: String, tint: Color)
        var rows: [Row]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let info {
                HStack(spacing: 10) {
                    Image(systemName: info.backup.icon).font(.system(size: 17)).foregroundStyle(info.backup.tint)
                    Text(info.backup.text).font(.system(size: 15, weight: .semibold))
                    Spacer()
                }
                .padding(14)
                ForEach(info.rows, id: \.self) { r in
                    Divider().padding(.leading, 14)
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.title).font(.system(size: 15))
                            Text(r.detail).font(.system(size: 13)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        // 0 = made on the fly, nothing stored; nil = not stored yet
                        Text(r.size.map { $0 == 0 ? String(localized: "None") : ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "–")
                            .font(.system(size: 15)).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .padding(.horizontal, 14).padding(.vertical, 11)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity).padding(14)
            }
        }
        .background(Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255))   // the info cards' grey
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .task(id: "\(asset.id)-\(engine.uploading.count)-\(Ledger.shared.revision)") { info = await Self.load(asset.id) }
    }

    static func load(_ id: String) async -> Info? {
        if PhotoIndex.shared.isShared(id) {   // not part of the library, so there is no backup state to show
            return Info(backup: ("person.2.fill", String(localized: "In a shared album, not in your library"), .secondary), rows: [])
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
            info.rows.append(Row(title: String(localized: "Extra compressed copy"),
                                 detail: String(localized: "In your Photos library, shown as this photo here"), size: bytes))
        }
        return info
    }

    private static func details(_ id: String, _ it: CatalogItem) async -> Info? {
        let original = String(localized: "Original")
        let large = String(localized: "Large preview")
        let small = String(localized: "Small preview")
        switch it.source {
        case .local(let lid):
            let a = MediaSource.shared.phAsset(id)
            let bytes = await Task.detached(priority: .utility) { a.map { FreeUp.size(of: $0) } }.value
            let record = Ledger.shared.record(local: lid)
            let backup: (String, String, Color)
            if let p = BackupEngine.shared.uploading[lid] {
                backup = ("arrow.up.circle", String(localized: "Uploading to Drime … \(Int(p * 100)) %"), .blue)
            } else if let a, record != nil, BackupEngine.shared.currentVersionBackedUp(a) {
                backup = ("checkmark.icloud", String(localized: "Backed up to Drime"), .green)
            } else if record != nil {
                backup = ("arrow.triangle.2.circlepath.icloud", String(localized: "Edited – new version not backed up yet"), .orange)
            } else {
                backup = ("icloud.slash", String(localized: "Not backed up to Drime yet"), .orange)
            }
            var rows = [Row(title: original, detail: record != nil ? String(localized: "On this iPhone and in Drime")
                                                                     : String(localized: "On this iPhone"), size: bytes)]
            rows.append(Row(title: large, detail: String(localized: "Made from the original on this iPhone – nothing extra stored"), size: 0))
            rows.append(Row(title: small, detail: String(localized: "Made from the original on this iPhone – nothing extra stored"), size: 0))
            return Info(backup: backup, rows: rows)

        case .freed(let lid):
            let r = Ledger.shared.record(local: lid)
            var rows = [Row(title: original, detail: String(localized: "In Drime only (removed from this iPhone by Free Up Space)"),
                            size: r?.size ?? it.size)]
            if it.standIn != nil {
                rows.append(Row(title: large, detail: String(localized: "Compressed copy in your Photos library – works offline"),
                                size: r?.standInSize))
                rows.append(Row(title: small, detail: String(localized: "Made from the compressed copy – nothing extra stored"), size: 0))
            } else {
                rows += storedPreviews(id, large: large, small: small)
            }
            return Info(backup: ("checkmark.icloud", String(localized: "In Drime, checked byte for byte"), .green), rows: rows)

        case .cloud:
            var rows = [Row(title: original, detail: String(localized: "In Drime only"), size: it.size)]
            rows += storedPreviews(id, large: large, small: small)
            return Info(backup: ("checkmark.icloud", String(localized: "In Drime"), .green), rows: rows)
        }
    }

    private static func storedPreviews(_ id: String, large: String, small: String) -> [Row] {
        let s = OfflineStore.shared
        let l = s.size(.preview, id), t = s.size(.thumbnail, id)
        let off = !LargePreviews.stored   // Settings: no large previews
        return [
            Row(title: large, detail: l != nil ? String(localized: "Stored on this iPhone – works offline")
                                               : off ? String(localized: "Not stored – turned off in Settings")
                                                     : String(localized: "Not stored – saved when you open the photo"), size: l.map(Int64.init)),
            Row(title: small, detail: t != nil ? String(localized: "Stored on this iPhone")
                                               : String(localized: "Not stored yet – downloads on Wi-Fi"), size: t.map(Int64.init)),
        ]
    }
}
