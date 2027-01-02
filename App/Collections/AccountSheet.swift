import SwiftUI
import PhotosUI

/// The account picture, like Apple's: a chosen photo, else a monogram – the first letter of the Drime e-mail on the
/// system's grey monogram gradient (as Contacts draws people without a photo) – or a person without an account.
struct AccountAvatar: View {
    var size: CGFloat = 44
    @AppStorage(AccountPhoto.key) private var photo: Data = Data()

    /// The first letter of the account's address; empty without an account
    private var initial: String { String((DrimeConnection.shared.email ?? "").prefix(1)).uppercased() }

    var body: some View {
        Group {
            if !photo.isEmpty, let img = UIImage(data: photo) {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                LinearGradient(colors: [Color(white: 0.64), Color(white: 0.44)], startPoint: .top, endPoint: .bottom)
                    .overlay {
                        Group {
                            if initial.isEmpty { Image(systemName: "person.fill") } else { Text(verbatim: initial) }
                        }
                        .font(.system(size: size * 0.42, weight: .medium, design: .rounded)).foregroundStyle(.white)
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(.circle)
        .accessibilityHidden(true)
    }
}

#if !APPSTORE
/// A newer version is there: a small mark on the profile picture, like the count on an app
struct UpdateMark: View {
    @State private var update = UpdateCheck.shared
    var body: some View {
        if update.newer != nil {
            Image(systemName: "arrow.down.circle.fill").font(.system(size: 18, weight: .bold))
                .symbolRenderingMode(.palette).foregroundStyle(.white, .red)
                .background(Circle().fill(Color(.systemBackground)).padding(-1.5))
                .offset(x: 3, y: -3)
                .accessibilityHidden(true)
        }
    }
}
#endif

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
/// the avatar, the name and "N Photos, M Videos". The Drime account stands under the name. Below it three cards: what the app
/// does with the library, how it is set up, and the app itself. Every setting has exactly one place, and an ⓘ where its name
/// doesn't say enough.
struct AccountSheet: View {
    @AppStorage(AccountPhoto.key) private var photo = Data()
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
    @State private var inbox = ShareInboxSender.shared
    @State private var photoItem: PhotosPickerItem?
    @State private var refreshing = false

    private var displayName: String { AccountName.current }

    var body: some View {
        NavigationStack {
            List {
                Section { header }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                #if !APPSTORE
                UpdateBanner()
                #endif
                library
                setUp
                if inbox.waiting > 0 { Section { LabeledContent("Shared Items Waiting", value: inbox.waiting.formatted()) } }
                Section {
                    NavigationLink { AboutPage() } label: { MenuLabel("About Fotos", "info.circle") }.accessibilityIdentifier("account.about")
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(20)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() } }
            }
        }
        .presentationDetents([.large])
        .task { inbox.count(); await engine.refreshPending(); indexer.refreshCounts() }
    }

    private var library: some View {
        Section {
            NavigationLink { BackupPage() } label: { MenuLabel("Backup", "arrow.triangle.2.circlepath", engine.shortState) }
                .accessibilityIdentifier("account.backup")
            NavigationLink { StoragePage() } label: { MenuLabel("Storage", "internaldrive", storage) }
                .accessibilityIdentifier("account.storage")
            NavigationLink { SearchAnalysisPage() } label: { MenuLabel("Search & People", "magnifyingglass", indexer.shortState) }
                .accessibilityIdentifier("account.search")
            AgentRow()
        }
    }

    private var setUp: some View {
        Section {
            NavigationLink { CloudsPage { dismiss() } } label: { MenuLabel("Cloud", "cloud", cloud) }
                .accessibilityIdentifier("account.cloud")
            NavigationLink { ViewOptionsPage() } label: { MenuLabel("View Options", "eye") }
                .accessibilityIdentifier("account.view")
            if drime.connected || RestoreOriginals.shared.active || RestoreOriginals.isSample {
                NavigationLink { RestorePage() } label: {
                    MenuLabel("Restore Originals", "arrow.down.circle", RestoreOriginals.shared.active ? "In Progress" : "")
                }
                .accessibilityIdentifier("account.restore")
            }
            if MoveArchive.mayImport {
                NavigationLink { MoveImportPage() } label: { MenuLabel("Import from the Other Fotos App", "square.and.arrow.down") }
                    .accessibilityIdentifier("account.import")
            }
            if MovePage.offered {
                NavigationLink { MovePage() } label: { MenuLabel("Move to the New App", "arrow.right.circle") }
                    .accessibilityIdentifier("account.move")
            }
        }
    }

    private var cloud: String {
        if drime.needsReconnect { return "Sign In Again" }
        return drime.shownAsConnected ? CloudProvider.drime.name : "Not Connected"
    }

    private var storage: String {
        optimize.auto && !optimize.ready.isEmpty ? "\(ByteCountFormatter.string(fromByteCount: optimize.readyBytes, countStyle: .file)) to Free Up" : ""
    }

    /// Avatar ≈ 90 pt, name 28 pt bold, counts 15 pt semibold, centred.
    private var header: some View {
        VStack(spacing: 0) {
            // tap the picture to choose one from Photos, like the Apple ID picture
            PhotosPicker(selection: $photoItem, matching: .images) { AccountAvatar(size: 90) }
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
            if !photo.isEmpty {
                Button(String(localized: "Remove Photo"), role: .destructive) { UserDefaults.standard.removeObject(forKey: AccountPhoto.key) }
                    .font(.footnote).padding(.top, 6)
            }
            Text(displayName).font(.system(size: 28, weight: .bold)).lineLimit(1).minimumScaleFactor(0.6)
                .padding(.top, 14)
            if let email = drime.email { account(email) }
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

    /// The Drime account, and beside it the button that looks for what is new there. The address stays in the middle.
    private func account(_ email: String) -> some View {
        HStack(spacing: 2) {
            Color.clear.frame(width: 32, height: 1)
            Text(verbatim: email).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            Button {
                guard !refreshing else { return }
                Haptics.selection()
                refreshing = true
                Task { await refresh(); refreshing = false }
            } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 14, weight: .semibold))
                    .symbolEffect(.rotate, options: .repeat(.continuous), isActive: refreshing)
                    .frame(width: 32, height: 32).contentShape(.circle)
            }
            .buttonStyle(.borderless)
            .padding(.vertical, -6)
            .accessibilityLabel("Refresh Library").accessibilityIdentifier("account.refresh")
        }
        .padding(.top, 5).padding(.horizontal, 20)
    }
}

/// What the account is called where a name stands: Drime's name for it
@MainActor
enum AccountName {
    static var current: String {
        let name = DrimeConnection.shared.account?.displayName?.trimmingCharacters(in: .whitespaces) ?? ""
        return DrimeConnection.shared.email != nil && !name.isEmpty ? name : "Your Library"
    }
}

/// A row of the menu: a symbol, the subject, and how it stands
struct MenuLabel: View {
    let title: LocalizedStringKey
    let symbol: String
    var value = ""

    init(_ title: LocalizedStringKey, _ symbol: String, _ value: String = "") {
        self.title = title; self.symbol = symbol; self.value = value
    }

    var body: some View {
        LabeledContent {
            if !value.isEmpty { Text(verbatim: value) }
        } label: {
            Label { Text(title) } icon: { Image(systemName: symbol).foregroundStyle(.tint) }
        }
    }
}
