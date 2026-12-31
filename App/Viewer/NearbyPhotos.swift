import MapKit
import SwiftUI

/// Other photos taken within a kilometre, for the map in the info. Looked for only when somebody asks.
@MainActor @Observable
final class NearbyPhotos {
    /// nil: not looked for yet. The closest first.
    private(set) var found: [MapMarkerDTO]?

    func look(around place: CLLocation, except id: String) async {
        let places = (try? await ImmichClient.shared.mapMarkers()) ?? []
        found = await Task.detached(priority: .userInitiated) { () -> [MapMarkerDTO] in
            var near: [(photo: MapMarkerDTO, away: CLLocationDistance)] = []
            for photo in places where photo.id != id {
                let away = place.distance(from: CLLocation(latitude: photo.lat, longitude: photo.lon))
                if away < 1000 { near.append((photo, away)) }
            }
            return near.sorted { $0.away < $1.away }.map(\.photo)
        }.value
    }

    /// Small pictures on the map, not more than can be told apart
    var pins: some MapContent {
        ForEach((found ?? []).prefix(25)) { m in
            Annotation("", coordinate: CLLocationCoordinate2D(latitude: m.lat, longitude: m.lon), anchor: .bottom) {
                let frame = RoundedRectangle(cornerRadius: 6)
                AssetThumb(id: m.id).frame(width: 30, height: 30).clipShape(frame).overlay { frame.stroke(.white, lineWidth: 2) }
            }
        }
    }
}

/// Below the map: the question, then the answer
struct NearbyRow: View {
    let nearby: NearbyPhotos
    let of: String
    let at: CLLocation
    /// Opens these photos as a page
    let open: ([String]) -> Void
    @Environment(AppModel.self) private var app

    var body: some View {
        Group {
            if let ids = nearby.found?.map(\.id) {
                if !ids.isEmpty {
                    Button { open(ids) } label: {
                        LabeledContent {
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        } label: {
                            Label("\(ids.count) Photos Nearby", systemImage: "mappin.and.ellipse")
                        }
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Button("Show Nearby Photos") {
                    Task {
                        await nearby.look(around: at, except: of)
                        if nearby.found?.isEmpty == true { app.toast(String(localized: "No other photos nearby")) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(.system(size: 15))
        .padding([.horizontal, .bottom], nearby.found?.isEmpty == true ? 0 : 14)
    }
}
