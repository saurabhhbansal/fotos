import CoreGraphics
import Foundation
import ImageIO

/// Photos with a gain map (HDR photos of the iPhone): read so that their bright parts shine as in Photos. Checked on macOS
/// (scripts/check-hdr.swift), because the simulator never applies a gain map, whichever way a photo is read.
enum HDRPhoto {
    static func hasGainMap(_ src: CGImageSource) -> Bool {
        [kCGImageAuxiliaryDataTypeHDRGainMap, kCGImageAuxiliaryDataTypeISOGainMap].contains { CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, $0) != nil }
    }

    /// Upright, at most `maxPixels` long and ready to draw; nil: no photo with a gain map.
    static func decode(_ data: Data, maxPixels: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), hasGainMap(src) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                                            kCGImageSourceShouldCacheImmediately: true,
                                                            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                                                            kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR] as CFDictionary)
    }
}
