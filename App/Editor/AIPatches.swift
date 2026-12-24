import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The pictures of finished AI edits. Photos keeps the unedited photo, the settings (`EditState.patches`) and the result;
/// these files let the editor go on from the unedited photo later. Without a file (new iPhone) the finished photo is
/// simply taken as it is, see `PhotoEdits`.
enum AIPatchStore {
    nonisolated(unsafe) static var folder = URL.applicationSupportDirectory.appending(path: "Drime/ai-edits", directoryHint: .isDirectory)
    nonisolated(unsafe) private static let decoded = { let c = NSCache<NSString, CGImage>(); c.countLimit = 6; return c }()

    /// Only names this app gives: the settings could come from anywhere.
    private static func file(_ id: String) -> URL? {
        UUID(uuidString: id) == nil ? nil : folder.appending(path: id + ".jpg", directoryHint: .notDirectory)
    }
    static func save(_ jpeg: Data) throws -> String {
        let id = UUID().uuidString
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try jpeg.write(to: file(id)!, options: .atomic)
        return id
    }
    static func has(_ patches: [AIPatch]?) -> Bool {
        (patches ?? []).allSatisfy { file($0.id).map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
    }
    static func picture(_ id: String) -> CGImage? {
        if let c = decoded.object(forKey: id as NSString) { return c }
        guard let f = file(id), let s = CGImageSourceCreateWithURL(f as CFURL, nil),
              let c = CGImageSourceCreateImageAtIndex(s, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        decoded.setObject(c, forKey: id as NSString)
        return c
    }
    /// Edits that were thrown away before they were saved
    static func delete(_ ids: some Sequence<String>) {
        for id in ids { if let f = file(id) { try? FileManager.default.removeItem(at: f) }; decoded.removeObject(forKey: id as NSString) }
    }
}

/// What was marked, as a picture.
enum AIMask {
    /// rect: the part of the photo to show, in its pixels (y runs down). grow: pixels of the result added all around.
    private static func draw(_ strokes: [CleanStroke], photo: CGSize, rect: CGRect, size: CGSize, grow: CGFloat, in c: CGContext) {
        let kx = size.width / rect.width, ky = size.height / rect.height
        c.setLineCap(.round); c.setLineJoin(.round)
        for s in strokes {
            guard let first = s.points.first else { continue }
            func at(_ p: CGPoint) -> CGPoint {
                CGPoint(x: (p.x * photo.width - rect.minX) * kx, y: size.height - (p.y * photo.height - rect.minY) * ky)
            }
            let path = CGMutablePath()
            path.move(to: at(first))
            if s.points.count == 1 { path.addLine(to: at(first)) }      // a dot
            for p in s.points.dropFirst() { path.addLine(to: at(p)) }
            if s.filled == true { path.closeSubpath(); c.addPath(path); c.fillPath() }
            c.setLineWidth(CGFloat(s.width) * photo.width * kx + 2 * grow)
            c.addPath(path); c.strokePath()
        }
    }
    /// White on black
    static func gray(_ strokes: [CleanStroke], photo: CGSize, rect: CGRect, width: Int, height: Int, grow: CGFloat = 0) -> CGImage? {
        guard width > 0, height > 0, rect.width > 0, rect.height > 0,
              let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        let size = CGSize(width: width, height: height)
        c.setFillColor(gray: 0, alpha: 1); c.fill(CGRect(origin: .zero, size: size))
        c.setFillColor(gray: 1, alpha: 1); c.setStrokeColor(gray: 1, alpha: 1)
        draw(strokes, photo: photo, rect: rect, size: size, grow: grow, in: c)
        return c.makeImage()
    }
    /// White, see-through where it is marked (OpenAI)
    static func hole(_ strokes: [CleanStroke], photo: CGSize, rect: CGRect, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, rect.width > 0, rect.height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let size = CGSize(width: width, height: height)
        c.setFillColor(red: 1, green: 1, blue: 1, alpha: 1); c.fill(CGRect(origin: .zero, size: size))
        c.setBlendMode(.clear)
        draw(strokes, photo: photo, rect: rect, size: size, grow: 0, in: c)
        return c.makeImage()
    }
}

/// One edit on its way: the request for each model that may make it, and what is needed to put the answer into the photo.
struct AIJob: @unchecked Sendable {
    var models: [String] = []
    var call: @Sendable (String) throws -> AICall = { _ in throw EditError.render }
    let region: AIRegion
    let photo: CGSize
    let strokes: [CleanStroke]
    /// What was sent, small: the answer gets the same light and colours
    let sent: [UInt8]
    /// Extend and Reframe: the canvas, and (small) where the photo lies on it
    var canvas: AICanvas?
    var cover: [UInt8]?
}

enum AIPicture {
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let small = 128

    /// photo: the unedited photo with earlier AI edits, lower left corner at 0/0. Only pixels are sent: no place, date or name.
    static func job(_ photo: CIImage, strokes: [CleanStroke], text: String?, service: AIService, quality: AIQuality, key: String,
                    context: CIContext) throws -> AIJob {
        let size = photo.extent.size
        var marked: CGRect?
        if !strokes.isEmpty {
            guard let b = CleanStroke.box(strokes, in: size) else { throw EditError.render }
            marked = b
        }
        let region = AIRegion.plan(photo: size, marked: marked, for: service)
        let w = region.width, h = region.height, r = region.rect
        let part = photo.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -r.minX, y: -(size.height - r.maxY)))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / r.width, y: CGFloat(h) / r.height), highQualityDownsample: true)
            .cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        let picture = service == .google
            ? context.jpegRepresentation(of: part, colorSpace: sRGB, options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95])
            : context.pngRepresentation(of: part, format: .RGBA8, colorSpace: sRGB)
        guard let picture else { throw EditError.render }
        var mask: Data?
        if marked != nil {
            let m = service == .google ? AIMask.gray(strokes, photo: size, rect: r, width: w, height: h) : AIMask.hole(strokes, photo: size, rect: r, width: w, height: h)
            mask = m.flatMap(png)
            guard mask != nil else { throw EditError.render }
        }
        let isMarked = marked != nil, sentMask = mask
        return AIJob(models: service.models(quality), call: { model in
            try AIEdit.call(service, model: model, quality: quality, key: key, photo: picture, mask: sentMask,
                            prompt: AIEdit.prompt(text, marked: isMarked, for: service, model: model), region: region)
        }, region: region, photo: size, strokes: strokes, sent: pixels(part, context))
    }

    /// For the model on this iPhone: `strokes` is filled now. What else is marked nearby must not be continued into it.
    static func here(_ photo: CIImage, strokes: [CleanStroke], all: [CleanStroke], context: CIContext) throws -> (job: AIJob, image: CGImage, mask: CGImage) {
        let size = photo.extent.size
        guard let b = CleanStroke.box(strokes, in: size) else { throw EditError.render }
        let region = AIRegion.here(photo: size, marked: b), r = region.rect, all512 = CGRect(x: 0, y: 0, width: region.width, height: region.height)
        let part = photo.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -r.minX, y: -(size.height - r.maxY)))
            .transformed(by: CGAffineTransform(scaleX: all512.width / r.width, y: all512.height / r.height), highQualityDownsample: true)
            .cropped(to: all512)
        // wider than what `laid` puts into the photo, with its soft edge: no rest of the thing may shine through
        guard let image = context.createCGImage(part, from: all512, format: .RGBA8, colorSpace: sRGB),
              let mask = AIMask.gray(all, photo: size, rect: r, width: region.width, height: region.height, grow: 9) else { throw EditError.render }
        return (AIJob(region: region, photo: size, strokes: strokes, sent: pixels(part, context)), image, mask)
    }

    /// The photo in its place on a larger canvas, lower left corner at 0/0, and a mask: white where the photo is, soft
    /// towards the sides where something new follows.
    static func lying(_ photo: CIImage, on c: AICanvas) -> (photo: CIImage, mask: CIImage, size: CGSize) {
        let s = c.state, size = photo.extent.size, f = s.cropFrame(size), space = s.cropSpace(size), out = c.size(size)
        var up = photo
        for _ in 0..<(s.angle / 90 % 4) { up = up.oriented(.right) }
        if s.mirrored { up = up.oriented(.upMirrored) }
        up = up.transformed(by: CGAffineTransform(translationX: -up.extent.midX, y: -up.extent.midY))
        let e = up.extent, soft = max(e.width, e.height) * 0.005, over = space.beyond(f).map { $0 > 0.5 }
        // y runs up here: the top is the largest y
        func edge(_ side: Int) -> CGFloat { over[side] ? 3 * soft : -9 * soft }
        let full = CGRect(x: e.minX + edge(3), y: e.minY + edge(2), width: e.width - edge(3) - edge(1), height: e.height - edge(2) - edge(0))
        let room = e.insetBy(dx: -12 * soft, dy: -12 * soft)
        let mask = CIImage(color: .white).cropped(to: full).composited(over: CIImage(color: .black).cropped(to: room))
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: soft]).cropped(to: room)
        func laid(_ img: CIImage) -> CIImage {
            var img = img
            if s.perspV != 0 || s.perspH != 0 {
                let r = img.extent
                func corner(_ x: CGFloat, _ y: CGFloat) -> CIVector {
                    let q = space.warp(CropPoint(Double(x), -Double(y)))
                    return CIVector(x: CGFloat(q.x), y: -CGFloat(q.y))
                }
                img = img.applyingFilter("CIPerspectiveTransform", parameters: [
                    "inputTopLeft": corner(r.minX, r.maxY), "inputTopRight": corner(r.maxX, r.maxY),
                    "inputBottomRight": corner(r.maxX, r.minY), "inputBottomLeft": corner(r.minX, r.minY)])
            }
            return img.transformed(by: CGAffineTransform(translationX: -CGFloat(f.center.x), y: CGFloat(f.center.y))
                .concatenating(CGAffineTransform(rotationAngle: -CGFloat(f.turn)))
                .concatenating(CGAffineTransform(translationX: out.width / 2, y: out.height / 2)))
        }
        let all = CGRect(origin: .zero, size: out)
        return (laid(up).cropped(to: all), laid(mask).cropped(to: all).composited(over: CIImage(color: .black).cropped(to: all)), out)
    }

    /// Extend and Reframe: the photo on its canvas is sent, and which part of that is still free.
    static func job(_ photo: CIImage, canvas c: AICanvas, service: AIService, quality: AIQuality, key: String, context: CIContext) throws -> AIJob {
        let (lies, mask, size) = lying(photo, on: c)
        let region = AIRegion.plan(photo: size, marked: nil, for: service), r = region.rect
        let all = CGRect(x: 0, y: 0, width: region.width, height: region.height)
        func part(_ img: CIImage) -> CIImage {
            img.transformed(by: CGAffineTransform(translationX: -r.minX, y: -(size.height - r.maxY)))
                .transformed(by: CGAffineTransform(scaleX: all.width / r.width, y: all.height / r.height), highQualityDownsample: true)
                .cropped(to: all)
        }
        let picture = part(lies).composited(over: CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: all))
        let covered = part(mask).composited(over: CIImage(color: .black).cropped(to: all))
        let q = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95]
        let photoData = service == .google ? context.jpegRepresentation(of: picture, colorSpace: sRGB, options: q)
            : context.pngRepresentation(of: picture, format: .RGBA8, colorSpace: sRGB)
        let maskImage = service == .google ? covered.applyingFilter("CIColorInvert") : covered.applyingFilter("CIMaskToAlpha")
        guard let photoData, let maskData = context.pngRepresentation(of: maskImage, format: .RGBA8, colorSpace: sRGB) else { throw EditError.render }
        return AIJob(models: service.models(quality), call: { model in
            try AIEdit.call(service, model: model, quality: quality, key: key, photo: photoData, mask: maskData,
                            prompt: AIEdit.surroundings(for: service, model: model), region: region)
        }, region: region, photo: size, strokes: [], sent: pixels(picture, context), canvas: c, cover: pixels(covered, context))
    }

    /// The answer becomes a file and an entry for the settings.
    static func patch(_ answer: Data, _ job: AIJob, context: CIContext) throws -> AIPatch {
        guard let src = CGImageSourceCreateWithData(answer as CFData, nil), let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
              cg.width >= 64, cg.height >= 64 else { throw AIFailure(kind: .other, text: "The picture that came back can’t be read. Try again.") }
        return try patch(CIImage(cgImage: cg), job, context: context)
    }
    static func patch(_ picture: CIImage, _ job: AIJob, context: CIContext) throws -> AIPatch {
        var img = picture
        if !job.strokes.isEmpty || job.canvas != nil, let g = gain(job, pixels(img, context)) {
            img = img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: g[0], y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: g[1], z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: g[2], w: 0)])
        }
        guard let jpeg = context.jpegRepresentation(of: img, colorSpace: sRGB, options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.93])
        else { throw EditError.render }
        let r = job.region.rect, p = job.photo
        return AIPatch(id: try AIPatchStore.save(jpeg),
                       area: CGRect(x: r.minX / p.width, y: r.minY / p.height, width: r.width / p.width, height: r.height / p.height), strokes: job.strokes, canvas: job.canvas)
    }

    /// The photo with all AI edits. What was not marked stays the photo's own pixels.
    static func laid(_ patches: [AIPatch], on photo: CIImage) -> CIImage {
        var img = photo
        for p in patches {
            guard p.area.width > 0, p.area.height > 0 else { continue }
            let picture = AIPatchStore.picture(p.id)
            let onCanvas = p.canvas.map { lying(img, on: $0) }
            let e = onCanvas.map { CGRect(origin: .zero, size: $0.size) } ?? img.extent
            guard let cg = picture else { if let c = onCanvas { img = c.photo.composited(over: CIImage(color: .gray).cropped(to: e)) }; continue }
            let at = CGRect(x: e.minX + p.area.minX * e.width, y: e.minY + (1 - p.area.maxY) * e.height, width: p.area.width * e.width, height: p.area.height * e.height)
            func placed(_ c: CGImage) -> CIImage {
                CIImage(cgImage: c).clampedToExtent()
                    .transformed(by: CGAffineTransform(scaleX: at.width / CGFloat(c.width), y: at.height / CGFloat(c.height)), highQualityDownsample: true)
                    .transformed(by: CGAffineTransform(translationX: at.minX, y: at.minY)).cropped(to: at.intersection(e))
            }
            let new = placed(cg)
            if let c = onCanvas {
                img = c.photo.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: new, kCIInputMaskImageKey: c.mask]).cropped(to: e)
                continue
            }
            guard !p.strokes.isEmpty else { img = new.composited(over: img).cropped(to: e); continue }
            // the size of the photo only matters for its shape here
            let long = 1400 / max(p.area.width * e.width, p.area.height * e.height)
            let w = max(1, Int(p.area.width * e.width * long)), h = max(1, Int(p.area.height * e.height * long))
            let rect = CGRect(x: p.area.minX * e.width, y: p.area.minY * e.height, width: p.area.width * e.width, height: p.area.height * e.height)
            guard let m = AIMask.gray(p.strokes, photo: e.size, rect: rect, width: w, height: h, grow: 9) else { continue }
            let soft = placed(m).clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 4 / long]).cropped(to: at.intersection(e))
            img = new.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: img, kCIInputMaskImageKey: soft]).cropped(to: e)
        }
        return img
    }

    private static func png(_ c: CGImage) -> Data? {
        let out = NSMutableData()
        guard let d = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(d, c, nil)
        return CGImageDestinationFinalize(d) ? out as Data : nil
    }

    private static func pixels(_ img: CIImage, _ context: CIContext) -> [UInt8] {
        let e = img.extent, n = CGFloat(small)
        var px = [UInt8](repeating: 0, count: small * small * 4)
        let s = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)).clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: n / e.width, y: n / e.height), highQualityDownsample: true)
        context.render(s, toBitmap: &px, rowBytes: small * 4, bounds: CGRect(x: 0, y: 0, width: n, height: n), format: .RGBA8, colorSpace: sRGB)
        return px
    }

    /// Services shift light and colours a little. Around the marked part both pictures show the same thing: the factors
    /// (in linear light) that make them alike there.
    private static func gain(_ job: AIJob, _ got: [UInt8]) -> [CGFloat]? {
        func linear(_ v: UInt8) -> Double { let x = Double(v) / 255; return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        func factors(_ same: (Int) -> Bool) -> [CGFloat]? {
            var a = [0.0, 0, 0], b = [0.0, 0, 0], n = 0
            for i in 0..<(small * small) where same(i) {
                n += 1
                for k in 0..<3 { a[k] += linear(job.sent[i * 4 + k]); b[k] += linear(got[i * 4 + k]) }
            }
            guard n > 30 else { return nil }
            return (0..<3).map { CGFloat(min(1.25, max(0.8, (a[$0] / Double(n) + 0.002) / (b[$0] / Double(n) + 0.002)))) }
        }
        guard job.sent.count == got.count else { return nil }
        if let cover = job.cover { return cover.count == got.count ? factors { cover[$0 * 4] > 250 } : nil }
        func ring(_ grow: CGFloat) -> [UInt8]? {
            guard let m = AIMask.gray(job.strokes, photo: job.photo, rect: job.region.rect, width: small, height: small, grow: grow) else { return nil }
            var px = [UInt8](repeating: 0, count: small * small)
            let ok = px.withUnsafeMutableBytes { b -> Bool in
                guard let c = CGContext(data: b.baseAddress, width: small, height: small, bitsPerComponent: 8, bytesPerRow: small,
                                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                c.draw(m, in: CGRect(x: 0, y: 0, width: small, height: small)); return true
            }
            return ok ? px : nil
        }
        guard let near = ring(2), let far = ring(12) else { return nil }
        return factors { far[$0] > 127 && near[$0] < 10 }
    }
}
