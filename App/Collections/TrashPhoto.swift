import UIKit
import ImageIO

/// No shared thumbnail cache for private albums. Downsample directly from the temporary
/// download so opening a large photo doesn't also keep its original bytes in memory.
enum TrashPhoto {
    static func load(_ entry: DrimeEntry, preview: Bool) async -> UIImage? {
        let api = DrimeAPI.shared
        guard !Task.isCancelled, var request = try? api.downloadRequest(entry.hash) else { return nil }
        let large = (entry.fileSize ?? .max) > 5 * 1024 * 1024
        if !preview {
            // Skip cells that move off screen during a fast scroll.
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return nil }
            if large { request.setValue("bytes=0-262143", forHTTPHeaderField: "Range") }
        }
        if let result = await read(request, edge: preview ? 2000 : 400) { return result }
        guard !preview, large, !Task.isCancelled else { return nil }
        // No embedded preview. Permit a complete thumbnail source on unmetered
        // connections, but wait for an explicit tap for very large originals.
        guard let size = entry.fileSize, size <= 32 * 1024 * 1024 else { return nil }
        request.setValue(nil, forHTTPHeaderField: "Range")
        request.allowsExpensiveNetworkAccess = false
        request.allowsConstrainedNetworkAccess = false
        return await read(request, edge: 400)
    }

    private static func read(_ request: URLRequest, edge: Int) async -> UIImage? {
        guard let (file, response) = try? await DrimeAPI.shared.session.download(for: request) else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }
        guard !Task.isCancelled, let http = response as? HTTPURLResponse,
              http.statusCode == 200 || http.statusCode == 206,
              let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        // A partial JPEG may decode to a mostly blank image. Only use its embedded thumbnail.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: http.statusCode == 200,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: edge
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}
