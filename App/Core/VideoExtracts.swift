import AVFoundation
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
            return (data, "jpg", .frame)
        }
    }

    /// "Save as Video": the motion of a Live Photo
    static func saveMotion(of a: Asset, app: AppModel, timeline: TimelineStore) async {
        let api = ImmichClient.shared
        guard let motion = a.livePhotoVideoId.flatMap({ api.videoURL($0) }) else { return }
        await extract(from: a, app: app, timeline: timeline, saved: "Saved as video", failed: "Couldn't save the video") {
            (try await api.data(motion), "mov", .video)
        }
    }

    private static func extract(from a: Asset, app: AppModel, timeline: TimelineStore, saved: String, failed: String,
                                _ make: () async throws -> (data: Data, ext: String, kind: MadeItem.Kind)) async {
        app.busy = "Saving …"
        let done: Bool
        do {
            let new = try await make()
            _ = try await MadeItem.add(new.data, ext: new.ext, from: a.id, as: new.kind)
            done = true
        } catch { done = false }
        app.busy = nil
        app.toast(done ? saved : failed)
        if done { await timeline.reload() }
    }
}
