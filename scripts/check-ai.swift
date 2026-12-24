import Foundation
#if RENDER
import CoreGraphics
import CoreImage
#endif

// Editing with an AI service: what is sent, what comes back.
//   swiftc App/Editor/EditState.swift App/Editor/CropMath.swift App/Editor/AIEdit.swift scripts/check-ai.swift
// On a Mac add App/Editor/AIPatches.swift and -D RENDER: then the pictures that are sent and put together are checked too.

#if !canImport(Darwin)
extension String { init(localized s: String) { self = s } }
#endif

@main
enum CheckAI {
    nonisolated(unsafe) static var checks = 0
    static func check(_ ok: @autoclosure () -> Bool, _ what: @autoclosure () -> String, line: Int = #line) {
        checks += 1
        guard ok() else { print("FAILED line \(line): \(what())"); exit(1) }
    }

    static func main() throws {
        regions(); try calls(); answers(); try marks()
        #if RENDER
        try Pictures.run()
        #endif
        print("Passed", checks, "AI editing checks")
    }

    static func inside(_ a: CGRect, _ b: CGRect) -> Bool { a.minX >= b.minX - 1 && a.minY >= b.minY - 1 && a.maxX <= b.maxX + 1 && a.maxY <= b.maxY + 1 }

    static func regions() {
        let photos = [CGSize(width: 4032, height: 3024), .init(width: 3024, height: 4032), .init(width: 8064, height: 6048), .init(width: 640, height: 480),
                      .init(width: 1290, height: 2796), .init(width: 12000, height: 2500), .init(width: 2000, height: 12000), .init(width: 1000, height: 1000), .init(width: 3, height: 2)]
        for p in photos { for s in AIService.allCases {
            let all = CGRect(origin: .zero, size: p)
            for x in stride(from: 0.0, through: 0.9, by: 0.15) { for y in stride(from: 0.0, through: 0.9, by: 0.15) { for w in [0.01, 0.1, 0.5, 1] { for h in [0.01, 0.3, 1] {
                let m = CGRect(x: x * p.width, y: y * p.height, width: w * p.width, height: h * p.height).intersection(all)
                let r = AIRegion.plan(photo: p, marked: m, for: s)
                check(inside(m, r.rect), "the marked part is sent \(p) \(m) \(r)")
                shape(r, s)
            } } } }
            let r = AIRegion.plan(photo: p, marked: nil, for: s)
            check(inside(all, r.rect), "the whole photo is sent \(p) \(r)")
            shape(r, s)
        } }
        // a small thing in a large photo: only its surroundings leave the iPhone, in full sharpness
        let r = AIRegion.plan(photo: photos[2], marked: CGRect(x: 4000, y: 3000, width: 200, height: 150), for: .google)
        check(r.rect.width == 1024 && r.rect.height == 1024 && r.width == 1024 && r.rect.contains(CGRect(x: 4000, y: 3000, width: 200, height: 150)), "small part \(r)")
        // 4:3 is sent as it is
        check(AIRegion.plan(photo: photos[0], marked: nil, for: .google).rect == CGRect(origin: .zero, size: photos[0]), "nothing added")
    }
    static func shape(_ r: AIRegion, _ s: AIService) {
        let is_ = Double(r.width) / Double(r.height), want = Double(r.rect.width / r.rect.height)
        if min(r.width, r.height) > 100 { check(abs(is_ / want - 1) < 0.03, "same shape \(r)") }
        if s == .openAI {
            check(r.width % 16 == 0 && r.height % 16 == 0 && max(r.width, r.height) <= 3840, "OpenAI's sizes \(r)")
            check((655_360...8_294_400).contains(r.width * r.height) && is_ <= 3.05 && is_ >= 1 / 3.05, "OpenAI's limits \(r)")
        } else {
            let v = r.ratio.split(separator: ":").compactMap { Double($0) }
            check(v.count == 2 && abs(v[0] / v[1] / want - 1) < 0.01, "Google's shape \(r)")
        }
    }

    static func calls() throws {
        let key = "not-a-real-key-0123456789", jpeg = Data([0xFF, 0xD8, 1, 2]), png = Data([0x89, 0x50, 3, 4])
        let region = AIRegion.plan(photo: CGSize(width: 4032, height: 3024), marked: CGRect(x: 10, y: 10, width: 50, height: 50), for: .google)
        let g = try AIEdit.call(.google, quality: .fast, key: key, photo: jpeg, mask: png, prompt: "a \"b\"", region: region)
        check(g.url.absoluteString == "https://generativelanguage.googleapis.com/v1/models/gemini-nano-banana-2.1:generateContent", "Google's address")
        check(g.headers["x-goog-api-key"] == key && g.headers["Authorization"] == nil && !g.url.absoluteString.contains(key), "the key is in the header only")
        let o = try JSONSerialization.jsonObject(with: g.body!) as! [String: Any]
        let parts = ((o["contents"] as! [[String: Any]])[0]["parts"] as! [[String: Any]])
        check(parts.count == 3 && parts[0]["text"] as? String == "a \"b\"", "text, photo, mask")
        check((parts[1]["inline_data"] as! [String: String]) == ["mime_type": "image/jpeg", "data": jpeg.base64EncodedString()], "photo")
        check((parts[2]["inline_data"] as! [String: String])["mime_type"] == "image/png", "mask")
        let config = o["generationConfig"] as! [String: Any]
        check((config["imageConfig"] as! [String: String]) == ["aspectRatio": region.ratio, "imageSize": "1K"], "shape and size")
        check(!String(decoding: g.body!, as: UTF8.self).contains(key), "no key in the body")

        let a = try AIEdit.call(.openAI, quality: .best, key: key, photo: png, mask: png, prompt: "x", region: region, boundary: "B")
        let text = String(decoding: a.body!, as: UTF8.self)
        check(a.url.absoluteString == "https://api.openai.com/v1/images/edits" && a.headers["Authorization"] == "Bearer " + key, "OpenAI's address")
        check(a.headers["Content-Type"] == "multipart/form-data; boundary=B" && text.hasPrefix("--B\r\n") && text.hasSuffix("\r\n--B--\r\n"), "form")
        check(text.contains("name=\"model\"\r\n\r\ngpt-image-2.6-sunburst\r\n") && text.contains("name=\"size\"\r\n\r\n1024x1024\r\n"), "fields")
        check(text.contains("name=\"image[]\"; filename=\"photo.png\"") && text.contains("name=\"mask\"; filename=\"mask.png\"") && !text.contains(key), "files")
        let none = try AIEdit.call(.openAI, quality: .fast, key: key, photo: png, mask: nil, prompt: "x", region: region)
        check(!String(decoding: none.body!, as: UTF8.self).contains("mask"), "no mask")
        for s in AIService.allCases { for q in AIQuality.allCases {
            let t = AIEdit.test(s, quality: q, key: key)
            check(t.method == "GET" && t.body == nil && t.url.host == s.host && !t.url.absoluteString.contains(key), "key test")
        } }
        check(AIService.clean("  \(key)\n") == key && AIService.clean("short") == nil && AIService.clean("two words in a key 123") == nil && AIService.clean(key + "\r\nX: y") == nil, "pasted key")
        for s in AIService.allCases {
            check(AIEdit.prompt(nil, marked: true, for: s).contains("Remove") && AIEdit.prompt("  ", marked: true, for: s).contains("Remove"), "clean up")
            check(AIEdit.prompt(" a red door ", marked: true, for: s).contains("like this: a red door\n"), "change a part")
            check(AIEdit.prompt("more blue sky", marked: false, for: s).contains("more blue sky") && !AIEdit.prompt("x", marked: false, for: s).contains("mask"), "change the photo")
        }
    }

    static func answers() {
        func kind(_ s: AIService, _ status: Int, _ json: String) -> (AIFailure.Kind?, Data?, String) {
            do { return (nil, try AIEdit.picture(s, status: status, Data(json.utf8)), "") } catch { let f = error as! AIFailure; return (f.kind, nil, f.text) }
        }
        let pic = Data("picture".utf8), b = pic.base64EncodedString()
        check(kind(.google, 200, #"{"candidates":[{"content":{"parts":[{"thought":true,"inlineData":{"mimeType":"image/png","data":"AAAA"}},{"text":"ok"},{"inlineData":{"mimeType":"image/png","data":"\#(b)"}}]},"finishReason":"STOP"}]}"#).1 == pic, "Google's picture")
        check(kind(.google, 200, #"{"candidates":[{"content":{"parts":[{"thought":true,"inlineData":{"data":"AAAA"}}]},"finishReason":"STOP"}]}"#).0 == .other, "a draft is not the picture")
        check(kind(.google, 200, #"{"promptFeedback":{"blockReason":"PROHIBITED_CONTENT"}}"#).0 == .declined, "blocked question")
        check(kind(.google, 200, #"{"candidates":[{"finishReason":"IMAGE_SAFETY"}]}"#).0 == .declined, "blocked answer")
        check(kind(.google, 200, #"{"candidates":[{"content":{"parts":[{"text":"no"}]},"finishReason":"STOP"}]}"#).0 == .other, "only text")
        check(kind(.google, 200, "nonsense").0 == .other, "nonsense")
        check(kind(.google, 400, #"{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}"#).0 == .key, "wrong key")
        check(kind(.google, 429, #"{"error":{"code":429,"message":"Quota exceeded","status":"RESOURCE_EXHAUSTED"}}"#).0 == .limit, "limit")
        check(kind(.openAI, 200, #"{"created":0,"data":[{"b64_json":"\#(b)"}]}"#).1 == pic, "OpenAI's picture")
        let bad = kind(.openAI, 401, #"{"error":{"message":"Incorrect API key provided: sk-abc***xyz.","type":"invalid_request_error","code":"invalid_api_key"}}"#)
        check(bad.0 == .key && !bad.2.contains("sk-"), "wrong key")
        check(kind(.openAI, 429, #"{"error":{"message":"You exceeded your current quota","type":"insufficient_quota","code":"insufficient_quota"}}"#).0 == .limit, "no credit")
        check(kind(.openAI, 400, #"{"error":{"message":"rejected","type":"image_generation_user_error","code":"moderation_blocked"}}"#).0 == .declined, "declined")
        let org = kind(.openAI, 403, #"{"error":{"message":"Your organization must be verified. Go to https://platform.openai.com/settings/organization/general and key sk-verysecret","code":null}}"#)
        check(org.0 == .refused && org.2.contains("must be verified") && org.2.contains("https://platform") && !org.2.contains("secret"), "not allowed \(org.2)")
        check(kind(.openAI, 503, "").0 == .busy, "busy")
        check(!AIEdit.harmless("x " + String(repeating: "a", count: 60)).contains("aaa") && AIEdit.harmless(String(repeating: "word ", count: 100)).count <= 201, "short and harmless")
    }

    static func marks() throws {
        let circle = (0...40).map { i -> CGPoint in let a = Double(i) / 40 * 6; return CGPoint(x: 100 + 50 * cos(a), y: 100 + 50 * sin(a)) }
        check(CleanStroke.closes(circle, width: 20), "circle")
        check(!CleanStroke.closes((0...40).map { CGPoint(x: $0 * 4, y: 10) }, width: 20), "line")
        check(!CleanStroke.closes([CGPoint(x: 1, y: 1)], width: 20), "tap")
        check(!CleanStroke.closes((0...40).map { CGPoint(x: Double($0 % 20), y: Double($0) * 0.2) }, width: 20), "scribble on the spot")
        let photo = CGSize(width: 1000, height: 500)
        check(CleanStroke.box([CleanStroke(points: [CGPoint(x: 0.5, y: 0.5)], width: 0.1)], in: photo) == CGRect(x: 450, y: 200, width: 100, height: 100), "box")
        check(CleanStroke.box([CleanStroke(points: [CGPoint(x: 3, y: 3)], width: 0.1)], in: photo) == nil && CleanStroke.box([], in: photo) == nil, "nothing on the photo")

        // shown → photo → shown, for every crop and turn
        let size = CGSize(width: 4000, height: 3000)
        for angle in [0, 90, 180, 270] { for flip in [false, true] { for tilt in [0.0, 12] {
            var s = EditState(); s.angle = angle; s.mirrored = flip; s.straighten = tilt; s.crop = CGRect(x: 0.2, y: 0.1, width: 0.5, height: 0.4)
            let m = s.shown(size), p = CGPoint(x: 0.3, y: 0.8), q = m.fromPhoto(m.toPhoto(p))
            check(abs(q.x - p.x) < 1e-9 && abs(q.y - p.y) < 1e-9 && m.scale > 0, "there and back")
        } } }
        var s = EditState()
        check(s.shown(size).toPhoto(CGPoint(x: 0.25, y: 0.75)) == CGPoint(x: 0.25, y: 0.75) && s.shown(size).scale == 1, "uncropped")
        s.angle = 90
        let c = s.shown(size).toPhoto(CGPoint(x: 0, y: 0))
        check(abs(c.x) < 1e-9 && abs(c.y - 1) < 1e-9, "turned to the right: the lower left corner is now on top \(c)")

        s = EditState(); check(s.isIdentity && !s.hasPatches, "untouched")
        s.patches = []; check(s.isIdentity, "none left")
        s.patches = [AIPatch(id: "a", area: CGRect(x: 0, y: 0.1, width: 0.5, height: 0.5), strokes: [CleanStroke(points: [CGPoint(x: 0.1, y: 0.2)], width: 0.05, filled: true)])]
        check(!s.isIdentity && s.geometryOnly.patches == s.patches && s.lookOnly.patches == s.patches, "part of the photo")
        let again = try JSONDecoder().decode(EditState.self, from: JSONEncoder().encode(s))
        check(again == s, "round trip")
        let old = try JSONDecoder().decode(EditState.self, from: Data(#"{"cleanup":[{"points":[[0.1,0.2]],"width":0.1}]}"#.utf8))
        check(old.patches == nil && old.cleanup.first?.filled == nil, "older settings")
    }
}

#if RENDER
/// In real pixels: is the right part sent, is the mask in the right place, and does only the marked part change?
enum Pictures {
    static let c = CIContext(), sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    static func check(_ ok: Bool, _ what: String, line: Int = #line) { CheckAI.check(ok, what, line: line) }
    static func fill(_ r: Double, _ g: Double, _ b: Double, _ rect: CGRect) -> CIImage {
        CIImage(color: CIColor(red: r, green: g, blue: b, colorSpace: sRGB)!).cropped(to: rect)
    }
    /// Colour with see-through, x and y from the top left in 0…1
    static func at(_ img: CIImage, _ x: Double, _ y: Double) -> (r: Double, g: Double, b: Double, a: Double) {
        let e = img.extent
        var px = [UInt8](repeating: 0, count: 4)
        c.render(img, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: (e.minX + e.width * x).rounded(.down), y: (e.minY + e.height * (1 - y)).rounded(.down), width: 1, height: 1), format: .RGBA8, colorSpace: sRGB)
        return (Double(px[0]) / 255, Double(px[1]) / 255, Double(px[2]) / 255, Double(px[3]) / 255)
    }
    static func like(_ p: (r: Double, g: Double, b: Double, a: Double), _ r: Double, _ g: Double, _ b: Double, _ e: Double = 0.04) -> Bool {
        abs(p.r - r) < e && abs(p.g - g) < e && abs(p.b - b) < e
    }

    static func run() throws {
        AIPatchStore.folder = FileManager.default.temporaryDirectory.appending(path: "check-ai-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: AIPatchStore.folder) }
        // grey photo, blue on the right, a red thing at 0.3/0.25
        let e = CGRect(x: 0, y: 0, width: 4000, height: 3000)
        let photo = fill(0.8, 0.1, 0.1, CGRect(x: 1100, y: 2150, width: 200, height: 200))
            .composited(over: fill(0.2, 0.3, 0.7, CGRect(x: 2400, y: 0, width: 1600, height: 3000))).composited(over: fill(0.5, 0.5, 0.5, e))
        let mark = CleanStroke(points: [CGPoint(x: 0.27, y: 0.25), CGPoint(x: 0.33, y: 0.25)], width: 0.08)
        for service in AIService.allCases {
            let job = try AIPicture.job(photo, strokes: [mark], text: nil, service: service, quality: .fast, key: "not-a-real-key-0123456789", context: c)
            let files = sent(job.call, service)
            check(files.count == 2, "photo and mask")
            let p = CIImage(data: files[0])!, m = CIImage(data: files[1])!
            check(p.extent.size == CGSize(width: job.region.width, height: job.region.height) && m.extent == p.extent, "same size \(p.extent) \(m.extent)")
            func inPart(_ x: Double, _ y: Double) -> (Double, Double) {
                let r = job.region.rect
                return ((x * 4000 - r.minX) / r.width, (y * 3000 - r.minY) / r.height)
            }
            let (x, y) = inPart(0.3, 0.25)
            check(like(at(p, x, y), 0.8, 0.1, 0.1) && like(at(p, x, 0.02), 0.5, 0.5, 0.5), "the marked part is in the middle of what is sent")
            let mid = at(m, x, y), out = at(m, 0.02, 0.02)
            check(service == .google ? mid.r > 0.95 && out.r < 0.05 : mid.a < 0.05 && out.a > 0.95, "mask \(service) \(mid) \(out)")

            // the service gives back a green thing, everything a little darker, and one wrong corner
            let k = 0.93, full = p.extent
            let answer = fill(0.1, 0.7, 0.2, CGRect(x: full.width * x - 60, y: full.height * (1 - y) - 60, width: 120, height: 120))
                .composited(over: fill(1, 1, 0, CGRect(x: 0, y: 0, width: 30, height: 30)))
                .composited(over: fill(0.5 * k, 0.5 * k, 0.5 * k, full))
            let patch = try AIPicture.patch(c.pngRepresentation(of: answer, format: .RGBA8, colorSpace: sRGB)!, job, context: c)
            check(AIPatchStore.has([patch]), "kept as a file")
            let done = AIPicture.laid([patch], on: photo)
            check(done.extent == e, "size stays")
            check(like(at(done, 0.3, 0.25), 0.1, 0.7, 0.2, 0.08), "the new thing is there \(at(done, 0.3, 0.25))")
            check(like(at(done, 0.262, 0.25), 0.5, 0.5, 0.5, 0.025), "same light in the marked part \(at(done, 0.262, 0.25))")
            check(like(at(done, 0.55, 0.9), 0.5, 0.5, 0.5, 0.01) && like(at(done, 0.8, 0.5), 0.2, 0.3, 0.7, 0.01), "the rest is untouched")
            let r = job.region.rect
            check(like(at(done, (r.minX + 8) / 4000, (r.maxY - 8) / 3000), 0.5, 0.5, 0.5, 0.01), "nothing outside the marks is taken over")
            // the same on the smaller preview
            let small = AIPicture.laid([patch], on: photo.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25)))
            check(small.extent == CGRect(x: 0, y: 0, width: 1000, height: 750) && like(at(small, 0.3, 0.25), 0.1, 0.7, 0.2, 0.08) && like(at(small, 0.4, 0.4), 0.5, 0.5, 0.5, 0.02), "preview")

            // the whole photo
            let all = try AIPicture.job(photo, strokes: [], text: "warmer", service: service, quality: .fast, key: "not-a-real-key-0123456789", context: c)
            check(sent(all.call, service).count == 1, "no mask")
            let whole = try AIPicture.patch(c.pngRepresentation(of: fill(0.9, 0.6, 0.2, CGRect(x: 0, y: 0, width: 1200, height: 896)), format: .RGBA8, colorSpace: sRGB)!, all, context: c)
            let new = AIPicture.laid([patch, whole], on: photo)
            check(new.extent == e && like(at(new, 0.01, 0.01), 0.9, 0.6, 0.2) && like(at(new, 0.99, 0.99), 0.9, 0.6, 0.2) && at(new, 0.999, 0.5).a > 0.99, "all of it")
            AIPatchStore.delete([patch.id, whole.id])
            check(!AIPatchStore.has([patch]) && AIPatchStore.has(nil) && AIPatchStore.has([]), "thrown away")
        }
        // Extend: half as wide again; Reframe: tilted
        for service in AIService.allCases {
            var wide = EditState(); wide.crop = CGRect(x: -0.25, y: 0, width: 1.5, height: 1)
            var tilted = EditState(); tilted.straighten = 12; tilted.perspH = 0.5
            for (s, name) in [(wide, "extend"), (tilted, "reframe")] {
                let canvas = AICanvas(s), size = canvas.size(e.size)
                let job = try AIPicture.job(photo, canvas: canvas, service: service, quality: .fast, key: "not-a-real-key-0123456789", context: c)
                let files = sent(job.call, service)
                check(files.count == 2, "photo and mask")
                let p = CIImage(data: files[0])!, m = CIImage(data: files[1])!
                check(p.extent == m.extent && p.extent.size == CGSize(width: job.region.width, height: job.region.height), "same size")
                let mid = at(m, 0.5, 0.5)
                check(service == .google ? mid.r < 0.05 : mid.a > 0.95, "\(name): the photo stays \(mid)")
                let r = job.region.rect, side = at(m, (20 - r.minX) / r.width, (size.height / 2 - r.minY) / r.height)
                if name == "extend" { check(service == .google ? side.r > 0.95 : side.a < 0.05, "what is beside it is free \(side)") }
                let patch = try AIPicture.patch(c.pngRepresentation(of: fill(0.1, 0.7, 0.2, p.extent), format: .RGBA8, colorSpace: sRGB)!, job, context: c)
                let done = AIPicture.laid([patch], on: photo)
                var after = EditState(); after.patches = [patch]
                check(done.extent == CGRect(origin: .zero, size: size) && after.canvasSize(e.size) == size, "\(name): the canvas is the new photo \(done.extent)")
                if name == "extend" {
                    check(size == CGSize(width: 6000, height: 3000), "size \(size)")
                    check(like(at(done, 1.0 / 6 + 0.3 * 4 / 6, 0.25), 0.8, 0.1, 0.1, 0.01) && like(at(done, 1.0 / 6 + 0.8 * 4 / 6, 0.5), 0.2, 0.3, 0.7, 0.01), "the photo's own pixels")
                    check(like(at(done, 1.0 / 6 + 0.1, 0.001), 0.5, 0.5, 0.5, 0.01), "no soft edge where nothing follows")
                    let new = at(done, 0.05, 0.5)
                    check(new.g > new.r * 2 && at(done, 0.999, 0.999).a > 0.99, "the new part \(new)")
                } else {
                    check(like(at(done, 0.5, 0.5), 0.5, 0.5, 0.5, 0.02), "the photo's own pixels \(at(done, 0.5, 0.5))")
                    let corner = at(done, 0.004, 0.004)
                    check(corner.g > corner.r * 2, "no empty corner \(corner)")
                }
                let preview = AIPicture.laid([patch], on: photo.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25)))
                check(abs(preview.extent.width - size.width / 4) <= 1, "preview")
                AIPatchStore.delete([patch.id])
            }
        }
        // around something: the inside counts too
        let ring = CleanStroke(points: (0..<40).map { CGPoint(x: 0.5 + 0.2 * cos(Double($0) / 40 * 6.28), y: 0.5 + 0.2 * sin(Double($0) / 40 * 6.28)) }, width: 0.02, filled: true)
        let m = CIImage(cgImage: AIMask.gray([ring], photo: CGSize(width: 1000, height: 1000), rect: CGRect(x: 0, y: 0, width: 1000, height: 1000), width: 200, height: 200)!)
        check(at(m, 0.5, 0.5).r > 0.95 && at(m, 0.1, 0.1).r < 0.05, "circle")
        check(!AIPatchStore.has([AIPatch(id: "../library.sqlite", area: .zero, strokes: [])]), "only its own names")
    }

    /// The pictures inside a request
    static func sent(_ call: AICall, _ s: AIService) -> [Data] {
        if s == .google {
            let o = try! JSONSerialization.jsonObject(with: call.body!) as! [String: Any]
            let parts = (o["contents"] as! [[String: Any]])[0]["parts"] as! [[String: Any]]
            return parts.compactMap { ($0["inline_data"] as? [String: String])?["data"] }.compactMap { Data(base64Encoded: $0) }
        }
        var out: [Data] = [], rest = call.body![...]
        while let a = rest.range(of: Data("Content-Type: image/png\r\n\r\n".utf8)), let b = rest.range(of: Data("\r\n--fotos-".utf8), in: a.upperBound..<rest.endIndex) {
            out.append(Data(rest[a.upperBound..<b.lowerBound])); rest = rest[b.upperBound...]
        }
        return out
    }
}
#endif
