import SwiftUI

/// "Edit" of a memory: its photos as a list, to be moved, taken out and added to.
struct MemoryArranger: View {
    @State var photos: [Asset]
    let save: ([Asset]) -> Void
    @Environment(TimelineStore.self) private var timeline
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    private var enough: Bool { photos.count > 2 }

    var body: some View {
        NavigationStack {
            List {
                ForEach(photos) { row($0) }
                    .onDelete { photos.remove(atOffsets: $0) }
                    .onMove { photos.move(fromOffsets: $0, toOffset: $1) }
                if !enough { Text("A memory needs at least 3 photos.").font(.footnote).foregroundStyle(.orange) }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Edit Memory").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { save(photos); dismiss() }.fontWeight(.bold).disabled(!enough)
                }
                ToolbarItem(placement: .bottomBar) { Button("Add Photos", systemImage: "plus") { adding = true } }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $adding) {
            PhotoPicker(exclude: Set(photos.map(\.id))) { ids in
                let found = Dictionary(uniqueKeysWithValues: timeline.assets(ids).map { ($0.id, $0) })
                photos += ids.compactMap { found[$0] }      // as they were chosen
            }
        }
    }

    private func row(_ a: Asset) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: Fmt.dayLongMonthYear.string(from: a.date)).font(.subheadline)
                if let city = a.city { Text(verbatim: city).font(.caption).foregroundStyle(.secondary) }
            }
        } icon: {
            GridCell(asset: a).frame(width: 56, height: 56).clipShape(.rect(cornerRadius: 6))
        }
        .labelStyle(PictureRow())
    }
    /// (a list would shrink the picture to the size of a symbol)
    private struct PictureRow: LabelStyle {
        func makeBody(configuration c: Configuration) -> some View { HStack(spacing: 12) { c.icon; c.title } }
    }
}
