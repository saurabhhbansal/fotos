import SwiftUI
import Photos
#if canImport(MediaIntelligence)
import ImagePlayground
#endif

/// "Describe a change" without a key: Apple's Image Playground starts from the photo (iOS 27, iPhones with Apple
/// Intelligence). It makes pictures in a few fixed sizes only, so the result is a new photo and the old one stays.
struct PlaygroundButton: View {
    let photo: UIImage?
    let saved: (Error?) -> Void

    var body: some View {
        #if canImport(MediaIntelligence)
        if #available(iOS 27, *), let photo { PlaygroundSheetButton(photo: photo, saved: saved) }
        #endif
    }
}

#if canImport(MediaIntelligence)
@available(iOS 27, *)
private struct PlaygroundSheetButton: View {
    let photo: UIImage
    let saved: (Error?) -> Void
    @Environment(\.supportsImagePlayground) private var supported
    @State private var shown = false

    private var options: ImagePlaygroundOptions {
        var o = ImagePlaygroundOptions()
        o.creationStrategy = .editExisting
        o.sizeSpecification = .closest(to: CGSize(width: photo.size.width * photo.scale, height: photo.size.height * photo.scale))
        return o
    }

    var body: some View {
        if supported {
            Button("Use Image Playground", systemImage: "apple.image.playground") { shown = true }
                .buttonStyle(.glass).controlSize(.large).accessibilityIdentifier("editor.clean.playground")
                .imagePlaygroundSheet(isPresented: $shown, concepts: [], sourceImage: Image(uiImage: photo), onCompletion: keep,
                                      onAdaptiveImageGlyphCreation: { _ in }, onCancellation: nil)
                .imagePlaygroundGenerationStyle(.any, in: [.any])
                .imagePlaygroundOptions(options)
        }
    }

    /// The file is gone soon after this returns.
    private func keep(_ url: URL) {
        let data = Result { try Data(contentsOf: url) }
        Task {
            do {
                let data = try data.get()
                try await PHPhotoLibrary.shared().performChanges { PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil) }
                saved(nil)
            } catch { saved(error) }
        }
    }
}
#endif
