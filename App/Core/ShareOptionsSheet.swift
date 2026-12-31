import SwiftUI

/// What goes along when photos are shared. Stays as it was chosen, also for the next time.
struct ShareOptions: Codable, Equatable {
    var location = true
    var captions = true
    /// JPEG and H.264, which open everywhere, instead of HEIC and HEVC
    var compatible = false
    /// The photo as it was taken, without edits
    var unedited = false

    /// The file can't go out as it is
    var needsProcessing: Bool { compatible || !(location && captions) }

    private static let key = "shareOptions"
    static var saved: ShareOptions {
        get {
            guard let data = UserDefaults.standard.data(forKey: key) else { return ShareOptions() }
            return (try? JSONDecoder().decode(ShareOptions.self, from: data)) ?? ShareOptions()
        }
        set { if let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: key) } }
    }
}

/// "Share Options…": chosen first, shared right after
struct ShareOptionsSheet: View {
    let ids: [String]
    @State private var options = ShareOptions.saved
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(options.location ? "Location is included" : "Location not included",
                          systemImage: options.location ? "location.fill" : "location.slash").foregroundStyle(.secondary)
                }
                Section("Include") {
                    Toggle("Location", isOn: $options.location)
                    Toggle("Captions", isOn: $options.captions)
                }
                Section {
                    Picker("Format", selection: $options.compatible) {
                        Text("Current").tag(false)
                        Text("Most Compatible").tag(true)
                    }
                    Toggle("Unedited Original", isOn: $options.unedited)
                } footer: {
                    Text("Most Compatible turns photos into JPEG and videos into H.264, which open everywhere.")
                }
            }
            .navigationTitle("Options").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Share", action: share).fontWeight(.bold) }
            }
        }
    }

    private func share() {
        ShareOptions.saved = options
        dismiss()
        Task {
            try? await Task.sleep(for: .seconds(0.4))       // this sheet has to be gone before the next one comes
            await ShareService.share(ids, app: app)
        }
    }
}
