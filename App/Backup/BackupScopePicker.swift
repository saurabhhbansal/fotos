import SwiftUI
import Photos

/// Chooses what is backed up. Nothing changes before Done: a look at "All Photos" must not start uploading the whole library.
struct BackupScopePicker: View {
    @Environment(\.dismiss) private var dismiss
    @State private var scope = BackupEngine.shared.scope
    @State private var choices: BackupChoices?
    @State private var count: Int?
    @State private var full = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized

    var body: some View {
        NavigationStack {
            List {
                Section {
                    way("All Photos and Videos", detail: "Except the albums you tick below", only: false)
                    way("Only What I Choose", detail: "Just the albums you tick below", only: true)
                } footer: { Text(verbatim: result).monospacedDigit().accessibilityIdentifier("scope.count") }
                if let choices {
                    Section {
                        ForEach(kinds(choices), id: \.self) { k in
                            row(.init(k), k.title, choices.kinds[k]?.count ?? 0, id: "scope.\(k.rawValue)")
                        }
                    } header: { Text(verbatim: scope.isOnly ? L("Back Up") : L("Leave Out")) } footer: { Text(verbatim: L(hint)) }
                    albums(choices)
                } else { HStack { Spacer(); ProgressView(); Spacer() } }
            }
            .navigationTitle("What to Back Up")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { BackupEngine.shared.choose(scope); dismiss() }.disabled(choices == nil).accessibilityIdentifier("scope.done")
                }
            }
        }
        .task { await load() }
        .task(id: scope) { if let choices { await recount(choices) } }
    }

    private func load() async {
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined { _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
        full = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
        let ledger = Ledger.shared
        var c = await BackupChoices.read(without: ledger.markedCopies.union(ledger.standIns.keys))
        let place = Albums.positions()
        c.albums.sort { (place[Albums.id(forLocal: $0.id)] ?? .max, $0.name) < (place[Albums.id(forLocal: $1.id)] ?? .max, $1.name) }
        scope.chosen = scope.chosen.map { BackupScope.current($0, in: c.names) }
        scope.leftOut = scope.leftOut.map { BackupScope.current($0, in: c.names) }
        await recount(c)
        choices = c
    }
    private func recount(_ c: BackupChoices) async {
        let n = await c.count(scope)
        if !Task.isCancelled { count = n }
    }

    private var result: String {
        guard let choices, let count else { return " " }
        if scope.isEmpty { return String(localized: "Nothing is backed up until you choose something.") }
        return String(localized: "\(count.formatted()) of \(choices.all.count.formatted()) photos and videos on this device are backed up.")
    }
    private var hint: String {
        scope.isOnly ? "What you add to these albums later is backed up, too. Everything already in Drime stays there."
            : "A photo in one of these albums is left out, even if it is in other albums, too. Everything already in Drime stays there."
    }

    private func way(_ title: LocalizedStringKey, detail: LocalizedStringKey, only: Bool) -> some View {
        Button { scope.only = only } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(Color.primary)
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if scope.isOnly == only { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint) }
            }
            .contentShape(.rect)
        }
        .accessibilityAddTraits(scope.isOnly == only ? .isSelected : [])
        .accessibilityIdentifier(only ? "scope.only" : "scope.all")
    }

    /// What is on this iPhone, what is ticked, and the ones people look for
    private func kinds(_ c: BackupChoices) -> [BackupScope.Kind] {
        BackupScope.Kind.allCases.filter { $0.always || c.kinds[$0]?.isEmpty == false || scope.picks.contains(.init($0)) }
    }

    @ViewBuilder private func albums(_ c: BackupChoices) -> some View {
        let gone = BackupScope.find(scope.picks, in: c.names).missing
        if !c.albums.isEmpty || !gone.isEmpty || !full {
            Section {
                ForEach(c.albums, id: \.id) { a in
                    row(.init(album: a.id, name: a.name), a.name.isEmpty ? L("Untitled Album") : a.name, a.members.count, id: "scope.album.\(a.name)")
                }
                ForEach(gone, id: \.self) { p in row(p, p.name ?? L("Untitled Album"), nil, id: "scope.gone") }
            } header: { Text("Albums") } footer: {
                if !full { Text("Your albums can only be seen with access to all photos. You can allow it in Settings.") }
            }
        }
    }

    /// `count` nil: the album is not on this iPhone
    private func row(_ p: BackupScope.Pick, _ title: String, _ count: Int?, id: String) -> some View {
        let on = scope.picks.contains { $0.id == p.id }
        return Button {
            if on { scope.picks.removeAll { $0.id == p.id } } else { scope.picks.append(p) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.title3)
                    .foregroundStyle(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                Text(verbatim: title).foregroundStyle(Color.primary)
                Spacer(minLength: 8)
                Text(verbatim: count.map { $0.formatted() } ?? L("Not Found")).foregroundStyle(.secondary).monospacedDigit()
            }
            .contentShape(.rect)
        }
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier(id)
    }
}

/// The row in Backup that says what is backed up and opens the choice
struct BackupScopeRow: View {
    @State private var engine = BackupEngine.shared
    @State private var choosing = false

    var body: some View {
        Button { choosing = true } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text("What to Back Up").foregroundStyle(Color.primary)
                Text(verbatim: engine.scope.summary).font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("backup.scope")
        .sheet(isPresented: $choosing) { BackupScopePicker() }
    }
}
