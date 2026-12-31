import AVFoundation
import CoreLocation
import UIKit

/// A part of a video or a Live Photo as an item of its own, with the time and place of what it comes from.
extension AssetActions {
    /// "Save Frame as Photo"
    static func saveFrame(of a: Asset, at seconds: Double, app: AppModel, timeline: TimelineStore) async {
        await extract(from: a, app: app, timeline: timeline, saved: "Video frame saved as photo", failed: "Couldn't save the video frame") {
            let movie = try await MediaSource.shared.namedOriginal(a.id, edited: true)
            defer { if movie.temporary { try? FileManager.default.removeItem(at: movie.url) } }
            let camera = AVAssetImageGenerator(asset: AVURLAsset(url: movie.url))
            camera.appliesPreferredTrackTransform = true
            (camera.requestedTimeToleranceBefore, camera.requestedTimeToleranceAfter) = (.zero, .zero)     // this frame, not one near it
            let picture = try await camera.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
            guard let data = UIImage(cgImage: picture).jpegData(compressionQuality: 0.95) else { throw EditError.render }
            return Extract(data: data, ending: "_frame.jpg", mime: "image/jpeg")
        }
    }

    /// "Save as Video": the motion of a Live Photo
    static func saveMotion(of a: Asset, app: AppModel, timeline: TimelineStore) async {
        let api = ImmichClient.shared
        guard let motion = a.livePhotoVideoId.flatMap({ api.videoURL($0) }) else { return }
        await extract(from: a, app: app, timeline: timeline, saved: "Saved as video", failed: "Couldn't save the video") {
            Extract(data: try await api.data(motion), ending: "_video.mov", mime: "video/quicktime")
        }
    }

    private struct Extract { let data: Data, ending: String, mime: String }

    private static func extract(from a: Asset, app: AppModel, timeline: TimelineStore, saved: String, failed: String,
                                _ make: () async throws -> Extract) async {
        app.busy = "Saving …"
        let done: Bool
        do {
            let new = try await make(), source = try await ImmichClient.shared.asset(a.id)
            let name = ((source.originalFileName ?? "Video") as NSString).deletingPathExtension + new.ending
            let id = try await ImmichClient.shared.upload(new.data, filename: name, created: source.fileCreatedAt, mime: new.mime,
                                                          place: source.exifInfo?.place.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) })
            await PrivateHide.inherit(from: a.id, to: id)
            done = true
        } catch { done = false }
        app.busy = nil
        app.toast(done ? saved : failed)
        if done { await timeline.reload() }
    }
}
