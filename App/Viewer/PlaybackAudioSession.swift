import AVFoundation

/// Video mit Ton auch bei Stummschalter wie Apple Fotos (Kategorie „Wiedergabe“); stumme Vorschauen im Raster
/// rufen das nie auf. Nach dem Ende wieder freigeben, damit Musik anderer Apps weiterläuft.
/// Idee aus dem Fork vands2013/HomeRoll (PlaybackAudioSession).
@MainActor enum PlaybackAudioSession {
    private static var active: Bool?

    /// Muted playback still needs an active session to observe volume changes.
    /// Allow other apps' audio to continue while the video is silent.
    static func activate(audible: Bool) {
        guard active != audible else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: audible ? [] : [.mixWithOthers])
            try session.setActive(true)
            active = audible
        } catch {
            active = nil
        }
    }

    static func release() {
        guard active != nil else { return }
        active = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
