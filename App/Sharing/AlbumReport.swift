import SwiftUI

/// Something of other people in a shared album that somebody reports, and whose it is
struct ReportSubject: Identifiable, Equatable {
    enum What: Equatable { case photos([Int64]), comment(TalkComment), person }
    let what: What
    let folder: Int64
    let album: String
    let person: Int64?
    let name: String?

    var id: String {
        switch what {
        case .photos(let l): "photos\(l)"; case .comment(let c): "comment\(c.id)"; case .person: "person\(person ?? 0)"
        }
    }

    /// Photos of one shared album that somebody else put there; nil if one of them is the owner's own
    @MainActor static func photos(_ items: [String]) -> ReportSubject? {
        let places = items.compactMap { SharedAlbums.shared.place(of: $0) }
        guard let a = places.first?.album, places.count == items.count, places.allSatisfy({ $0.album.folderID == a.folderID }) else { return nil }
        let chosen = Set(places.map(\.entry)), rows = a.rows.filter { chosen.contains($0.file.id) }
        guard !rows.contains(where: { $0.writer == nil ? a.mine : $0.writer == AlbumTalk.me }) else { return nil }
        let writers = Set(rows.map { $0.writer ?? a.ownerID }), one = writers.count == 1 ? writers.first ?? nil : nil
        return ReportSubject(what: .photos(chosen.sorted()), folder: a.folderID, album: a.name, person: one,
                             name: one.map { SharedActivityList.name(of: $0, in: a, else: rows.lazy.compactMap(\.writerName).first) })
    }
    @MainActor static func comment(_ c: TalkComment, in a: SharedAlbums.Album) -> ReportSubject {
        ReportSubject(what: .comment(c), folder: a.folderID, album: a.name, person: c.user, name: SharedActivityList.name(of: c.user, in: a, else: c.name))
    }
    static func owner(of a: SharedAlbums.Album) -> ReportSubject {
        ReportSubject(what: .person, folder: a.folderID, album: a.name, person: a.ownerID, name: a.owner)
    }
    static func person(_ p: SharedAlbums.Person, in a: SharedAlbums.Album) -> ReportSubject {
        ReportSubject(what: .person, folder: a.folderID, album: a.name, person: p.userID, name: p.name ?? p.email)
    }

    /// Hides it on all of the owner's devices. A person without a number at Drime can't be blocked: then the album goes.
    @MainActor func hide(block: Bool) {
        var all: [(kind: GuardList.Kind, id: Int64, name: String?)] = []
        switch what {
        case .photos(let l): all = l.map { (.photo, $0, album) }
        case .comment(let c): all = [(.comment, c.id, String(c.text.prefix(80)))]
        case .person: if person == nil { all = [(.album, folder, album)] }
        }
        if block, let person { all.append((.person, person, name)) }
        AlbumGuard.shared.set(all, hidden: true)
    }
}

/// Why, and whether the person is blocked too. Hidden at once; then a prepared mail opens that the person sends themselves.
struct ReportSheet: View {
    let subject: ReportSubject
    /// after it was hidden
    var done: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var reason: String?
    @State private var block: Bool

    init(subject: ReportSubject, done: @escaping () -> Void = {}) {
        self.subject = subject; self.done = done
        _block = State(initialValue: subject.what == .person)
    }

    static let reasons = ["Nudity or sexual content", "Child endangerment", "Violence or threats", "Harassment or hate", "Spam or fraud", "Something else"]
    static let drime = "https://drime.cloud/contact-us"

    var body: some View {
        NavigationStack {
            List {
                Section("Reason") {
                    ForEach(Self.reasons, id: \.self) { r in
                        Button { reason = r } label: {
                            HStack {
                                Text(r).foregroundStyle(Color.primary)
                                Spacer()
                                if reason == r { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.blue) }
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(reason == r ? .isSelected : [])
                    }
                }
                if subject.person != nil, let name = subject.name {
                    Section { Toggle("Block \(name)", isOn: $block).accessibilityIdentifier("report.block") } footer: {
                        Text("Their albums, photos, likes and comments are hidden on all your devices. They are not told.")
                    }
                }
                Section {
                    if let u = URL(string: Self.drime) { Link("Report to Drime", destination: u) }
                } footer: {
                    Text("Report hides it for you at once and opens a mail to the developer of Fotos, for you to send. The albums are kept by Drime, so you can report there as well.")
                }
            }
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Report", action: send).bold().disabled(reason == nil).accessibilityIdentifier("report.send")
                }
            }
        }
        .presentationDetents([.large])
    }

    private var title: String {
        switch subject.what {
        case .photos(let l): l.count == 1 ? "Report Photo" : "Report \(l.count) Photos"
        case .comment: "Report Comment"
        case .person: "Report Person"
        }
    }

    private func send() {
        guard let reason else { return }
        let text = Self.mail(subject, reason: reason)
        subject.hide(block: block)
        Haptics.success()
        dismiss()
        done()
        guard !SharedAlbums.shared.isSample else { return }
        Contact.write(subject: "Report: \(reason)", text: text)
    }

    /// What the developer has to know. The person sees it before it is sent.
    static func mail(_ s: ReportSubject, reason: String) -> String {
        var l = ["Reason: \(reason)", "Album: \(s.album) (\(s.folder))"]
        switch s.what {
        case .photos(let ids): l.append("Photo: \(ids.prefix(50).map(String.init).joined(separator: ", "))")
        case .comment(let c): l += ["Photo: \(c.entry)", "Comment \(c.id): \(c.text.prefix(500))"]
        case .person: break
        }
        if let n = s.name { l.append("Person: \(n)" + (s.person.map { " (\($0))" } ?? "")) }
        return l.joined(separator: "\n") + "\n\nWhat happened:\n"
    }
}

/// Mails to the developer
@MainActor
enum Contact {
    static let mail = "hello@saurabhbansal.dev"

    static func url(subject: String = "", text: String = "") -> URL? {
        var ok = CharacterSet.alphanumerics; ok.insert(charactersIn: "-._~")
        let parts = [("subject", subject), ("body", text)].filter { !$0.1.isEmpty }.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: ok) ?? "")" }
        return URL(string: "mailto:\(mail)" + (parts.isEmpty ? "" : "?" + parts.joined(separator: "&")))
    }

    /// Without a mail app the text goes to the clipboard and the address is said.
    static func write(subject: String = "", text: String = "") {
        guard let u = url(subject: subject, text: text) else { return }
        Task {
            // the sheet it came from closes first
            try? await Task.sleep(for: .milliseconds(400))
            if await UIApplication.shared.open(u) { return }
            UIPasteboard.general.string = text.isEmpty ? mail : text
            SharedAlbumActions.tell("Write to \(mail)", text.isEmpty ? "There is no mail app on this device. The address was copied." : "There is no mail app on this device. The report was copied, so you can paste it into a mail.")
        }
    }
}

// MARK: - Invitations

/// Albums other people shared with this account, before anything of them is shown: who it is comes first.
struct SharedInvitations: View {
    @State private var report: ReportSubject?
    @State private var blocking: SharedAlbums.Album?

    var body: some View {
        let list = SharedAlbums.shared.invitations
        VStack(spacing: 12) {
            ForEach(list) { a in
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        InitialsCircle(name: a.owner ?? "", size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(a.owner ?? "Another Drime account") invites you to “\(a.name)”").font(.system(size: 16, weight: .semibold))
                            if let e = a.ownerEmail, !e.isEmpty, e != a.owner { Text(verbatim: e).font(.system(size: 13)).foregroundStyle(.secondary) }
                        }
                        Spacer(minLength: 0)
                        Menu {
                            Button("Hide Album", systemImage: "eye.slash") { AlbumGuard.shared.set([(.album, a.folderID, a.name)], hidden: true) }
                            if a.ownerID != nil { Button("Block Person…", systemImage: "hand.raised", role: .destructive) { blocking = a } }
                            Button("Report…", systemImage: "exclamationmark.bubble", role: .destructive) { report = .owner(of: a) }
                        } label: { Image(systemName: "ellipsis").frame(width: 40, height: 40).contentShape(.rect) }
                            .accessibilityLabel("More").accessibilityIdentifier("invitation.more")
                    }
                    Button {
                        Haptics.success()
                        AlbumGuard.shared.set([(.album, a.folderID, a.name)], hidden: false)
                    } label: { Text("Show Album").fontWeight(.semibold).frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.regular)
                        .accessibilityIdentifier("invitation.show")
                }
                .padding(14)
                .background(Color.appFill, in: .rect(cornerRadius: 18))
            }
        }
        .sheet(item: $report) { ReportSheet(subject: $0) }
        .blocksPerson(blocking.flatMap { a in a.ownerID.map { ($0, a.owner ?? a.name) } }) { blocking = nil }
    }
}

/// In the row of shared albums: somebody invites
struct InvitationCard: View {
    let album: SharedAlbums.Album
    @Environment(\.cardSide) private var side
    var body: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.appFill)
            .frame(width: side, height: side)
            .overlay { Image(systemName: "envelope.badge").font(.system(size: 28, weight: .medium)).foregroundStyle(.blue) }
            .overlay(alignment: .bottomLeading) {
                Text("\(album.owner ?? "Someone") invites you").font(.system(size: 13, weight: .medium)).lineLimit(2)
                    .foregroundStyle(Color.primary).multilineTextAlignment(.leading).padding(10)
            }
            .accessibilityElement(children: .combine)
    }
}

extension View {
    /// The question before somebody is blocked
    func blocksPerson(_ who: (id: Int64, name: String)?, end: @escaping () -> Void) -> some View {
        alert("Block \(who?.name ?? "")?", isPresented: Binding(get: { who != nil }, set: { if !$0 { end() } })) {
            Button("Cancel", role: .cancel) {}
            Button("Block", role: .destructive) { if let who { AlbumGuard.shared.set([(.person, who.id, who.name)], hidden: true) } }
        } message: {
            Text("Their albums, photos, likes and comments are hidden on all your devices. They are not told, and keep the access you gave them to your albums.")
        }
    }
}

/// Everything that is hidden, to show it again
struct HiddenSharedPage: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            section("Blocked People", .person)
            section("Hidden Albums", .album)
            section("Hidden Photos", .photo)
            section("Hidden Comments", .comment)
        }
        .overlay { if AlbumGuard.shared.isEmpty { ContentUnavailableView("Nothing Hidden", systemImage: "hand.raised") } }
        .navigationTitle("Blocked and Hidden").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() } } }
    }

    @ViewBuilder private func section(_ title: String, _ kind: GuardList.Kind) -> some View {
        let l = AlbumGuard.shared.list.entries.filter { $0.kind == kind.rawValue && $0.hidden }.sorted { $0.at > $1.at }
        if !l.isEmpty {
            Section(title) {
                ForEach(l, id: \.id) { e in
                    HStack {
                        Text(verbatim: kind == .photo ? "Photo in “\(e.name ?? "")”" : e.name ?? "No Name").lineLimit(2)
                        Spacer()
                        Button(kind == .person ? "Unblock" : "Show") { AlbumGuard.shared.set([(kind, e.id, e.name)], hidden: false) }
                            .buttonStyle(.borderless).accessibilityIdentifier("hidden.show")
                    }
                }
            }
        }
    }
}
