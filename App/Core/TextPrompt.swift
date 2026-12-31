import SwiftUI

/// Asks for a short text on a small sheet. Not an alert: on some iPhones the keyboard never came up for the text field in one.
struct TextPrompt: View {
    let title: String
    let placeholder: String
    /// What stands there at first
    @State var text: String
    /// Gets the text without spaces around it; never an empty one
    let done: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var typing: Bool
    private var trimmed: String { text.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        NavigationStack {
            Form { field }
                .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save", action: finish).fontWeight(.bold).disabled(trimmed.isEmpty)
                    }
                }
        }
        .presentationDetents([.height(200)])
    }

    private var field: some View {
        TextField(placeholder, text: $text).focused($typing).submitLabel(.done).onSubmit(finish)
            .task {
                try? await Task.sleep(for: .seconds(0.35))      // the sheet has to have arrived
                typing = true
            }
    }

    private func finish() {
        guard !trimmed.isEmpty else { return }
        done(trimmed)
        dismiss()
    }
}
