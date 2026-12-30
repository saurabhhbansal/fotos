import Photos
import PhotosUI
import SwiftUI

/// How much of the Photos library iOS lets the app see. With some photos only, albums are not visible at all, and a photo
/// that can't be seen may still be there: "not visible" is never "deleted" (`full` before anything is concluded from absence).
@MainActor @Observable
final class PhotoAccess {
    static let shared = PhotoAccess()
    private(set) var state = PhotoAccess.now
    /// With some photos allowed: how many
    private(set) var count = 0

    var some: Bool { state == .limited }
    var none: Bool { state == .denied || state == .restricted }
    /// Asked, and not everything can be seen
    var missing: Bool { some || none }

    /// Every photo and every album can be seen
    nonisolated static var full: Bool { now == .authorized }

    nonisolated private static var now: PHAuthorizationStatus {
        #if DEBUG && targetEnvironment(simulator)
        // the simulator can't be told to allow some photos only
        switch ProcessInfo.processInfo.environment["HR_PHOTO_ACCESS"] {
        case "some": return .limited
        case "none": return .denied
        default: break
        }
        #endif
        return PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    private init() {
        // changed in Settings: the app comes back to the front
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PhotoAccess.shared.refresh() }
        }
        refresh()
    }

    func refresh() {
        if state != Self.now { state = Self.now }
        guard some else { return }
        Task {
            let n = await Task.detached(priority: .utility) { PHAsset.fetchAssets(with: PhotoIndex.fetchOptions(hidden: true)).count }.value
            if n != count { count = n }
        }
    }

    /// iOS' own page for adding and removing photos
    func choose() {
        guard let top = ShareService.topController() else { return }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: top) { _ in
            Task { @MainActor in PhotoAccess.shared.refresh() }
        }
    }

    /// Only the Settings app can allow all photos once the question has been answered.
    func openSettings() {
        if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
    }

    var title: String {
        if none { return L("Fotos can’t see the photos on this iPhone") }
        return count == 1 ? L("Fotos sees 1 photo") : String(localized: "Fotos sees \(count.formatted()) photos")
    }
}

/// Over the library while only some photos are allowed
struct PhotoAccessBar: View {
    static let height: CGFloat = 44
    @State private var access = PhotoAccess.shared

    var body: some View {
        HStack(spacing: 14) {
            Text(verbatim: access.title).foregroundStyle(.primary).monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("access.count")
            Button("Choose More") { access.choose() }.accessibilityIdentifier("access.choose")
            Button("Allow All") { access.openSettings() }.accessibilityIdentifier("access.all")
        }
        .font(.system(size: 15, weight: .medium))
        .lineLimit(1).minimumScaleFactor(0.7)
        .buttonStyle(.borderless)
        .padding(.horizontal, 16)
        .frame(height: Self.height)
        .glassEffect(.regular, in: .capsule)
        .frame(maxWidth: 560)
        .padding(.horizontal, 12)
        .onChange(of: PhotoIndex.shared.version) { access.refresh() }
    }
}

/// The same in a list (Backup)
struct PhotoAccessSection: View {
    @State private var access = PhotoAccess.shared

    var body: some View {
        if access.missing {
            Section {
                Text(verbatim: access.title).accessibilityIdentifier("access.count")
                if access.some { Button("Choose More") { access.choose() }.accessibilityIdentifier("access.choose") }
                Button(access.some ? "Allow All" : "Open Settings") { access.openSettings() }.accessibilityIdentifier("access.all")
            } footer: {
                Text(access.some ? "Only these photos are shown and backed up. Your albums can only be seen with access to all photos."
                     : "Nothing from this iPhone is shown or backed up. What is in Drime can still be seen.")
            }
        }
    }
}

/// On a page that can't be complete without all photos: why, and the way to change it
struct PhotoAccessNote: View {
    let text: LocalizedStringKey
    @State private var access = PhotoAccess.shared

    var body: some View {
        if access.missing {
            VStack(alignment: .leading, spacing: 6) {
                Text(text).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("access.note")
                Button("Allow All Photos in Settings") { access.openSettings() }.font(.subheadline.weight(.semibold))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
