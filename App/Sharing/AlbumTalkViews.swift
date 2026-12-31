import SwiftUI

/// The heart in a speech bubble at the top of an album's activity
struct UpdatesSymbol: View {
    var body: some View {
        Image(systemName: "bubble").overlay { Image(systemName: "heart.fill").font(.system(size: 8)).offset(y: -1.5) }
    }
}

/// Initials in a grey circle
struct InitialsCircle: View {
    let name: String
    var size: CGFloat = 36
    var body: some View {
        let text = OwnerBadge.initials(name == "You" ? DrimeConnection.shared.account?.email ?? "" : name)
        Circle().fill(LinearGradient(colors: [Color(white: 0.66), Color(white: 0.5)], startPoint: .top, endPoint: .bottom))
            .overlay {
                if text.isEmpty { Image(systemName: "person.fill").font(.system(size: size * 0.42)) }
                else { Text(text).font(.system(size: size * 0.39, weight: .semibold)) }
            }
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// The thumb, with how many people like it. Drime is told; what it refuses is taken back and said.
struct LikeButton: View {
    let entries: [Int64]
    let folder: Int64
    let size: CGSize
    @Environment(AppModel.self) private var app

    var body: some View {
        let talk = AlbumTalk.shared
        let on = talk.liked(entries, in: folder), n = talk.likes(entries, in: folder)
        Button {
            Haptics.light()
            Task { do { try await talk.like(!on, entries, in: folder) } catch { Haptics.error(); app.toast(SharingError.text(error)) } }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: on ? "hand.thumbsup.fill" : "hand.thumbsup").contentTransition(.symbolEffect(.replace))
                if n > 0 { Text(n.formatted()).font(.system(size: 15, weight: .semibold)).monospacedDigit() }
            }
            .padding(.horizontal, n > 0 ? 10 : 0)
            .frame(minWidth: size.width, minHeight: size.height).contentShape(.rect)
        }
        .disabled(!talk.busy.isDisjoint(with: entries))
        .accessibilityLabel(on ? "Unlike" : "Like").accessibilityValue(n == 1 ? "1 like" : "\(n) likes")
        .accessibilityIdentifier("talk.like")
    }
}

struct CommentsButton: View {
    let entry: Int64
    let folder: Int64
    let size: CGSize
    let open: () -> Void

    var body: some View {
        let n = AlbumTalk.shared.comments(entry, in: folder).count
        Button(action: open) {
            HStack(spacing: 5) {
                Image(systemName: "bubble")
                if n > 0 { Text(n.formatted()).font(.system(size: 15, weight: .semibold)).monospacedDigit() }
            }
            .padding(.horizontal, n > 0 ? 10 : 0)
            .frame(minWidth: size.width, minHeight: size.height).contentShape(.rect)
        }
        .accessibilityLabel("Comments").accessibilityValue(n == 1 ? "1 comment" : "\(n) comments")
        .accessibilityIdentifier("talk.comments")
    }
}

/// Below a post: thumb, comments of a single photo, "…"
struct PostActions: View {
    let event: SharedActivityList.Event
    let comment: (CommentsPlace) -> Void
    @Environment(AppModel.self) private var app

    var body: some View {
        if let folder = SharedAlbums.shared.album(event.album.id)?.folderID {
            let entries = event.items.compactMap(SharedAlbums.entry)
            HStack(spacing: 4) {
                LikeButton(entries: entries, folder: folder, size: CGSize(width: 44, height: 40))
                if entries.count == 1 {
                    CommentsButton(entry: entries[0], folder: folder, size: CGSize(width: 44, height: 40)) { comment(CommentsPlace(entry: entries[0], folder: folder)) }
                }
                Menu {
                    let ids = event.items
                    Button("Save to Library", systemImage: "square.and.arrow.down") { Task { await SharedItems.save(ids, app: app) } }
                    if let s = ReportSubject.photos(ids) {
                        Section {
                            Button("Report…", systemImage: "exclamationmark.bubble", role: .destructive) { app.sheet = .report(s, done: {}) }
                                .accessibilityIdentifier("post.report")
                        }
                    }
                } label: { Image(systemName: "ellipsis").frame(width: 44, height: 40).contentShape(.rect) }
                    .accessibilityLabel("More").accessibilityIdentifier("post.more")
                Spacer(minLength: 0)
            }
            .font(.system(size: 19))
            .foregroundStyle(Color.primary)
            .buttonStyle(.plain)
            .padding(.leading, -8)
        }
    }
}

// MARK: - Updates

/// Who liked and commented what in an album, newest first
struct SharedAlbumUpdates: View {
    let album: AlbumRef
    @Environment(AppModel.self) private var app

    var body: some View {
        let shared = SharedAlbums.shared.album(album.id)
        let list = shared.map(AlbumTalk.shared.updates) ?? []
        ScrollView {
            if let shared {
                LinedRows { ForEach(list) { row($0, shared) } }
                    .frame(maxWidth: 600).frame(maxWidth: .infinity)
                    .padding(.horizontal, 16).padding(.bottom, 90)
            }
        }
        .background(Color.appBackground)
        .overlay {
            if list.isEmpty {
                ContentUnavailableView("No Updates", systemImage: "hand.thumbsup", description: Text("Likes and comments on photos in this album appear here."))
            }
        }
        .navigationTitle(shared?.name ?? album.name)
        .navigationSubtitle("Updates")
        .navigationBarTitleDisplayMode(.inline)
        .task { await AlbumTalk.shared.refresh(album.id) }
        .refreshable { await AlbumTalk.shared.refresh(album.id, force: true) }
    }

    private func row(_ u: TalkRules.Update, _ a: SharedAlbums.Album) -> some View {
        let assets = u.entries.compactMap { PhotoIndex.shared.anyItem(SharedAlbums.itemID($0))?.asset }
        let who = SharedActivityList.name(of: u.user, in: a, else: u.name)
        return Button { if !assets.isEmpty { app.open(assets, at: 0) } } label: {
            HStack(spacing: 12) {
                InitialsCircle(name: who)
                VStack(alignment: .leading, spacing: 2) {
                    (Text(who).fontWeight(.semibold) + Text(" \(Self.did(u, assets))")).font(.system(size: 15)).lineLimit(4)
                    Text(u.at, format: .relative(presentation: .named)).font(.system(size: 13)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Color.appFill.frame(width: 56, height: 56)
                    .overlay { if let first = assets.first { AssetThumb(id: first.id) } }
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        if u.text == nil {
                            Image(systemName: "hand.thumbsup.fill").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                                .frame(width: 22, height: 22).background(.blue, in: .circle)
                                .overlay { Circle().stroke(Color.appBackground, lineWidth: 2) }
                                .offset(x: 6, y: 6)
                        }
                    }
                    .accessibilityHidden(true)
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, 12)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("update.row")
    }

    /// "liked 3 photos", "commented: Nice"
    static func did(_ u: TalkRules.Update, _ assets: [Asset]) -> String {
        if let t = u.text { return "commented: “\(t.count > 200 ? t.prefix(200) + "…" : t)”" }
        let n = u.entries.count, all = assets.count == n
        if all, assets.allSatisfy(\.isVideo) { return n == 1 ? "liked a video" : "liked \(n) videos" }
        if all, assets.allSatisfy(\.isImage) { return n == 1 ? "liked a photo" : "liked \(n) photos" }
        return n == 1 ? "liked 1 item" : "liked \(n) items"
    }
}

// MARK: - Comments

struct CommentsPlace: Identifiable, Hashable {
    let entry: Int64
    let folder: Int64
    var id: Int64 { entry }
}

/// The comments of one photo, with a field to write below them
struct CommentsSheet: View {
    let place: CommentsPlace
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var sending = false
    @State private var problem: String?
    @State private var loading = true
    @State private var report: ReportSubject?
    @FocusState private var writing: Bool

    private var album: SharedAlbums.Album? { SharedAlbums.shared.album(SharedAlbums.albumID(place.folder)) }
    private var empty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        let list = AlbumTalk.shared.comments(place.entry, in: place.folder)
        NavigationStack {
            List {
                ForEach(list) { row($0).listRowSeparator(.hidden).listRowBackground(Color.clear) }
                if let problem { Text(problem).font(.footnote).foregroundStyle(.red).listRowSeparator(.hidden).listRowBackground(Color.clear) }
            }
            .listStyle(.plain)
            .overlay {
                if list.isEmpty {
                    if loading { LoadingIndicator() }
                    else if problem == nil {
                        ContentUnavailableView("No Comments", systemImage: "bubble", description: Text("Everybody in this album can read what you write. Comments are kept in Drime."))
                    }
                }
            }
            .safeAreaInset(edge: .bottom) { field }
            .navigationTitle("Comments").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .sheet(item: $report) { ReportSheet(subject: $0) {} }
        .task {
            do { try await AlbumTalk.shared.reload(place.entry, in: place.folder) } catch { if !Task.isCancelled { problem = SharingError.text(error) } }
            loading = false
        }
    }

    private func row(_ c: TalkComment) -> some View {
        let mine = c.user != nil && c.user == AlbumTalk.me
        let who = album.map { SharedActivityList.name(of: c.user, in: $0, else: c.name) } ?? c.name
        return HStack(alignment: .top, spacing: 10) {
            InitialsCircle(name: who, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(who).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    if let at = c.at { Text(at, format: .relative(presentation: .named)).font(.system(size: 12)).foregroundStyle(.secondary) }
                }
                Text(verbatim: c.text).font(.system(size: 16)).textSelection(.enabled)
            }
            Spacer(minLength: 0)
            Menu {
                if mine {
                    Button("Delete Comment", systemImage: "trash", role: .destructive) { remove(c) }
                } else if let album {
                    Button("Report…", systemImage: "exclamationmark.bubble", role: .destructive) { report = .comment(c, in: album) }
                }
            } label: { Image(systemName: "ellipsis").foregroundStyle(.secondary).frame(width: 36, height: 32).contentShape(.rect) }
                .accessibilityLabel("More").accessibilityIdentifier("comment.more")
        }
    }

    private var field: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Add a Comment", text: $draft, axis: .vertical).lineLimit(1...5)
                .focused($writing)
                .padding(.horizontal, 16).padding(.vertical, 11)
                .glassEffect(.regular, in: .rect(cornerRadius: 22))
                .accessibilityIdentifier("comment.field")
            Button(action: send) {
                Group { if sending { ProgressView() } else { Image(systemName: "arrow.up").font(.system(size: 18, weight: .bold)) } }
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.glassProminent).buttonBorderShape(.circle)
            .disabled(empty || sending)
            .accessibilityLabel("Send").accessibilityIdentifier("comment.send")
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private func send() {
        guard !empty, !sending else { return }
        sending = true; problem = nil
        let text = draft
        Task {
            do { try await AlbumTalk.shared.write(text, on: place.entry, in: place.folder); draft = ""; Haptics.success() }
            catch { problem = SharingError.text(error); Haptics.error() }
            sending = false
        }
    }

    private func remove(_ c: TalkComment) {
        problem = nil
        Task { do { try await AlbumTalk.shared.delete(c, in: place.folder) } catch { problem = SharingError.text(error); Haptics.error() } }
    }
}
