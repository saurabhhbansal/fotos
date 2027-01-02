import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A picture to hand out without its place, or without its caption. What can be done without touching the pixels is done that way; else every frame,
/// the HDR map and the depth are written along. Whatever way: the result is looked at again, and nothing goes out that still says it.
enum CleanPicture {
    /// The place in words, which other apps write beside the coordinates (in IPTC, and the same in XMP)
    private static let placeNames: [CFString] = [
        kCGImagePropertyIPTCCity, kCGImagePropertyIPTCSubLocation, kCGImagePropertyIPTCProvinceState,
        kCGImagePropertyIPTCCountryPrimaryLocationName, kCGImagePropertyIPTCCountryPrimaryLocationCode,
        kCGImagePropertyIPTCContentLocationName, kCGImagePropertyIPTCContentLocationCode]
    private static let placeTags: Set<String> = ["City", "State", "Country", "CountryCode", "Location", "LocationCreated", "LocationShown"]
    /// Where a caption can stand
    private static let captionFields: [(block: CFString, field: CFString)] = [
        (kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCCaptionAbstract),
        (kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFImageDescription),
        (kCGImagePropertyExifDictionary, kCGImagePropertyExifUserComment),
        (kCGImagePropertyPNGDictionary, kCGImagePropertyPNGDescription),
        (kCGImagePropertyPNGDictionary, kCGImagePropertyPNGComment)]
    private static let captionTags: Set<String> = ["description", "ImageDescription", "UserComment"]
    private static let extras = [kCGImageAuxiliaryDataTypeHDRGainMap, kCGImageAuxiliaryDataTypeISOGainMap, kCGImageAuxiliaryDataTypeDepth, kCGImageAuxiliaryDataTypeDisparity,
                                 kCGImageAuxiliaryDataTypePortraitEffectsMatte]

    /// Unreadable counts as yes: it is not handed out then.
    static func says(_ f: URL, place: Bool, caption: Bool) -> Bool {
        guard let s = CGImageSourceCreateWithURL(f as CFURL, nil), CGImageSourceGetCount(s) > 0 else { return true }
        for i in 0..<CGImageSourceGetCount(s) {
            let p = CGImageSourceCopyPropertiesAtIndex(s, i, nil) as? [CFString: Any] ?? [:]
            if place {
                if let g = p[kCGImagePropertyGPSDictionary] as? [CFString: Any], g[kCGImagePropertyGPSLatitude] != nil || g[kCGImagePropertyGPSLongitude] != nil { return true }
                if let words = p[kCGImagePropertyIPTCDictionary] as? [CFString: Any], placeNames.contains(where: { words[$0] != nil }) { return true }
            }
            if caption, captionFields.contains(where: { (p[$0.block] as? [CFString: Any])?[$0.field] != nil }) { return true }
            if let m = CGImageSourceCopyMetadataAtIndex(s, i, nil), !paths(m, place: place, caption: caption).isEmpty { return true }
        }
        return false
    }

    /// Writes `file` to `new`. false: it can't be done (a RAW photo, for example), and nothing was left behind.
    static func write(_ file: URL, to new: URL, place: Bool, caption: Bool, jpeg: Bool) -> Bool {
        let fm = FileManager.default
        guard let s = CGImageSourceCreateWithURL(file as CFURL, nil), let type = CGImageSourceGetType(s), CGImageSourceGetCount(s) > 0 else { return false }
        func good() -> Bool { !says(new, place: !place, caption: !caption) }
        if !jpeg {
            if data(s, type, to: new, place: place, caption: caption), good(), kept(s, in: new) { return true }
            try? fm.removeItem(at: new)
        }
        if anew(s, type, to: new, place: place, caption: caption, jpeg: jpeg), good() { return true }
        try? fm.removeItem(at: new)
        return false
    }

    /// Only the description changes, the picture data stays as it is. Not every format can do that.
    private static func data(_ s: CGImageSource, _ type: CFString, to new: URL, place: Bool, caption: Bool) -> Bool {
        guard let d = CGImageDestinationCreateWithURL(new as CFURL, type, CGImageSourceGetCount(s), nil) else { return false }
        var options: [CFString: Any] = [:]
        if !place { options[kCGImageMetadataShouldExcludeGPS] = true }
        if let m = CGImageSourceCopyMetadataAtIndex(s, 0, nil).flatMap(CGImageMetadataCreateMutableCopy) {
            let out = paths(m, place: !place, caption: !caption)
            for p in out { CGImageMetadataRemoveTagWithPath(m, nil, p as CFString) }
            if !out.isEmpty { options[kCGImageDestinationMetadata] = m; options[kCGImageDestinationMergeMetadata] = false }
        }
        return CGImageDestinationCopyImageSource(d, s, options as CFDictionary, nil)
    }

    /// Decoded and written anew with only the data that may go along. (XMP is not taken over: a place or a caption could be in it, too.)
    private static func anew(_ s: CGImageSource, _ type: CFString, to new: URL, place: Bool, caption: Bool, jpeg: Bool) -> Bool {
        let animated = UTType(type as String).map { t in [UTType.gif, .png, .tiff].contains { t.conforms(to: $0) } } ?? false
        let frames = animated && !jpeg ? Array(0..<CGImageSourceGetCount(s)) : [CGImageSourceGetPrimaryImageIndex(s)]
        guard let d = CGImageDestinationCreateWithURL(new as CFURL, jpeg ? UTType.jpeg.identifier as CFString : type, frames.count, nil) else { return false }
        if frames.count > 1, let whole = CGImageSourceCopyProperties(s, nil) as? [CFString: Any] {     // how often it plays
            let plays = whole.filter { [kCGImagePropertyGIFDictionary, kCGImagePropertyPNGDictionary].contains($0.key) }
            if !plays.isEmpty { CGImageDestinationSetProperties(d, plays as CFDictionary) }
        }
        for i in frames {
            guard let picture = CGImageSourceCreateImageAtIndex(s, i, nil) else { return false }
            var p = CGImageSourceCopyPropertiesAtIndex(s, i, nil) as? [CFString: Any] ?? [:]
            func drop(_ block: CFString, _ fields: [CFString]) {
                guard var b = p[block] as? [CFString: Any] else { return }
                for f in fields { b.removeValue(forKey: f) }
                p[block] = b
            }
            if !place { p.removeValue(forKey: kCGImagePropertyGPSDictionary); drop(kCGImagePropertyIPTCDictionary, placeNames) }
            if !caption { for (block, field) in captionFields { drop(block, [field]) } }
            p[kCGImageDestinationLossyCompressionQuality] = 0.92
            CGImageDestinationAddImage(d, picture, p as CFDictionary)
        }
        if !jpeg { for t in extras { if let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(s, frames[0], t) { CGImageDestinationAddAuxiliaryDataInfo(d, t, info) } } }
        return CGImageDestinationFinalize(d)
    }

    /// HDR, depth and all frames are still there.
    private static func kept(_ s: CGImageSource, in new: URL) -> Bool {
        guard let n = CGImageSourceCreateWithURL(new as CFURL, nil), CGImageSourceGetCount(n) == CGImageSourceGetCount(s) else { return false }
        return extras.allSatisfy { CGImageSourceCopyAuxiliaryDataInfoAtIndex(s, 0, $0) == nil || CGImageSourceCopyAuxiliaryDataInfoAtIndex(n, 0, $0) != nil }
    }

    /// Where the metadata says it ("exif:GPSLatitude", "dc:description" …)
    private static func paths(_ m: CGImageMetadata, place: Bool, caption: Bool) -> [String] {
        var out: [String] = []
        CGImageMetadataEnumerateTagsUsingBlock(m, nil, nil) { path, tag in
            let name = CGImageMetadataTagCopyName(tag) as String? ?? ""
            if place && (name.hasPrefix("GPS") || placeTags.contains(name)) || caption && captionTags.contains(name) { out.append(path as String) }
            return true
        }
        return out
    }
}
