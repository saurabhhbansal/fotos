import Foundation

/// Editing with an AI service and the owner's own key: which part of the photo is sent, the request, the answer.
/// Foundation only: runs in scripts/check-ai.swift. The key goes to the service it belongs to and nowhere else.
enum AIService: String, CaseIterable, Identifiable, Sendable {
    case google, openAI
    var id: String { rawValue }
    var title: String { self == .google ? "Google Gemini" : "OpenAI" }
    var company: String { self == .google ? "Google" : "OpenAI" }
    var host: String { self == .google ? "generativelanguage.googleapis.com" : "api.openai.com" }
    /// Where the owner makes a key
    var keyPage: URL { URL(string: self == .google ? "https://aistudio.google.com/apikey" : "https://platform.openai.com/api-keys")! }

    /// Newest first; the others step in when it is overloaded or this key may not use it.
    func models(_ q: AIQuality) -> [String] {
        switch (self, q) {
        case (.google, .fast): ["gemini-nano-banana-3", "gemini-nano-banana-2.1", "gemini-3.1-flash-lite-image"]
        case (.google, .best): ["gemini-nano-banana-3", "gemini-3-pro-image", "gemini-nano-banana-2.1"]
        case (.openAI, .fast): ["gpt-image-2.6-flare"]
        case (.openAI, .best): ["gpt-image-2.6-sunburst", "gpt-image-2.6-flare"]
        }
    }
    /// Google's newest one is told how long to think, and keeps to a mask by itself.
    static func thinks(_ model: String) -> Bool { model == "gemini-nano-banana-3" }
    func headers(_ key: String) -> [String: String] {
        self == .google ? ["x-goog-api-key": key] : ["Authorization": "Bearer " + key]
    }
    /// A key as it is pasted: no spaces or line breaks around it, nothing that could not stand in a header
    static func clean(_ key: String) -> String? {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return k.count >= 16 && k.count <= 500 && k.utf8.allSatisfy { $0 > 32 && $0 < 127 } ? k : nil
    }
}

enum AIQuality: String, CaseIterable, Identifiable, Sendable {
    case fast, best
    var id: String { rawValue }
    var title: String { self == .fast ? "Fast" : "High Quality" }
}

struct AICall: Equatable, Sendable {
    var method = "POST"
    var url: URL
    var headers: [String: String]
    var body: Data?
}

struct AIFailure: LocalizedError, Equatable {
    enum Kind: Equatable, Sendable { case key, refused, limit, declined, busy, other }
    var kind: Kind
    var text: String
    var errorDescription: String? { text }
}

/// The part of the photo that is sent, in pixels of the photo (y runs down), and the size of the picture that comes back.
/// It may reach over the edge of the photo when the service offers no fitting shape; that part is thrown away again.
struct AIRegion: Equatable, Sendable {
    var rect: CGRect
    var width: Int
    var height: Int
    /// Google's name of the shape
    var ratio: String

    /// For the model on this iPhone: it sees 512 × 512 points, so what is marked gets as little around it as is good for it.
    static func here(photo: CGSize, marked: CGRect) -> AIRegion {
        let W = max(1, photo.width), H = max(1, photo.height), side = max(512, max(marked.width, marked.height) * 2)
        let w = min(W, side), h = min(H, side)
        return AIRegion(rect: CGRect(x: min(max(0, marked.midX - w / 2), W - w), y: min(max(0, marked.midY - h / 2), H - h), width: w, height: h),
                        width: 512, height: 512, ratio: "")
    }

    /// Shapes both services offer, widest first
    static let shapes: [(name: String, w: Double, h: Double)] = [("3:2", 3, 2), ("1:1", 1, 1), ("2:3", 2, 3)]
    private static let whole: [(name: String, w: Double, h: Double)] =
        [("21:9", 21, 9), ("16:9", 16, 9), ("3:2", 3, 2), ("4:3", 4, 3), ("5:4", 5, 4), ("1:1", 1, 1), ("4:5", 4, 5), ("3:4", 3, 4), ("2:3", 2, 3), ("9:16", 9, 16)]

    /// marked = nil: the whole photo. Otherwise as little as possible around the marked part: less of the photo leaves the
    /// iPhone, and what comes back is as sharp as the photo.
    static func plan(photo: CGSize, marked: CGRect?, for service: AIService) -> AIRegion {
        let W = max(1, Double(photo.width)), H = max(1, Double(photo.height))
        if let m = marked {
            let w0 = Double(m.width), h0 = Double(m.height)
            // enough around it to go on with the surroundings
            let room = max(w0, h0) * 0.5
            let left = max(0, Double(m.minX) - room), right = min(W, Double(m.maxX) + room)
            let top = max(0, Double(m.minY) - room), bottom = min(H, Double(m.maxY) + room)
            let w = max(1, right - left), h = max(1, bottom - top)
            var best: (rect: CGRect, name: String)?
            for s in shapes {
                let k = max(w / s.w, h / s.h, 1024 / min(s.w, s.h))
                var a = s.w * k, b = s.h * k
                // a small photo: the largest that still fits, if the marked part stays inside
                if a > W || b > H { let f = min(W / a, H / b); a *= f; b *= f }
                guard a >= w - 0.5, b >= h - 0.5 else { continue }
                if let r = best?.rect, Double(r.width * r.height) <= a * b { continue }
                let x = min(max(0, (left + right - a) / 2), W - a), y = min(max(0, (top + bottom - b) / 2), H - b)
                best = (CGRect(x: x, y: y, width: a, height: b), s.name)
            }
            if let b = best {
                let long = Double(max(b.rect.width, b.rect.height)), step = long <= 1700 ? 1.0 : 1.5
                let short = 1024 * step, far = b.name == "1:1" ? short : 1536 * step
                return AIRegion(rect: b.rect, width: Int(b.name == "2:3" ? short : far), height: Int(b.name == "3:2" ? short : far), ratio: b.name)
            }
        }
        if service == .openAI {
            // any shape up to 3:1, edges divisible by 16, at least 655,360 and here at most about 3.6 million pixels
            let a = max(W, H / 3), b = max(H, W / 3)
            let area = min(3_600_000, max(1_100_000, a * b)), k = (area / (a * b)).squareRoot()
            func edge(_ v: Double) -> Int { min(3840, max(16, Int((v * k / 16).rounded()) * 16)) }
            return AIRegion(rect: CGRect(x: (W - a) / 2, y: (H - b) / 2, width: a, height: b), width: edge(a), height: edge(b), ratio: "")
        }
        // the shape that adds the least
        let fit = whole.map { s -> (rect: CGRect, name: String) in
            let k = max(W / s.w, H / s.h), a = s.w * k, b = s.h * k
            return (CGRect(x: (W - a) / 2, y: (H - b) / 2, width: a, height: b), s.name)
        }.min { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }!
        let k = min(1, 2048 / Double(max(fit.rect.width, fit.rect.height)))
        return AIRegion(rect: fit.rect, width: max(1, Int((Double(fit.rect.width) * k).rounded())), height: max(1, Int((Double(fit.rect.height) * k).rounded())), ratio: fit.name)
    }
}

enum AIEdit {
    /// What the service is asked for. `text` is what the owner typed (nil or empty = take the marked part away).
    static func prompt(_ text: String?, marked: Bool, for service: AIService, model: String = "") -> String {
        let wish = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let keep = "Keep the same framing, size, perspective, light, colors, sharpness and grain, and keep every person looking exactly the same. Do not add text, borders or watermarks."
        guard marked else {
            return "Edit this photo: \(wish)\nChange only what this asks for and leave everything else exactly as it is. \(keep) Return only the edited photo."
        }
        let area = AIService.thinks(model) ? "the masked area" : service == .google ? "the area that is white in the second image, a mask of the same size" : "the transparent area of the mask"
        let first = service == .google && !AIService.thinks(model) ? "The first image is a photo. " : ""
        if wish.isEmpty {
            return "\(first)Remove everything inside \(area), and continue the surroundings there so that it looks as if nothing had ever been there. Do not put anything new in its place. Leave everything outside that area exactly as it is. \(keep) Return only the edited photo."
        }
        return "\(first)Change only \(area), like this: \(wish)\nLet it blend in with the surroundings. Leave everything outside that area exactly as it is. \(keep) Return only the edited photo."
    }

    /// Extend and Reframe: the photo lies on a larger canvas, what is around it has to be made up.
    static func surroundings(for service: AIService, model: String = "") -> String {
        let area = AIService.thinks(model) ? "the masked area" : service == .google ? "the area that is white in the second image, a mask of the same size" : "the transparent area of the mask"
        let first = service == .google && !AIService.thinks(model) ? "The first image is a photo on a larger gray canvas. " : "The image is a photo on a larger gray canvas. "
        return "\(first)Fill \(area) by continuing the scene of the photo naturally beyond its edges, as if the camera had seen more of it. Nothing gray may be left. Keep the photo itself exactly where and as it is: the same framing, size, perspective, light, colors, sharpness and grain, and every person looking exactly the same. Do not add new people, text, borders or watermarks. Return only the finished photo."
    }

    /// photo and mask show the same region in the same size. Google: photo JPEG, mask white on black. OpenAI: both PNG, mask
    /// see-through where the photo may change.
    static func call(_ service: AIService, model: String, quality: AIQuality, key: String, photo: Data, mask: Data?, prompt: String, region: AIRegion,
                     boundary: String = "fotos-" + UUID().uuidString) throws -> AICall {
        var headers = service.headers(key)
        switch service {
        case .google:
            func part(_ d: Data) -> [String: Any] {
                ["inline_data": ["mime_type": d.starts(with: [0x89, 0x50]) ? "image/png" : "image/jpeg", "data": d.base64EncodedString()]]
            }
            if AIService.thinks(model) {
                func image(_ d: Data, _ type: String?) -> [String: Any] {
                    var p: [String: Any] = ["inlineData": ["mimeType": d.starts(with: [0x89, 0x50]) ? "image/png" : "image/jpeg", "data": d.base64EncodedString()]]
                    if let type { p["imageMetadata"] = ["referenceType": type] }
                    return p
                }
                let long = max(region.width, region.height)
                var shape = ["imageSize": quality == .best && long >= 2048 ? "4K" : long > 1536 ? "2K" : "1K"]
                // with a mask the answer has the photo's shape
                if mask == nil { shape["aspectRatio"] = region.ratio }
                let parts = [image(photo, mask == nil ? nil : "BASE_IMAGE")] + (mask.map { [image($0, "MASK")] } ?? []) + [["text": prompt]]
                let body: [String: Any] = ["contents": [["parts": parts]],
                                           "generationConfig": ["responseModalities": ["TEXT", "IMAGE"], "thinkingConfig": ["thinkingLevel": quality == .best ? "HIGH" : "MINIMAL"], "imageConfig": shape]]
                headers["Content-Type"] = "application/json"
                return AICall(url: URL(string: "https://\(service.host)/v1beta/models/\(model):generateContent")!, headers: headers,
                              body: try JSONSerialization.data(withJSONObject: body))
            }
            var parts: [[String: Any]] = [["text": prompt], part(photo)]
            if let mask { parts.append(part(mask)) }
            let long = max(region.width, region.height)
            let size = quality == .best && long >= 2048 ? "4K" : long > 1536 ? "2K" : "1K"
            let body: [String: Any] = ["contents": [["parts": parts]],
                                       "generationConfig": ["responseModalities": ["TEXT", "IMAGE"], "imageConfig": ["aspectRatio": region.ratio, "imageSize": size]]]
            headers["Content-Type"] = "application/json"
            return AICall(url: URL(string: "https://\(service.host)/v1/models/\(model):generateContent")!, headers: headers,
                          body: try JSONSerialization.data(withJSONObject: body))
        case .openAI:
            var d = Data()
            func field(_ name: String, _ value: String) {
                d.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
            }
            func file(_ name: String, _ file: String, _ data: Data) {
                d.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(file)\"\r\nContent-Type: image/png\r\n\r\n".utf8))
                d.append(data); d.append(Data("\r\n".utf8))
            }
            field("model", model); field("prompt", prompt); field("size", "\(region.width)x\(region.height)"); field("output_format", "png")
            file("image[]", "photo.png", photo)
            if let mask { file("mask", "mask.png", mask) }
            d.append(Data("--\(boundary)--\r\n".utf8))
            headers["Content-Type"] = "multipart/form-data; boundary=" + boundary
            return AICall(url: URL(string: "https://\(service.host)/v1/images/edits")!, headers: headers, body: d)
        }
    }

    /// Asks for the model's description: free, and tells whether the key works.
    static func test(_ service: AIService, quality: AIQuality, key: String) -> AICall {
        AICall(method: "GET", url: URL(string: "https://\(service.host)/v1/models/\(service.models(quality)[0])")!, headers: service.headers(key))
    }

    enum Step: Equatable { case again(after: Double), other, stop }
    /// After an answer without a picture. tried: how often this model was asked; more: there is another one. What the
    /// service calls overloaded passes within seconds, or with another model; everything else does not.
    static func step(status: Int, kind: AIFailure.Kind, tried: Int, more: Bool) -> Step {
        if [408, 500, 502, 503, 504, 529].contains(status) {
            return tried < (more ? 2 : 3) ? .again(after: tried == 1 ? 1.5 : 4) : more ? .other : .stop
        }
        return more && (status == 404 || status == 403 || kind == .limit) ? .other : .stop
    }

    /// The picture in the answer.
    static func picture(_ service: AIService, status: Int, _ data: Data) throws -> Data {
        if let f = failure(service, status: status, data) { throw f }
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        switch service {
        case .google:
            let first = (o["candidates"] as? [[String: Any]])?.first
            let parts = (first?["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
            for p in parts.reversed() where p["thought"] as? Bool != true {
                let inline = p["inlineData"] as? [String: Any] ?? p["inline_data"] as? [String: Any]
                if let s = inline?["data"] as? String, let d = Data(base64Encoded: s), !d.isEmpty { return d }
            }
            let reason = (o["promptFeedback"] as? [String: Any])?["blockReason"] as? String ?? first?["finishReason"] as? String ?? ""
            if !["", "STOP", "MAX_TOKENS", "NO_IMAGE", "IMAGE_OTHER", "OTHER", "BLOCK_REASON_UNSPECIFIED"].contains(reason) { throw declined(service) }
        case .openAI:
            if let s = (o["data"] as? [[String: Any]])?.first?["b64_json"] as? String, let d = Data(base64Encoded: s), !d.isEmpty { return d }
        }
        throw AIFailure(kind: .other, text: "\(service.company) sent no picture back. Try again, or mark a little more.")
    }

    private static func declined(_ s: AIService) -> AIFailure {
        AIFailure(kind: .declined, text: "\(s.company) declined to make this edit.")
    }

    /// nil = the service said yes. The service's own words are shown only where they help, and never with a key in them.
    static func failure(_ service: AIService, status: Int, _ data: Data) -> AIFailure? {
        guard !(200..<300).contains(status) else { return nil }
        let e = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? [String: Any]
        let said = e?["message"] as? String ?? "", code = (e?["code"] as? String ?? "") + " " + (e?["type"] as? String ?? "")
        let reasons = (e?["details"] as? [[String: Any]] ?? []).compactMap { $0["reason"] as? String }
        let who = service.company
        if status == 401 || reasons.contains("API_KEY_INVALID") || said.contains("API key not valid") || code.contains("invalid_api_key") {
            return AIFailure(kind: .key, text: "\(who) doesn’t accept this key.")
        }
        if code.contains("moderation") || code.contains("content_policy") { return declined(service) }
        if code.contains("insufficient_quota") || code.contains("billing") || status == 402 {
            return AIFailure(kind: .limit, text: "Your \(who) account has no credit left for this. Add some there and try again.")
        }
        if status == 429 {
            return AIFailure(kind: .limit, text: "\(who) says the limit of this key is reached. Making pictures needs an account with billing; otherwise try again in a minute.")
        }
        if status >= 500 { return AIFailure(kind: .busy, text: "\(who)’s servers are overloaded right now (\(status)). This is not about your key. Try again in a few minutes.") }
        let words = harmless(said)
        if status == 403 || status == 404 {
            return AIFailure(kind: .refused, text: "\(who) doesn’t let this key edit pictures." + (words.isEmpty ? "" : " “\(words)”"))
        }
        return AIFailure(kind: .other, text: "\(who) couldn’t do this (\(status))." + (words.isEmpty ? "" : " “\(words)”"))
    }

    /// One short line; long words without a break could be a key
    static func harmless(_ s: String) -> String {
        let words = s.split(whereSeparator: \.isWhitespace).map { w -> String in
            let link = w.hasPrefix("https://")
            return (w.count > 30 && !link) || w.contains("sk-") || w.contains("AIza") || w.contains("key=") ? "…" : String(w)
        }
        let line = words.joined(separator: " ")
        return line.count > 200 ? String(line.prefix(200)) + "…" : line
    }
}

/// Marked with the finger: everything in 0…1 of the unedited photo, the width as part of the photo's width.
extension CleanStroke {
    /// A line that comes back to where it began is a circle around something: all of it is meant.
    /// Points in any even scale, `width` in the same.
    static func closes(_ p: [CGPoint], width: Double) -> Bool {
        guard p.count > 6, let a = p.first, let b = p.last else { return false }
        func d(_ a: CGPoint, _ b: CGPoint) -> Double { (Double(a.x - b.x) * Double(a.x - b.x) + Double(a.y - b.y) * Double(a.y - b.y)).squareRoot() }
        let length = zip(p, p.dropFirst()).reduce(0.0) { $0 + d($1.0, $1.1) }
        let xs = p.map { Double($0.x) }, ys = p.map { Double($0.y) }
        return d(a, b) < max(width * 1.5, length * 0.15) && min(xs.max()! - xs.min()!, ys.max()! - ys.min()!) > width * 1.5
    }

    /// What they cover, in pixels of a photo of this size (nil = nothing)
    static func box(_ strokes: [CleanStroke], in photo: CGSize) -> CGRect? {
        var x0 = Double.infinity, y0 = Double.infinity, x1 = -Double.infinity, y1 = -Double.infinity
        for s in strokes {
            let r = s.width * Double(photo.width) / 2
            for p in s.points {
                let x = Double(p.x) * Double(photo.width), y = Double(p.y) * Double(photo.height)
                x0 = min(x0, x - r); x1 = max(x1, x + r); y0 = min(y0, y - r); y1 = max(y1, y + r)
            }
        }
        x0 = max(0, x0); y0 = max(0, y0); x1 = min(Double(photo.width), x1); y1 = min(Double(photo.height), y1)
        return x1 > x0 && y1 > y0 ? CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0) : nil
    }
}
