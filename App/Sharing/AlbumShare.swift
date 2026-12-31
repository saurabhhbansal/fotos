import SwiftUI

/// Sharing a whole album. Asks first how: with a link or with people, both of which stay inside Drime and need nothing
/// from this iPhone, or as copies of the files.
struct AlbumShareSheet: View {
    let ref: AlbumRef
    let ids: [String]
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var path: [Page] = []
    @State private var size: Int64 = 0

    enum Page: Hashable { case link, people }

    /// An album of somebody else, or one from iCloud: Drime cannot pass that on
    private var foreign: Bool {
        if let a = SharedAlbums.shared.album(ref.id) { return !a.mine }
        return PhotoIndex.shared.sharedAlbum(ref.id) != nil
    }
    private var drime: Bool { (DrimeAPI.shared.isConnected || SharedAlbums.shared.isSample) && !foreign }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if drime {
                    Section {
                        row(.link, "link", String(localized: "Share a Link"),
                            String(localized: "Anyone who has the link can look at the album in a browser. Nothing is loaded to this iPhone."))
                        row(.people, "person.crop.circle.badge.plus", String(localized: "Invite People"),
                            String(localized: "A shared album for people with a Drime account. You decide who may add photos."))
                    }
                }
                Section {
                    Button {
                        dismiss()
                        Task { try? await Task.sleep(for: .milliseconds(450)); await ShareService.share(ids, app: app) }
                    } label: {
                        label("square.and.arrow.up", String(localized: "Send Copies"), copies).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("albumShare.copies")
                }
            }
            .navigationTitle(ref.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button(String(localized: "Fertig")) { dismiss() }.bold() } }
            .navigationDestination(for: Page.self) { p in
                AlbumCopyPage(ref: ref, ids: ids, size: size, page: p)
                    .toolbar { ToolbarItem(placement: .topBarTrailing) { Button(String(localized: "Fertig")) { dismiss() }.bold() } }
            }
        }
        .presentationDetents([.medium, .large])
        .task { size = AlbumShare.bytes(ids) }
    }

    private var copies: String {
        let n = CollectionText.count(ids.count)
        let text = size > 0 ? "\(n), \(size.formatted(.byteCount(style: .file)))" : n
        return String(localized: "\(text). The files are loaded to this iPhone first, then you choose where they go.")
    }

    private func row(_ p: Page, _ icon: String, _ title: String, _ text: String) -> some View {
        NavigationLink(value: p) { label(icon, title, text) }.accessibilityIdentifier("albumShare.\(p == .link ? "link" : "people")")
    }
    private func label(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 20, weight: .medium)).foregroundStyle(.blue).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(Color.primary)
                Text(text).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

/// The copies an album needs in Drime before it has a link or can be opened by others. Goes on when the sheet is closed;
/// what is copied stays copied, so the next try adds only the rest.
@MainActor @Observable
final class AlbumShare {
    static let shared = AlbumShare()

    /// The library album being copied
    private(set) var running: String?
    private(set) var done = 0
    private(set) var total = 0
    /// Why the last try is incomplete, for the album it belongs to
    private(set) var problem: (source: String, text: String)?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// What the originals weigh, as far as the app knows.
    static func bytes(_ ids: [String]) -> Int64 {
        ids.reduce(0) { sum, id in
            guard let it = PhotoIndex.shared.anyItem(id) else { return sum }
            return sum + (it.size ?? it.localID.flatMap { Ledger.shared.record(local: $0)?.size } ?? 0)
        }
    }

    /// Copies what is missing, then does `after` with the shared album. Only one album at a time.
    func start(_ ref: AlbumRef, _ ids: [String], plain: Bool, after: @escaping @MainActor (String) async throws -> Void) {
        guard running == nil else { return }
        running = ref.id; done = 0; total = 0; problem = nil
        let time = BackgroundTime.begin("album-share")
        ScreenAwake.set(.album, true)
        task = Task {
            do {
                let shared = SharedAlbums.shared
                // before anything is made: does it fit?
                let known = shared.copies(of: ref.id).map { shared.missing(ids, in: $0.id) } ?? ids
                if !known.isEmpty, let u = try? await DrimeAPI.shared.usage(), Self.bytes(known) > u.free { throw DrimeError.storageFull }
                let id = try await shared.folder(for: ref.id, named: ref.name, plain: plain)
                let rest = shared.missing(ids, in: id)
                total = rest.count
                if !rest.isEmpty {
                    let r = await shared.add(rest, to: id, plain: plain) { self.done = $0 }
                    if r.done < rest.count, !Task.isCancelled {
                        var text = String(localized: "\(r.done) of \(rest.count) added.")
                        if r.notBackedUp > 0 { text += " " + String(localized: "\(r.notBackedUp) could not be backed up to Drime first.") }
                        if let why = r.reason { text += " " + why }
                        problem = (ref.id, text)
                    }
                    if shared.album(id)?.rows.isEmpty != false { throw CancellationError() }   // nothing to show anybody
                }
                try Task.checkCancellation()
                try await after(id)
                Haptics.success()
            } catch is CancellationError { if problem != nil { Haptics.error() } } catch {
                problem = (ref.id, SharingError.text(error))
                Haptics.error()
            }
            running = nil
            ScreenAwake.set(.album, false)
            time.end()
        }
    }

    func stop() { task?.cancel() }
}

/// How long a link can be opened.
private enum LinkLifetime: Hashable {
    case unlimited, chosen
    case minutes(Int), days(Int)

    static let offered: [LinkLifetime] = [.unlimited, .minutes(30), .minutes(60), .minutes(360), .days(1), .days(7), .days(30), .days(90), .days(365), .chosen]

    var name: String {
        switch self {
        case .unlimited: String(localized: "Never")
        case .chosen: String(localized: "On a Date …")
        case .days(365): String(localized: "After 1 Year")
        case .days(90): String(localized: "After 3 Months")
        case .minutes(let n): after(Duration.seconds(n * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide)))
        case .days(let n): after(Duration.seconds(n * 86_400).formatted(.units(allowed: [.days], width: .wide)))
        }
    }

    private func after(_ time: String) -> String { String(localized: "After \(time)") }

    func end(chosen date: Date) -> Date? {
        switch self {
        case .unlimited: nil
        case .chosen: date
        case .minutes(let n): .now + Double(n) * 60
        case .days(let n): .now + Double(n) * 86_400
        }
    }
}

/// The page behind "Share a Link" and "Invite People".
private struct AlbumCopyPage: View {
    let ref: AlbumRef
    let ids: [String]
    let size: Int64
    let page: AlbumShareSheet.Page
    @Environment(AppModel.self) private var app
    @State private var download = true
    @State private var locked = false
    @State private var password = ""
    @State private var lifetime = LinkLifetime.unlimited
    /// The day chosen by hand
    @State private var lastDay = Date.now + 7 * 86_400
    @State private var editing = false
    @State private var confirmEnd = false
    @State private var working = false
    @State private var problem: String?
    /// Has Drime said whether the album has a link, and which? nil: being asked, false: no answer
    @State private var known: Bool?

    private var shared: SharedAlbums { .shared }
    private var job: AlbumShare { .shared }
    private var album: SharedAlbums.Album? { shared.copies(of: ref.id) }
    private var missing: [String] { album.map { shared.missing(ids, in: $0.id) } ?? ids }
    private var busy: Bool { job.running == ref.id }

    var body: some View {
        if page == .people, let album, missing.isEmpty, !busy {
            SharedPeopleView(id: album.id, embedded: true)
        } else {
            List {
                if busy { progress } else if page == .link, let link = album?.link, !editing { made(link) }
                else if page == .link, known != true { asking } else { ask }
                if let p = problem ?? (job.problem?.source == ref.id ? job.problem?.text : nil), !busy {
                    Section { Text(p).foregroundStyle(.red) }
                }
            }
            .navigationTitle(page == .link ? String(localized: "Share a Link") : String(localized: "Invite People"))
            .navigationBarTitleDisplayMode(.inline)
            .disabled(working)
            .task { await look() }
            .alert(String(localized: "Turn off this link?"), isPresented: $confirmEnd) {
                Button(String(localized: "Abbrechen"), role: .cancel) {}
                Button(String(localized: "Turn Off Link"), role: .destructive) { change(failed: SharedAlbumActions.linkNotOff) { try await shared.removeLink($0) } }
            } message: { Text(String(localized: "Nobody can open it any more. The copies stay in your Shared Albums until you delete the album there.")) }
        }
    }

    /// A new album has none. For all others Drime is asked before there is a form: a link made elsewhere would be set anew with it.
    private func look() async {
        guard page == .link, let album else { known = true; return }
        known = nil
        do { try await shared.readLink(album.id); known = true } catch { if !Task.isCancelled { known = false } }
    }

    @ViewBuilder private var asking: some View {
        Section {
            if known == false {
                Text("Couldn’t check with Drime whether this album has a link.").foregroundStyle(.secondary)
                Button("Try Again") { Task { await look() } }
            } else {
                HStack(spacing: 12) { ProgressView(); Text("Asking Drime …").foregroundStyle(.secondary) }
            }
        }
    }

    private var progress: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                Text(job.total > 0 ? String(localized: "Copying \(min(job.done + 1, job.total)) of \(job.total) in Drime …") : String(localized: "Preparing …"))
                if job.total > 0 { ProgressView(value: Double(job.done), total: Double(job.total)) } else { ProgressView() }
            }
            .padding(.vertical, 4)
            Button(String(localized: "Stop"), role: .destructive) { job.stop() }
        } footer: {
            Text(String(localized: "You can close this and keep using the app. If it is interrupted, the next try goes on where it stopped."))
        }
    }

    @ViewBuilder private var ask: some View {
        if page == .link {
            Section {
                Toggle(String(localized: "Allow Downloads"), isOn: $download)
                Picker("Link Expires", selection: $lifetime) {
                    ForEach(LinkLifetime.offered, id: \.self) { Text($0.name) }
                }
                if lifetime == .chosen { DatePicker("Expiry Date", selection: $lastDay, in: Date.now...) }
                Toggle(String(localized: "Require Password"), isOn: $locked.animation())
                if locked { SecureField(String(localized: "Password"), text: $password).textContentType(.newPassword) }
            } footer: {
                // Drime never tells the old one, and a change sets everything anew
                Text(editing && locked && album?.link?.locked == true ? String(localized: "Enter the password again, or a new one. Without it the link cannot be changed.")
                     : String(localized: "People see the full-size photos, including where they were taken."))
            }
        }
        Section {
            Button(page == .people ? String(localized: "Make Shared Album") : editing ? String(localized: "Sichern") : String(localized: "Create Link"), action: go)
                .bold().frame(maxWidth: .infinity)
                .disabled(job.running != nil || ids.isEmpty || page == .link && locked && password.isEmpty)
                .accessibilityIdentifier("albumShare.go")
        } footer: {
            if !missing.isEmpty {
                let bytes = AlbumShare.bytes(missing), need = bytes.formatted(.byteCount(style: .file))
                Text(job.running != nil ? String(localized: "Another album is being copied right now.")
                     : bytes == 0 ? String(localized: "Drime makes a copy of the album for this. It uses more of your Drime storage; your library and its backup are not touched.")
                     : String(localized: "Drime makes a copy of the album for this. It uses \(need) more of your Drime storage; your library and its backup are not touched."))
            }
        }
    }

    @ViewBuilder private func made(_ link: DrimeLink) -> some View {
        Section {
            if let u = link.url {
                Text(verbatim: u.absoluteString).font(.callout.monospaced()).textSelection(.enabled)
                Button("Share Link Address", systemImage: "square.and.arrow.up") { ShareService.present([u]) }
                Button("Copy Link Address", systemImage: "doc.on.doc") {
                    UIPasteboard.general.url = u; Haptics.success(); app.toast("Link copied")
                }
            }
        } footer: { Text(about(link)) }
        if !missing.isEmpty {
            Section {
                Button(String(localized: "Add \(missing.count) New Items"), systemImage: "plus") { job.start(ref, ids, plain: true) { _ in } }
                    .disabled(job.running != nil)
            } footer: { Text(String(localized: "The link shows the album as it was when it was copied.")) }
        }
        Section {
            Button(String(localized: "Change Settings"), systemImage: "slider.horizontal.3") {
                download = link.download ?? true; password = ""; locked = link.locked == true
                lifetime = link.expires == nil ? .unlimited : .chosen
                lastDay = link.expires ?? lastDay
                problem = nil; editing = true
            }
            .disabled(known != true)
            Button(String(localized: "Turn Off Link"), systemImage: "xmark.circle", role: .destructive) { confirmEnd = true }
        }
    }

    private func about(_ l: DrimeLink) -> String {
        var t = [l.download == true ? String(localized: "Downloads allowed") : String(localized: "View only")]
        if l.locked == true { t.append(String(localized: "with password")) }
        t.append(l.expires.map { String(localized: "ends \($0.formatted(date: .abbreviated, time: .shortened))") } ?? String(localized: "no end date"))
        return t.joined(separator: ", ")
    }

    private func go() {
        problem = nil
        guard page == .link else { return job.start(ref, ids, plain: false) { _ in } }
        let until = lifetime.end(chosen: lastDay)
        let word = locked && !password.isEmpty ? password : nil, load = download
        let set: @MainActor (String) async throws -> Void = { id in
            let l = try await shared.setLink(id, password: word, expires: until, download: load)
            if let u = l.url { UIPasteboard.general.url = u; app.toast("Link created and copied") }
        }
        if editing { change(set) } else { job.start(ref, ids, plain: true, after: set) }
    }

    /// `failed`: the title of an alert, also when this page is closed by then
    private func change(failed: String? = nil, _ work: @escaping @MainActor (String) async throws -> Void) {
        guard let id = album?.id else { return }
        working = true; problem = nil
        Task {
            do { try await work(id); editing = false; Haptics.success() } catch {
                let text = SharingError.text(error)
                if let failed { SharedAlbumActions.tell(failed, text) } else { problem = text }
                Haptics.error()
            }
            working = false
        }
    }
}
