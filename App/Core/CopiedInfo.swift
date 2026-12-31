import SwiftUI

/// Date and place taken from one photo, to be put on others. Kept until the app is closed.
@MainActor @Observable
final class CopiedInfo {
    static let shared = CopiedInfo()
    struct Place { var latitude: Double, longitude: Double }
    private(set) var date: Date?
    private(set) var place: Place?

    func takeDate(of a: Asset, app: AppModel) {
        date = a.date
        app.toast("Date & time copied")
    }

    func takePlace(of a: Asset, app: AppModel) async {
        guard let found = try? await ImmichClient.shared.asset(a.id).exifInfo?.place else {
            app.toast("This photo has no location")
            return
        }
        place = found
        app.toast("Location copied")
    }

    /// Everything in `assets` gets the copied time, as the clock showed it where the photo was taken
    func putDate(on assets: [Asset], app: AppModel, timeline: TimelineStore) async {
        guard let date else { return }
        await put(["dateTimeOriginal": DateParsing.wallText(date)], on: assets, timeline: timeline) {
            app.toast(assets.count > 1 ? "Date & time pasted on \(assets.count) items" : "Date & time pasted")
        }
    }

    func putPlace(on assets: [Asset], app: AppModel, timeline: TimelineStore) async {
        guard let place else { return }
        await put(["latitude": place.latitude, "longitude": place.longitude], on: assets, timeline: timeline) {
            app.toast(assets.count > 1 ? "Location pasted on \(assets.count) items" : "Location pasted")
        }
    }

    private func put(_ fields: [String: Any], on assets: [Asset], timeline: TimelineStore, done: () -> Void) async {
        // items of iCloud Shared Albums can't be changed, and one of them would stop all the others
        let own = assets.map(\.id).filter { !PhotoIndex.shared.isShared($0) }
        if !own.isEmpty { try? await ImmichClient.shared.update(own, fields) }
        done()
        try? await Task.sleep(for: .seconds(2))      // Photos tells about the change a little later
        await timeline.reload()
    }
}

extension AssetDTO.ExifDTO {
    var place: CopiedInfo.Place? {
        guard let latitude, let longitude else { return nil }
        return .init(latitude: latitude, longitude: longitude)
    }
}

/// "Copy & Paste" in the menus of photos
struct CopiedInfoMenu: View {
    let assets: [Asset]
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    private var copied: CopiedInfo { .shared }

    var body: some View {
        Menu("Copy & Paste", systemImage: "doc.on.clipboard") {
            if let only = assets.first, assets.count == 1 {
                Button("Copy Date & Time", systemImage: "calendar") { copied.takeDate(of: only, app: app) }
                Button("Copy Location", systemImage: "mappin") { Task { await copied.takePlace(of: only, app: app) } }
            }
            Button("Paste Date & Time", systemImage: "calendar.badge.plus") {
                Task { await copied.putDate(on: assets, app: app, timeline: timeline) }
            }
            .shown(copied.date != nil)
            Button("Paste Location", systemImage: "mappin.and.ellipse") {
                Task { await copied.putPlace(on: assets, app: app, timeline: timeline) }
            }
            .shown(copied.place != nil)
        }
    }
}

private extension View {
    @ViewBuilder func shown(_ on: Bool) -> some View { if on { self } }
}
