import Photos

/// Notices new photos and screenshots while the app is open, or still working after it was left, and has them backed up right away.
final class PhotosWatch: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    static let shared = PhotosWatch()

    /// Counts the changes Photos reports; both only on the main thread
    @MainActor private var changes = 0
    @MainActor private var watching = false

    /// Does nothing without access to Photos, so it can be called again once there is some.
    @MainActor func start() {
        if watching { return }
        guard [.authorized, .limited].contains(PHPhotoLibrary.authorizationStatus(for: .readWrite)) else { return }
        watching = true
        PHPhotoLibrary.shared().register(self)
        PhotoIndex.shared.start()
    }

    func photoLibraryDidChange(_ change: PHChange) {
        Task { await settle() }
    }

    /// Photos reports in bursts: the backup looks once there was nothing new for two seconds.
    @MainActor private func settle() async {
        changes += 1
        let seen = changes
        try? await Task.sleep(for: .seconds(2))
        let engine = BackupEngine.shared
        // a photo that was recovered gets its files back before the backup takes it for a new one
        if seen == changes { await GalleryDeletions.shared.look() }
        if seen == changes, engine.running || LongWork.inFrontOrGranted { engine.photosChanged() }
    }
}
