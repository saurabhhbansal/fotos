import Foundation

/// May this version take originals off the iPhone? A newer one, on another device of the library, can have added a cloud this one
/// can't check: then nothing is freed and no hide finished until the app is updated (fotos#233, answer 43). So far only Drime.
@MainActor
enum CloudGate {
    static let reason = String(localized: "Your library uses a cloud that isn’t connected in this app. Connect it, or update Fotos, to free up space.")

    /// Asked in Drime right before originals are removed. nil: Drime can't be reached. Whether each cloud has the photos is
    /// asked separately (`Clouds.holding`).
    static func mayRemove() async -> Bool? {
        let api = DrimeAPI.shared
        do {
            guard let root = try await DrimeLayout.shared.findRoot() else { return true }
            var library = SharedLibrary(), unread = false
            for f in try await api.children(of: root) where !f.isFolder && SharedLibrary.matches(f.name) {
                do {
                    if let l = SharedLibrary.read(try await api.data(f.hash)) { library.add(l) } else { unread = true }
                } catch DrimeError.http(404, _) {}      // listed, but its content is gone
            }
            let held = unread || library.holdsOriginals(device: Devices.shared.id) { $0.kind == "drime" || Clouds.shared.has($0.id) }
            if held { Log.note("clouds: the library uses a cloud this version can't check, originals stay") }
            return !held
        } catch {
            return nil
        }
    }
}
