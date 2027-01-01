import SwiftUI

private extension AgentRequest {
    /// "Delete 12 items", "Free up 3 items", "Delete the album “Trip”"
    func title(_ n: Int) -> Text {
        switch kind {
        case "free_up": n == 1 ? Text("Free up 1 item") : Text("Free up \(n) items")
        case "delete_album": Text("Delete the album “\(albumName ?? "")”")
        default: n == 1 ? Text("Delete 1 item") : Text("Delete \(n) items")
        }
    }
}

struct AgentRequestRow: View {
    let request: AgentRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            request.title(request.items.count)
            if let n = request.note { Text(verbatim: n).font(.footnote).foregroundStyle(.secondary).lineLimit(2) }
        }
        .accessibilityIdentifier("agents.request")
    }
}

/// A proposal: the photos it is about, each can be taken out, and the app's usual way to do it (iOS asks once more).
struct AgentRequestPage: View {
    let request: AgentRequest
    @Environment(\.dismiss) private var dismiss
    @State private var agents = AgentCenter.shared
    @State private var items: [String] = []
    @State private var left: Set<String> = []       // taken out by the owner
    @State private var busy = false
    @State private var confirm = false
    @State private var message: String?
    /// Done, but with something to tell: the page goes once that was read
    @State private var resolved = false

    private var chosen: [String] { items.filter { !left.contains($0) } }
    private var isAlbum: Bool { request.kind == "delete_album" }
    private var bytes: Int64 { chosen.reduce(0) { $0 + (PhotoIndex.shared.item($1)?.size ?? 0) } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header.padding(.horizontal, 16)
                if !isAlbum { grid }
            }
            .padding(.vertical, 12)
        }
        .navigationTitle("Proposal")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) { buttons }
        .task { items = agents.items(of: request) }
        .confirmationDialog(request.title(chosen.count), isPresented: $confirm, titleVisibility: .visible) {
            Button("Delete Album", role: .destructive) { run() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The photos in it stay in your library.") }
        .alert("AI Assistants", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: message ?? "") }
        .onChange(of: message) { _, now in if now == nil, resolved { dismiss() } }
        .onChange(of: agents.requests) { _, now in
            if !busy, !resolved, message == nil, !now.contains(where: { $0.id == request.id }) { dismiss() }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            request.title(request.items.count).font(.title2.bold())
            if let n = request.note { Text(verbatim: n) }
            Text(verbatim: [request.client, request.received.formatted(date: .abbreviated, time: .shortened)].compactMap { $0 }.joined(separator: " · "))
                .font(.footnote).foregroundStyle(.secondary)
            explanation.font(.footnote).foregroundStyle(.secondary)
        }
    }
    private var explanation: Text {
        switch request.kind {
        case "free_up": Text("The originals stay in Drime, compressed copies on this iPhone. Tap photos you want to leave as they are.")
        case "delete_album": Text("The photos in it stay in your library.")
        default: Text("They are deleted from this iPhone and moved to the trash in Drime. Tap photos you want to keep.")
        }
    }

    private var grid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 86), spacing: 2)], spacing: 2) {
            ForEach(items, id: \.self) { id in tile(id) }
        }
    }

    private func tile(_ id: String) -> some View {
        let out = left.contains(id)
        return Button {
            if out { left.remove(id) } else { left.insert(id) }
            Haptics.selection()
        } label: {
            AssetThumb(id: id)
                .aspectRatio(1, contentMode: .fit)
                .opacity(out ? 0.35 : 1)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: out ? "circle" : "checkmark.circle.fill")
                        .symbolRenderingMode(.palette).foregroundStyle(.white, .blue)
                        .font(.system(size: 20)).padding(5)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Photo"))
        .accessibilityAddTraits(out ? [] : .isSelected)
    }

    private var buttons: some View {
        VStack(spacing: 8) {
            Button { if isAlbum { confirm = true } else { run() } } label: {
                HStack(spacing: 6) {
                    if busy { LoadingIndicator(diameter: 20) }
                    request.title(chosen.count)
                    if !isAlbum, bytes > 0 { Text(verbatim: "· " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .tint(request.kind == "free_up" ? .blue : .red)
            .disabled(busy || resolved || (!isAlbum && chosen.isEmpty))
            .accessibilityIdentifier("agents.request.confirm")
            Button("Don’t Do This") { agents.decline(request); Haptics.light(); dismiss() }
                .disabled(busy || resolved)
                .accessibilityIdentifier("agents.request.decline")
        }
        .controlSize(.large)
        .padding(.horizontal, 16).padding(.bottom, 8)
    }

    private func run() {
        busy = true
        let ids = chosen
        Task {
            let answer = await agents.confirm(request, ids)
            busy = false
            resolved = answer.resolved
            if let text = answer.text { message = text; items = agents.items(of: request) } else { Haptics.success(); dismiss() }
        }
    }
}

/// What assistants changed, newest first, with Undo where that is simple.
struct AgentActivityPage: View {
    @State private var agents = AgentCenter.shared

    var body: some View {
        List {
            ForEach(agents.history) { AgentBatchRow(batch: $0) }
        }
        .overlay {
            if agents.history.isEmpty {
                ContentUnavailableView("No Activity", systemImage: "sparkles", description: Text("Changes made by AI assistants appear here."))
            }
        }
        .navigationTitle("Activity")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AgentBatchRow: View {
    let batch: AgentBatch
    @State private var undoing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(batch.results.enumerated()), id: \.offset) { AgentResultLine(result: $0.element) }
            if let n = batch.note { Text(verbatim: n).font(.footnote).foregroundStyle(.secondary) }
            HStack {
                Text(verbatim: [batch.client, batch.received.formatted(date: .abbreviated, time: .shortened)].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if batch.undone == true { Text("Undone").font(.caption).foregroundStyle(.secondary) }
                else if batch.canUndo { undo }
            }
        }
        .padding(.vertical, 2)
    }

    private var undo: some View {
        Button {
            undoing = true
            Task { await AgentCenter.shared.undo(batch); undoing = false }
        } label: {
            HStack(spacing: 4) {
                if undoing { LoadingIndicator(diameter: 14) } else { Image(systemName: "arrow.uturn.backward") }
                Text("Undo")
            }
            .font(.footnote.weight(.semibold))
        }
        .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
        .disabled(undoing)
        .accessibilityIdentifier("agents.undo")
    }
}

private struct AgentResultLine: View {
    let result: AgentOpResult

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                title
                Spacer()
                status.foregroundStyle(.secondary)
            }
            .font(.subheadline)
            if let why = result.reasons?.first { Text(verbatim: why).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private var title: Text {
        switch result.op {
        case "set_favorite": Text("Favourites")
        case "set_captions": Text("Captions")
        case "create_album": Text("New album")
        case "rename_album": Text("Album renamed")
        case "add_to_album": Text("Added to an album")
        case "remove_from_album": Text("Removed from an album")
        case "name_person": Text("Person named")
        case "create_person": Text("New person")
        case "add_to_person": Text("Photos added to a person")
        case "remove_from_person": Text("Photos removed from a person")
        case "merge_people": Text("People merged")
        case "hide_person": Text("Person hidden")
        case "delete_items": Text("Delete items")
        case "free_up": Text("Free up space")
        case "delete_album": Text("Delete an album")
        case "cancel": Text("Change withdrawn")
        default: Text("Change")
        }
    }

    private var status: Text {
        switch result.status {
        case .applied: result.applied == 0 ? Text("Already so") : result.applied > 1 ? Text("\(result.applied) items") : Text("Done")
        case .partial: Text("\(result.applied) done, \((result.skipped ?? 0) + (result.rejected ?? 0)) skipped")
        case .skipped: Text("Skipped")
        case .rejected: Text("Not possible")
        case .declined: Text("Declined")
        case .cancelled: Text("Withdrawn")
        case .undone: Text("Undone")
        case .failed: Text("Failed")
        case .waiting: Text("Waiting for you")
        }
    }
}
