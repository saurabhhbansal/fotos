import AVFoundation

/// Video mit Ton auch bei Stummschalter wie Apple Fotos (Kategorie „Wiedergabe“); stumme Vorschauen im Raster
/// rufen das nie auf. Nach dem Ende wieder freigeben, damit Musik anderer Apps weiterläuft.
/// Idee aus dem Fork vands2013/HomeRoll (PlaybackAudioSession).
///
/// iOS answers `setActive` only when the audio hardware has started or stopped, which can take half a second. So it runs
/// on a queue of its own, in order: a video that is swiped away must not hold up its own animation.
@MainActor enum PlaybackAudioSession {
    private static var active: Bool?
    private static let queue = DispatchQueue(label: "playback-audio", qos: .userInitiated)

    /// Muted playback still needs an active session to observe volume changes.
    /// Allow other apps' audio to continue while the video is silent.
    static func activate(audible: Bool) {
        guard active != audible else { return }
        active = audible
        queue.async {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playback, mode: .moviePlayback, options: audible ? [] : [.mixWithOthers])
                try session.setActive(true)
            } catch {
                DispatchQueue.main.async { if active == audible { active = nil } }
            }
        }
    }

    /// For a film without sound outside the viewer: the first player of an app otherwise stops other apps' music, even a muted one.
    /// `then`: once that is settled
    static func quiet(_ then: @escaping @MainActor @Sendable () -> Void) {
        guard active == nil else { return then() }
        queue.async {
            let session = AVAudioSession.sharedInstance()
            if !session.categoryOptions.contains(.mixWithOthers), session.category != .ambient { try? session.setCategory(.ambient) }
            DispatchQueue.main.async { then() }
        }
    }

    static func release() {
        guard active != nil else { return }
        active = nil
        // the player has only just been paused; iOS refuses while its sound still runs
        queue.async {
            guard (try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)) == nil else { return }
            queue.asyncAfter(deadline: .now() + 0.5) {
                DispatchQueue.main.async {
                    guard active == nil else { return }
                    queue.async { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
                }
            }
        }
    }
}
