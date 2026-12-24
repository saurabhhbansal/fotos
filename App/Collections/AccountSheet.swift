import SwiftUI
import PhotosUI

/// The account picture, like Apple's: a chosen photo, else a monogram – the first letter of the Drime e-mail on the
/// system's grey monogram gradient (as Contacts draws people without a photo).
struct AccountAvatar: View {
    let name: String
    var size: CGFloat = 44
    @AppStorage(AccountPhoto.key) private var photo: Data = Data()

    private var initial: String {
        let source = DrimeAccountStore.account?.email ?? name
        return String(source.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
    }

    var body: some View {
        Group {
            if !photo.isEmpty, let img = UIImage(data: photo) {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                LinearGradient(colors: [Color(white: 0.64), Color(white: 0.44)], startPoint: .top, endPoint: .bottom)
                    .overlay {
                        Text(initial).font(.system(size: size * 0.42, weight: .medium, design: .rounded)).foregroundStyle(.white)
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(.circle)
        .accessibilityHidden(true)
    }
}

/// The picture chosen in the account sheet (small JPEG; only on this iPhone).
enum AccountPhoto {
    static let key = "account.photo"
}

/// The space the library's photos and videos take in Drime (originals, Live Photo motion and edits in "Camera uploads",
/// as of the last listing) – not the whole Drime account.
enum PhotoStorage {
    static func text(_ c: LibraryCounts) -> String {
        c.drimeFiles > 0 ? size(c.drimeBytes) : "–"
    }
    /// Counted like Drime does (1 TB = 1024 GB), so that a plan has the size it was sold with
    static func size(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .binary) }
}

/// Like the account sheet in Photos (tap on the avatar): large detent only, no title, a floating glass ✕, a header with
/// the avatar, the name and "N Photos, M Videos". Below it one row per subject, each with how it stands; every setting has
/// exactly one place, and an ⓘ where its name doesn't say enough.
struct AccountSheet: View {
    let name: String
    /// Reloads Collections and the timeline
    let refresh: () async -> Void
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @Environment(\.dismiss) private var dismiss
    @State private var index = PhotoIndex.shared
    @State private var engine = BackupEngine.shared
    @State private var drime = DrimeConnection.shared
    @State private var indexer = VisionIndexer.shared
    @State private var optimize = OptimizeStorage.shared
    @State private var photoItem: PhotosPickerItem?

    private var displayName: String { name.isEmpty ? app.userName : name }

    var body: some View {
        NavigationStack {
            List {
                Section { header }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                Section {
                    NavigationLink { BackupPage() } label: { LabeledContent("Backup", value: engine.shortState) }
                        .accessibilityIdentifier("account.backup")
                    NavigationLink { StoragePage() } label: { LabeledContent("Storage", value: storage) }
                        .accessibilityIdentifier("account.storage")
                    NavigationLink { SearchAnalysisPage() } label: { LabeledContent("Search & People", value: indexer.shortState) }
                        .accessibilityIdentifier("account.search")
                    NavigationLink("Shared Albums") { SharedLibraryView() }
                        .accessibilityIdentifier("account.shared")
                    AgentRow()
                }
                ViewOptionsSection()
                Section {
                    if drime.connected || drime.needsReconnect {
                        NavigationLink("Drime Account") { DrimePage(refresh: refresh) }
                            .accessibilityIdentifier("account.drime")
                    }
                    NavigationLink("What’s New") { WhatsNewPage() }
                        .accessibilityIdentifier("account.news")
                    HStack {
                        ShareLink(item: PerfLog.url, preview: SharePreview("Performance Log")) { Text("Share Performance Log") }
                            .buttonStyle(.borderless).accessibilityIdentifier("account.log")
                        InfoButton(topic: .log)
                        Spacer(minLength: 0)
                    }
                } footer: {
                    Text(verbatim: "Fotos \(AppInfo.version)")   // installierte Version (GitHub-Issue #12)
                }
                SupportSection()
            }
            .listStyle(.insetGrouped)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() } }
            }
        }
        .presentationDetents([.large])
        .task { await engine.refreshPending(); indexer.refreshCounts() }
    }

    private var storage: String {
        optimize.auto && !optimize.ready.isEmpty ? "\(ByteCountFormatter.string(fromByteCount: optimize.readyBytes, countStyle: .file)) to Free Up" : ""
    }

    /// Avatar ≈ 90 pt, name 28 pt bold, counts 15 pt semibold, centred.
    private var header: some View {
        VStack(spacing: 0) {
            // tap the picture to choose one from Photos, like the Apple ID picture
            PhotosPicker(selection: $photoItem, matching: .images) { AccountAvatar(name: displayName, size: 90) }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Choose Photo"))
                .onChange(of: photoItem) { _, item in
                    Task {
                        guard let item, let d = try? await item.loadTransferable(type: Data.self),
                              let src = CGImageSourceCreateWithData(d as CFData, nil),
                              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                                    kCGImageSourceCreateThumbnailWithTransform: true,
                                                                                    kCGImageSourceThumbnailMaxPixelSize: 360] as CFDictionary),
                              let jpg = UIImage(cgImage: cg).jpegData(compressionQuality: 0.85) else { return }
                        UserDefaults.standard.set(jpg, forKey: AccountPhoto.key)
                    }
                }
            if !(UserDefaults.standard.data(forKey: AccountPhoto.key) ?? Data()).isEmpty {
                Button(String(localized: "Remove Photo"), role: .destructive) { UserDefaults.standard.removeObject(forKey: AccountPhoto.key) }
                    .font(.footnote).padding(.top, 6)
            }
            Text(displayName).font(.system(size: 28, weight: .bold)).lineLimit(1).minimumScaleFactor(0.6)
                .padding(.top, 14)
            Group {
                if index.ready {
                    let photos = index.counts.photos, videos = index.counts.videos
                    Text(verbatim: (photos == 1 ? String(localized: "1 Photo") : String(localized: "\(photos.formatted()) Photos")) + ", "
                         + (videos == 1 ? String(localized: "1 Video") : String(localized: "\(videos.formatted()) Videos")))
                } else {
                    Text(String(localized: "\(timeline.totalCount.formatted()) Objekte auf deinem Server"))
                }
            }
            .font(.system(size: 15, weight: .semibold))
            .contentTransition(.opacity)
            .padding(.top, 12)
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity)
        .padding(.bottom, 8)
    }
}
