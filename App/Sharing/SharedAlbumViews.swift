import SwiftUI

/// What the album screen can show for an album shared through Drime, or for an iCloud one that can be synced there.
enum SharedAlbumStep: Identifiable, Equatable {
    case add, people, stop, delete, leave, sync, unsync
    case remove([String])
    var id: String {
        switch self {
        case .add: "add"; case .people: "people"; case .stop: "stop"
        case .delete: "delete"; case .leave: "leave"; case .remove: "remove"
        case .sync: "sync"; case .unsync: "unsync"
        }
    }
    var isSheet: Bool { self == .add || self == .people || self == .sync }
}

/// One change to a shared album with the taps and words that belong to its outcome. true = it worked.
@MainActor
enum SharedAlbumActions {
    /// `failed`: the title of an alert that stays, for what must not be missed. A line at the edge is gone after a moment, and it
    /// can't be seen behind a sheet.
    @discardableResult
    static func run(_ app: AppModel, busy: String, done: String?, failed: String? = nil, _ work: @MainActor () async throws -> Void) async -> Bool {
        app.busy = busy
        defer { app.busy = nil }
        do {
            try await work()
            Haptics.success()
            if let done { app.toast(done) }
            return true
        } catch {
            Haptics.error()
            if let failed { tell(failed, SharingError.text(error)) } else { app.toast(SharingError.text(error)) }
            return false
        }
    }

    /// An alert over whatever is on screen: the sheet it is about may be closed by now.
    static func tell(_ title: String, _ text: String) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController
        while let p = top?.presentedViewController, !p.isBeingDismissed { top = p }
        let alert = UIAlertController(title: title, message: text, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default))
        top?.present(alert, animated: true)
    }
    static var linkNotOff: String { String(localized: "The Link Was Not Turned Off") }

    static func add(_ ids: [String], to album: String, app: AppModel) async {
        guard !ids.isEmpty else { return }
        let total = ids.count
        app.busy = String(localized: "Adding …")
        let r = await SharedAlbums.shared.add(ids, to: album) { n in
            if total > 1 { app.busy = String(localized: "Adding \(n + 1) of \(total) …") }
        }
        app.busy = nil
        let missed = r.notBackedUp + r.failed
        if missed == 0 {
            Haptics.success()
            app.toast(r.done == 1 ? String(localized: "1 item added") : String(localized: "\(r.done) items added"))
            return
        }
        if r.done > 0 { Haptics.warning() } else { Haptics.error() }
        var text = String(localized: "\(r.done) of \(total) added.")
        if r.notBackedUp > 0 { text += " " + String(localized: "\(r.notBackedUp) could not be backed up to Drime first.") }
        if let why = r.reason { text += " " + why }
        app.toast(text)
    }
}

// MARK: - Hooks for the album screen

/// Entries for the album's "…" menu; nothing for other albums. As in Photos an own album and one of somebody else have
/// their own: the name, the people and the link of an own one are on the sheet "Manage Shared Album".
/// `SharedAlbumEnd` belongs below it.
struct SharedAlbumMenu: View {
    let id: String
    @Binding var step: SharedAlbumStep?

    var body: some View {
        if let a = SharedAlbums.shared.album(id) {
            Button(a.mine ? String(localized: "Manage Shared Album") : String(localized: "Participants"), systemImage: "person.2") { step = .people }
                .accessibilityIdentifier("sharedAlbum.manage")
            if SharedAlbums.shared.canAdd(id) {
                Button(String(localized: "Fotos hinzufügen"), systemImage: "plus") { step = .add }
            }
        } else if AlbumSync.shared.offers(id) {
            // an album made in Apple's Photos
            if AlbumSync.shared.complete(id) {
                Button(String(localized: "Unsync"), systemImage: "icloud.slash", role: .destructive) { step = .unsync }
            } else {
                Button(String(localized: "Sync to Drime"), systemImage: "icloud.and.arrow.up") { step = .sync }
                    .accessibilityIdentifier("album.sync")
            }
        }
    }
}

/// The last entry: delete an own album, leave one of somebody else.
struct SharedAlbumEnd: View {
    let id: String
    @Binding var step: SharedAlbumStep?

    var body: some View {
        if let a = SharedAlbums.shared.album(id) {
            Section {
                if a.mine {
                    Button(String(localized: "Delete Shared Album"), systemImage: "trash", role: .destructive) { step = .delete }
                } else {
                    Button(String(localized: "Leave Shared Album"), systemImage: "minus.circle", role: .destructive) { step = .leave }
                }
            }
        }
    }
}

/// "Remove from Shared Album", where that is possible.
struct SharedAlbumRemoveButton: View {
    let id: String
    let items: [String]
    @Binding var step: SharedAlbumStep?

    var body: some View {
        let mine = SharedAlbums.shared.removable(items, from: id)
        if !mine.isEmpty, mine.count == items.count {
            Button(String(localized: "Remove from Shared Album"), systemImage: "rectangle.stack.badge.minus", role: .destructive) {
                step = .remove(mine)
            }
        }
    }
}

extension View {
    /// Sheets and questions for an album shared through Drime. `gone`: the album was deleted or left.
    func sharedAlbumSteps(_ id: String, step: Binding<SharedAlbumStep?>, gone: @escaping () -> Void) -> some View {
        modifier(SharedAlbumSteps(id: id, step: step, gone: gone))
    }
    /// Touch and hold on a shared album: manage, add, delete; one of somebody else: add, slideshow, leave.
    func sharedAlbumContextMenu(_ id: String) -> some View { modifier(SharedAlbumHold(id: id)) }
}

private struct SharedAlbumHold: ViewModifier {
    let id: String
    @Environment(AppModel.self) private var app
    @State private var step: SharedAlbumStep?

    func body(content: Content) -> some View {
        // an album from iCloud can't be changed by apps: only synced to Drime
        if SharedAlbums.shared.album(id) != nil || AlbumSync.shared.offers(id) || step != nil {
            content.contextMenu {
                SharedAlbumMenu(id: id, step: $step)
                if SharedAlbums.shared.album(id)?.mine == false {
                    // (no map: Drime doesn't say where the photos in a shared album were taken)
                    Button("Start Slideshow", systemImage: "play.rectangle", action: slideshow)
                }
                SharedAlbumEnd(id: id, step: $step)
            }
            .modifier(SharedAlbumSteps(id: id, step: $step, refreshes: false, gone: {}))
        } else { content }
    }

    private func slideshow() {
        let index = PhotoIndex.shared
        let all = (index.sharedAlbum(id)?.members ?? []).compactMap { index.anyItem($0)?.asset }
        if all.contains(where: \.isImage) { app.sheet = .slideshow(all) } else { app.toast("No photos in this album") }
    }
}

private struct SharedAlbumSteps: ViewModifier {
    let id: String
    @Binding var step: SharedAlbumStep?
    var refreshes = true
    let gone: () -> Void
    @Environment(AppModel.self) private var app

    private var name: String { SharedAlbums.shared.album(id)?.name ?? PhotoIndex.shared.sharedAlbum(id)?.title ?? "" }
    private var sheet: Binding<SharedAlbumStep?> {
        Binding(get: { step?.isSheet == true ? step : nil }, set: { step = $0 })
    }
    private var asking: Binding<Bool> {
        Binding(get: { step?.isSheet == false }, set: { if !$0 { step = nil } })
    }

    func body(content: Content) -> some View {
        content
            .task { if refreshes, SharedAlbums.shared.album(id) != nil { await SharedAlbums.shared.refresh() } }
            .sheet(item: sheet) { s in sheetContent(s) }
            .alert(title, isPresented: asking, presenting: step) { s in
                Button(String(localized: "Abbrechen"), role: .cancel) {}
                Button(verb(s), role: .destructive) { Task { await perform(s) } }
            } message: { s in Text(message(s)) }
    }

    @ViewBuilder private func sheetContent(_ s: SharedAlbumStep) -> some View {
        switch s {
        case .add:
            PhotoPicker(exclude: []) { ids in Task { await SharedAlbumActions.add(ids, to: id, app: app) } }
        case .sync: AlbumSyncPage(id: id)
        default:
            NavigationStack { SharedPeopleView(id: id) }
        }
    }

    private var title: String {
        switch step {
        case .stop: String(localized: "Stop sharing “\(name)”?")
        case .delete: String(localized: "Delete “\(name)”?")
        case .leave: String(localized: "Leave “\(name)”?")
        case .unsync: String(localized: "Unsync “\(name)”?")
        case .remove(let ids): ids.count == 1 ? String(localized: "Remove this item?") : String(localized: "Remove \(ids.count) items?")
        default: ""
        }
    }

    private func verb(_ s: SharedAlbumStep) -> String {
        switch s {
        case .stop: String(localized: "Stop Sharing")
        case .delete: String(localized: "Delete Shared Album")
        case .leave: String(localized: "Leave")
        case .unsync: String(localized: "Unsync")
        default: String(localized: "Remove")
        }
    }

    private func message(_ s: SharedAlbumStep) -> String {
        switch s {
        case .stop: String(localized: "Nobody else can open it any more. The album stays in your Drime.")
        case .delete: String(localized: "The album moves to your Drime trash for everyone, with everything other people added. Your library and its backup are not changed.")
        case .leave: String(localized: "You can’t open it again until you are invited again. Photos you saved to your library stay.")
        case .unsync:
            AlbumSync.shared.icloud(id) == nil
                ? String(localized: "The album is gone from iCloud, so these are your last copies. They move to your Drime trash.")
                : String(localized: "The copies move to your Drime trash and new photos are no longer synced. The shared album is not changed.")
        default: String(localized: "It disappears for everyone in this album. Your library and its backup are not changed.")
        }
    }

    private func perform(_ s: SharedAlbumStep) async {
        let shared = SharedAlbums.shared
        switch s {
        case .stop:
            await SharedAlbumActions.run(app, busy: String(localized: "Stopping …"), done: String(localized: "Sharing stopped"),
                                         failed: String(localized: "Sharing Was Not Stopped")) {
                try await shared.stopSharing(id)
            }
        case .delete:
            if await SharedAlbumActions.run(app, busy: String(localized: "Deleting …"), done: String(localized: "Shared album deleted"), {
                try await shared.delete(id)
            }) { gone() }
        case .leave:
            if await SharedAlbumActions.run(app, busy: String(localized: "Leaving …"), done: String(localized: "You left the album"), {
                try await shared.leave(id)
            }) { gone() }
        case .unsync:
            let last = AlbumSync.shared.icloud(id) == nil
            AlbumSync.shared.unsync(id)
            Haptics.success()
            if last { gone() }
        case .remove(let ids):
            app.endSelection()
            await SharedAlbumActions.run(app, busy: String(localized: "Removing …"), done: nil) {
                try await shared.remove(ids, from: id)
            }
        default: break
        }
    }
}

// MARK: - New album

/// The "New Shared Album" tile at the end of the Shared Albums row (only with Drime connected).
struct NewSharedAlbumCard: View {
    @Environment(\.cardSide) private var side
    @State private var creating = false

    var body: some View {
        if DrimeAPI.shared.isConnected {
            Button { creating = true } label: {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.appFill)
                    .frame(width: side, height: side)
                    .overlay { Image(systemName: "person.2.badge.plus").font(.system(size: 28, weight: .medium)).foregroundStyle(.blue) }
                    .overlay(alignment: .bottomLeading) {
                        Text(String(localized: "New Shared Album")).font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary).multilineTextAlignment(.leading).padding(10)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("sharedAlbum.new")
            .sheet(isPresented: $creating) { NewSharedAlbumSheet() }
        }
    }
}

/// Name first, then the people: nobody is invited without the confirmation on the second page.
struct NewSharedAlbumSheet: View {
    /// photos that go into it at once
    var initial: [String] = []
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @State private var name = ""
    @State private var working = false
    @State private var problem: String?
    @State private var created: String?
    @FocusState private var focused: Bool

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        // two pages of their own: nothing of the first one's bar stays on the second
        if let created { NavigationStack { SharedPeopleView(id: created) } } else { NavigationStack { form } }
    }

    private var form: some View {
        Form {
            Section {
                TextField(String(localized: "Albumname"), text: $name)
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit(create)
            } footer: {
                Text(String(localized: "The album is a folder in your Drime. Photos you add are copied there from your backup and use your Drime storage. You choose who can see it next."))
            }
            if let problem { Section { Text(problem).foregroundStyle(.red) } }
        }
        .navigationTitle(String(localized: "New Shared Album"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { Button(String(localized: "Abbrechen")) { dismiss() } }
            ToolbarItem(placement: .topBarTrailing) {
                if working { ProgressView() } else {
                    Button(String(localized: "Erstellen"), action: create).bold().disabled(trimmed.isEmpty)
                }
            }
        }
        .task { try? await Task.sleep(for: .milliseconds(350)); focused = true }
    }

    private func create() {
        guard !trimmed.isEmpty, !working else { return }
        working = true; problem = nil
        Task {
            do {
                let id = try await SharedAlbums.shared.create(trimmed)
                Haptics.success()
                created = id
                if !initial.isEmpty {
                    let app = self.app, ids = initial
                    Task { await SharedAlbumActions.add(ids, to: id, app: app) }
                }
            } catch {
                Haptics.error()
                problem = SharingError.text(error)
            }
            working = false
        }
    }
}

// MARK: - Manage Shared Album

/// The sheet of a shared album, in the order of Photos: its name, what people may do, the people, delete.
/// The owner changes all of it; members see the people and can leave.
/// (Photos' switch for activity notifications is left out: Drime sends the app none.)
struct SharedPeopleView: View {
    let id: String
    /// Pushed inside a sheet that has its own "Done"
    var embedded = false
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @State private var name = ""
    /// what the field was filled with: only a change made here is a new name
    @State private var filled = ""
    @FocusState private var naming: Bool
    /// the name Drime is being told
    @State private var renaming: String?
    @State private var inviting = false
    @State private var person: SharedAlbums.Person?
    @State private var confirmLinkOff = false
    /// where a switch is going while Drime is told
    @State private var adding: Bool?
    @State private var linking: Bool?
    /// Has Drime said whether there is a link? nil: being asked, false: no answer
    @State private var linkKnown: Bool?
    @State private var working = false
    @State private var message: String?
    @State private var addProblem: String?
    @State private var shown = true
    @State private var step: SharedAlbumStep?
    @State private var report: ReportSubject?
    @State private var blocking: (id: Int64, name: String)?

    var body: some View {
        let album = SharedAlbums.shared.album(id)
        List {
            if let album {
                if album.mine {
                    nameSection
                    switches(album)
                }
                peopleSection(album)
                endSection(album)
            } else {
                Text(SharingError.unknownAlbum.localizedDescription).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(album?.mine == false ? String(localized: "Participants") : String(localized: "Manage Shared Album"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embedded {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { rename(); dismiss() }.accessibilityIdentifier("sharedAlbum.done")
                }
            }
        }
        .disabled(working)
        .sheet(item: $report) { ReportSheet(subject: $0) }
        .blocksPerson(blocking) { blocking = nil }
        .onAppear { shown = true; if name.isEmpty { fill(album?.name) } }
        .onDisappear { shown = false }
        .onChange(of: album?.name) { _, new in if !naming, renaming == nil { fill(new) } }
        .onChange(of: naming) { _, on in if !on { rename() } }
        .task { if album?.mine == true { await askLink() } }
        .navigationDestination(isPresented: $inviting) { InvitePage(id: id) }
        .navigationDestination(item: $person) { ParticipantPage(album: id, person: $0) }
        .modifier(SharedAlbumSteps(id: id, step: $step, refreshes: false, gone: { dismiss() }))
        .alert(String(localized: "Turn off this link?"), isPresented: $confirmLinkOff) {
            Button(String(localized: "Abbrechen"), role: .cancel) {}
            Button(String(localized: "Turn Off Link"), role: .destructive) { setLink(false) }
        } message: { Text("Nobody can open it any more. People you invited keep their access.") }
    }

    // MARK: Name

    private var nameSection: some View {
        Section {
            HStack {
                TextField(String(localized: "Albumname"), text: $name)
                    .focused($naming)
                    .submitLabel(.done)
                    .accessibilityIdentifier("sharedAlbum.name")
                if !name.isEmpty {
                    Button { name = ""; naming = true } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear")
                }
            }
        }
    }

    private func fill(_ s: String?) { name = s ?? ""; filled = name }

    /// An empty name changes nothing. Goes on when the sheet is closed.
    private func rename() {
        guard let album = SharedAlbums.shared.album(id), album.mine else { return }
        let new = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !new.isEmpty, new != filled, new != album.name else { fill(album.name); return }
        // the check mark also takes the keyboard away, which asks again
        guard new != renaming else { return }
        renaming = new
        let app = self.app
        Task {
            await SharedAlbumActions.run(app, busy: String(localized: "Renaming …"), done: nil) { try await SharedAlbums.shared.rename(id, to: new) }
            fill(SharedAlbums.shared.album(id)?.name ?? new)
            renaming = nil
        }
    }

    // MARK: Switches

    @ViewBuilder private func switches(_ a: SharedAlbums.Album) -> some View {
        Section {
            Toggle("Participants Can Add Photos", isOn: Binding(get: { adding ?? a.letsAdd }, set: { on in
                adding = on
                change { try await SharedAlbums.shared.setGuestsAdd(on, in: id) } after: { addProblem = $0; adding = nil }
            }))
            .disabled(a.peopleKnown != true)
            .accessibilityIdentifier("sharedAlbum.canAdd")
            if let addProblem { Text(addProblem).font(.footnote).foregroundStyle(.red) }
        } footer: { Text("People who can add photos can also remove them. Tap a participant to change it for one person.") }
        Section {
            Toggle("Public Website", isOn: Binding(get: { linking ?? (a.link != nil) }, set: { on in
                if on { setLink(true) } else { confirmLinkOff = true }
            }))
            .disabled(linkKnown != true)
            .accessibilityIdentifier("sharedAlbum.website")
            if linkKnown == false {
                Text("Couldn’t check with Drime whether this album has a link.").font(.footnote).foregroundStyle(.secondary)
                Button("Try Again") { Task { await askLink() } }
            }
            if let u = a.link?.url {
                Button(String(localized: "Linkadresse teilen"), systemImage: "square.and.arrow.up") { ShareService.present([u]) }
                Button(String(localized: "Linkadresse kopieren"), systemImage: "doc.on.doc") {
                    UIPasteboard.general.url = u; Haptics.success(); app.toast(String(localized: "Link kopiert"))
                }
            }
            if let message { Text(message).font(.footnote).foregroundStyle(.red) }
        } footer: {
            if let l = a.link, l.locked == true || l.download == false || l.expires != nil {
                Text("This link has a password, an end date or other settings of its own. They stay as they are.")
            } else {
                Text("Anyone who has the link can see and download this album in a browser, including where the photos were taken.")
            }
        }
    }

    /// Off is only shown once Drime has said so.
    private func askLink() async {
        linkKnown = nil
        do { try await SharedAlbums.shared.readLink(id); linkKnown = true } catch { if !Task.isCancelled { linkKnown = false } }
    }

    private func setLink(_ on: Bool) {
        if on { linking = true }
        change(told: !on) {
            // a link made elsewhere that this iPhone doesn't know of stays as it is, with its password and its end
            if on, try await SharedAlbums.shared.readLink(id) == nil { _ = try await SharedAlbums.shared.setLink(id, password: nil, expires: nil, download: true) }
            if !on { try await SharedAlbums.shared.removeLink(id) }
        } after: { problem in
            linking = nil
            if on { message = problem } else if let problem { SharedAlbumActions.tell(SharedAlbumActions.linkNotOff, problem) }
        }
    }

    // MARK: Participants

    private func peopleSection(_ a: SharedAlbums.Album) -> some View {
        Section {
            if a.mine {
                let me = DrimeAccountStore.account
                PersonRow(name: "You", detail: me?.email, initials: me?.displayName ?? me?.email ?? "", value: String(localized: "Owner"))
            } else {
                HStack(spacing: 4) {
                    PersonRow(name: a.owner ?? String(localized: "Another Drime account"), detail: a.ownerEmail == a.owner ? nil : a.ownerEmail, initials: a.owner ?? "", value: String(localized: "Owner"))
                    personMenu(.owner(of: a))
                }
            }
            ForEach(a.people) { p in
                let row = PersonRow(name: p.name ?? p.email, detail: p.name == p.email ? nil : p.email, initials: p.name ?? p.email,
                                    value: SharedPeopleView.permission(p.canEdit), more: a.mine)
                if a.mine { Button { person = p } label: { row.contentShape(.rect) }.buttonStyle(.plain) }
                else { HStack(spacing: 4) { row; personMenu(.person(p, in: a)) } }
            }
            if a.mine {
                Button("Invite Participants") { inviting = true }.accessibilityIdentifier("sharedAlbum.invite")
            }
        } header: { Text("Participants") } footer: {
            if a.peopleKnown != true { Text(String(localized: "Drime didn’t say who else has access.")) }
            else if a.mine, let from = sender { Text("Invitation will be sent from \(from).") }
        }
    }

    /// Somebody in an album of another person
    private func personMenu(_ s: ReportSubject) -> some View {
        Menu {
            if let id = s.person { Button("Block Person…", systemImage: "hand.raised", role: .destructive) { blocking = (id, s.name ?? "") } }
            Button("Report…", systemImage: "exclamationmark.bubble", role: .destructive) { report = s }
        } label: { Image(systemName: "ellipsis").foregroundStyle(.secondary).frame(width: 36, height: 38).contentShape(.rect) }
            .accessibilityLabel("More").accessibilityIdentifier("person.more")
    }

    private var sender: String? {
        guard let me = DrimeAccountStore.account, !me.email.isEmpty else { return nil }
        guard let n = me.displayName, !n.isEmpty, n != me.email else { return me.email }
        return "\(n) (\(me.email))"
    }

    static func permission(_ canEdit: Bool?) -> String {
        switch canEdit {
        case true?: String(localized: "Can add")
        case false?: String(localized: "Can view")
        case nil: ""
        }
    }

    private func endSection(_ a: SharedAlbums.Album) -> some View {
        Section {
            if a.mine, !a.people.isEmpty || a.peopleKnown != true || a.link != nil {
                Button(String(localized: "Stop Sharing"), role: .destructive) { step = .stop }
            }
            Button(a.mine ? String(localized: "Delete Shared Album") : String(localized: "Leave Shared Album"), role: .destructive) {
                step = a.mine ? .delete : .leave
            }
            .accessibilityIdentifier("sharedAlbum.delete")
        }
    }

    /// `after`: with what went wrong. Goes on when the sheet is closed, and then says so on the page below.
    /// `told`: `after` has said it in an alert.
    private func change(told: Bool = false, _ work: @escaping @MainActor () async throws -> Void, after: @escaping @MainActor (String?) -> Void) {
        working = true; message = nil; addProblem = nil
        let app = self.app
        Task {
            var problem: String?
            do { try await work(); Haptics.success() } catch { Haptics.error(); problem = SharingError.text(error) }
            after(problem)
            if let problem, !shown, !told { app.toast(problem) }
            working = false
        }
    }
}

/// Initials in a circle, the name with the address below it, what the person may do.
private struct PersonRow: View {
    let name: String
    let detail: String?
    let initials: String
    let value: String
    var more = false

    var body: some View {
        HStack(spacing: 12) {
            let text = OwnerBadge.initials(initials)
            Circle().fill(LinearGradient(colors: [Color(white: 0.66), Color(white: 0.5)], startPoint: .top, endPoint: .bottom))
                .overlay {
                    if text.isEmpty { Image(systemName: "person.fill").font(.system(size: 16)) }
                    else { Text(text).font(.system(size: 15, weight: .semibold)) }
                }
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).foregroundStyle(.primary).lineLimit(1)
                if let detail, !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer()
            Text(value).foregroundStyle(.secondary)
            if more { Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(.tertiary) }
        }
        .accessibilityElement(children: .combine)
    }
}

/// One person of an own album: what they may do, or out.
private struct ParticipantPage: View {
    let album: String
    let person: SharedAlbums.Person
    @Environment(\.dismiss) private var dismiss
    @State private var removing = false
    @State private var report: ReportSubject?
    @State private var blocking: (id: Int64, name: String)?
    @State private var working = false
    @State private var message: String?

    /// as Drime told it last
    private var now: SharedAlbums.Person { SharedAlbums.shared.album(album)?.people.first { $0.id == person.id } ?? person }

    var body: some View {
        List {
            Section {
                PersonRow(name: now.name ?? now.email, detail: now.name == now.email ? nil : now.email, initials: now.name ?? now.email, value: "")
            }
            Section {
                choice(String(localized: "Can view"), false)
                choice(String(localized: "Can add and remove photos"), true)
            } header: { Text(String(localized: "Permission")) } footer: { if let message { Text(message).foregroundStyle(.red) } }
            Section { Button("Remove Participant", role: .destructive) { removing = true } }
            Section {
                if let id = now.userID { Button("Block Person…", role: .destructive) { blocking = (id, now.name ?? now.email) } }
                if let a = SharedAlbums.shared.album(album) { Button("Report…", role: .destructive) { report = .person(now, in: a) } }
            }
        }
        .navigationTitle(now.name ?? now.email)
        .navigationBarTitleDisplayMode(.inline)
        .disabled(working)
        .sheet(item: $report) { ReportSheet(subject: $0) }
        .blocksPerson(blocking) { blocking = nil }
        .alert(String(localized: "Remove this person?"), isPresented: $removing) {
            Button(String(localized: "Abbrechen"), role: .cancel) {}
            Button(String(localized: "Remove"), role: .destructive) {
                change { try await SharedAlbums.shared.removePerson(now, from: album); dismiss() }
            }
        } message: { Text(String(localized: "\(now.name ?? now.email) can’t open this album any more. Photos they saved stay with them.")) }
    }

    private func choice(_ title: String, _ edit: Bool) -> some View {
        Button {
            guard now.canEdit != edit else { return }
            change { try await SharedAlbums.shared.setPermission(now, canEdit: edit, in: album) }
        } label: {
            HStack {
                Text(title).foregroundStyle(Color.primary)
                Spacer()
                if now.canEdit == edit { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.blue) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(now.canEdit == edit ? .isSelected : [])
    }

    private func change(_ work: @escaping @MainActor () async throws -> Void) {
        working = true; message = nil
        Task {
            do { try await work(); Haptics.success() } catch { Haptics.error(); message = SharingError.text(error) }
            working = false
        }
    }
}

/// Inviting one person: nobody is invited without the question at the end.
private struct InvitePage: View {
    let id: String
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var canEdit = false
    @State private var confirm = false
    @State private var working = false
    @State private var message: String?
    @FocusState private var focused: Bool

    var body: some View {
        List {
            Section {
                TextField(String(localized: "E-mail address"), text: $address)
                    .focused($focused)
                    .keyboardType(.emailAddress)
                    .textContentType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker(String(localized: "Permission"), selection: $canEdit) {
                    Text(String(localized: "Can view")).tag(false)
                    Text(String(localized: "Can add and remove photos")).tag(true)
                }
            } footer: {
                Text(String(localized: "Use the address of their Drime account. People get the full-size files, including where a photo was taken."))
            }
            Section {
                Button {
                    if SharedText.email(address) == nil { message = SharingError.noAddress.localizedDescription; Haptics.error() }
                    else { message = nil; confirm = true }
                } label: {
                    HStack { Text(String(localized: "Invite …")); Spacer(); if working { ProgressView() } }
                }
                .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
            } footer: { if let message { Text(message) } }
        }
        .navigationTitle("Invite Participants")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(working)
        .onAppear { canEdit = SharedAlbums.shared.album(id)?.letsAdd ?? false }
        .task { try? await Task.sleep(for: .milliseconds(450)); focused = true }
        .alert(String(localized: "Send this invitation?"), isPresented: $confirm) {
            Button(String(localized: "Abbrechen"), role: .cancel) {}
            Button(String(localized: "Invite"), action: invite)
        } message: { Text(question) }
    }

    private var question: String {
        let who = SharedText.email(address) ?? address, album = SharedAlbums.shared.album(id)?.name ?? ""
        return canEdit ? String(localized: "\(who) will be able to view, save, add and remove photos in “\(album)”.")
                       : String(localized: "\(who) will be able to view and save the photos in “\(album)”.")
    }

    private func invite() {
        working = true; message = nil
        Task {
            do {
                let listed = try await SharedAlbums.shared.invite(address, canEdit: canEdit, to: id)
                Haptics.success()
                address = ""
                if listed { dismiss() }
                else { message = String(localized: "Drime accepted the invitation but doesn’t list this person yet. Check that the address belongs to a Drime account.") }
            } catch { Haptics.error(); message = SharingError.text(error) }
            working = false
        }
    }
}
