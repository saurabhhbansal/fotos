import Foundation
import CoreGraphics
import ImageIO
import Vision
import CoreImage

/// What the iPhone learned about one photo, all on device (Apple's Vision framework, Neural Engine).
/// Small on purpose: it is kept for every photo, searched in memory and synced to Drime by content hash.
struct ContentAnalysis: Codable, Sendable, Equatable {
    /// Scene and object labels from Vision's built-in taxonomy (identifier → confidence, only confident ones).
    var labels: [String: Float] = [:]
    /// Text in the picture (Live Text), lines joined with newlines.
    var text: String = ""
    /// Category tags without prefix ("Belege", "Dokumente", "Haustiere" …), the names the app's categories use.
    var categories: [String] = []
    /// Number of faces (People builds on this).
    var faces: Int = 0
    /// Analyzer version that produced this (older ones are analyzed again).
    var version: Int = VisionAnalyzer.version
    /// The way faces were looked for (`VisionAnalyzer.facePass`) and the long edge of the picture used, in pixels.
    /// nil: before small faces were looked for in a bigger picture.
    var facePass: Int?
    var faceEdge: Int?

    /// The same without anything about faces
    var withoutFaces: ContentAnalysis { var a = self; a.faces = 0; a.facePass = nil; a.faceEdge = nil; return a }
}

enum VisionAnalyzer {
    static let version = 1

    /// Long edge of the image handed to Vision. Big enough for Live Text in a receipt photo, small enough to be quick.
    static let edge: CGFloat = 1280
    /// Faces are read from a bigger one: people at the back of a group photo are a few dozen pixels across there.
    static let faceEdge: CGFloat = 2560
    /// Raised when faces should be looked for again (faces only; labels, text and picture vectors stay).
    static let facePass = 1

    /// Runs every request on the same decoded image in one pass (Vision shares the scaled buffers between them).
    /// Faces come back separately (People keeps them in their own store).
    struct Output: Sendable {
        var analysis: ContentAnalysis
        var faces: [DetectedFace]
        /// Picture vector (natural-language search), when the model is there
        var clip: [Float]?
    }

    /// Only the picture vector, of the same picture as `analyze` looks at: for a photo looked at before the search model was
    /// there, or with another one.
    static func vector(_ source: CGImage, orientation: CGImagePropertyOrientation = .up, clip: CLIPEncoder? = CLIPEncoder.shared) -> [Float]? {
        clip?.embed(image: scaled(upright(source, orientation), edge))
    }

    /// `known`: faces somebody or the grouping gave to a person before; they are looked at even if not found again.
    static func analyze(_ source: CGImage, orientation: CGImagePropertyOrientation = .up, known: [DetectedFace] = [],
                        embedder: FaceEmbedder? = FaceEmbedder.shared, clip: CLIPEncoder? = CLIPEncoder.shared, faces: Bool = true) throws -> Output {
        let big = upright(source, orientation)
        let image = scaled(big, edge)
        let classify = VNClassifyImageRequest()
        let text = VNRecognizeTextRequest()
        text.recognitionLevel = .accurate
        text.usesLanguageCorrection = true
        text.automaticallyDetectsLanguage = true
        text.minimumTextHeight = 0.012
        let codes = VNDetectBarcodesRequest()
        codes.symbologies = [.qr, .aztec, .dataMatrix, .microQR]
        let animals = VNRecognizeAnimalsRequest()

        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        Processors.prepare([classify, text, codes, animals])
        try handler.perform([classify, text, codes, animals])

        var a = ContentAnalysis()
        for o in classify.results ?? [] where keep(o) { a.labels[o.identifier] = (o.confidence * 1000).rounded() / 1000 }
        let lines = (text.results ?? []).compactMap { $0.topCandidates(1).first }.filter { $0.confidence >= 0.3 }.map(\.string)
        a.text = lines.joined(separator: "\n")
        // (without a yes to People nobody looks for faces: `FaceConsent`)
        let found = faces ? try findFaces(in: big, known: known, embedder: embedder) : []
        if faces {
            a.faces = found.filter { $0.w >= 0.04 }.count
            a.facePass = facePass; a.faceEdge = max(big.width, big.height)
        }
        let pets = (animals.results ?? []).filter { $0.confidence >= 0.6 }.flatMap { $0.labels.prefix(1).map(\.identifier) }
        let qr = !(codes.results ?? []).isEmpty
        a.categories = categories(labels: a.labels, lines: lines, qr: qr, pets: !pets.isEmpty)
        return Output(analysis: a, faces: found, clip: clip?.embed(image: image))
    }

    /// Faces only (detection, landmarks, identity vector) – for photos whose labels, text and picture vector are
    /// already there and only the faces need their vectors again (a new face model or alignment). A fraction of
    /// the full analysis: no classification, Live Text, codes, animals or picture vector.
    static func faces(_ source: CGImage, orientation: CGImagePropertyOrientation = .up, known: [DetectedFace] = [],
                      embedder: FaceEmbedder? = FaceEmbedder.shared) throws -> [DetectedFace] {
        try findFaces(in: upright(source, orientation), known: known, embedder: embedder)
    }

    // MARK: Faces

    /// A face box (normalized, origin bottom left) before its landmarks are read.
    private struct Box { let rect: CGRect; let confidence: Float; let yaw: Float; var quality: Float? }

    /// Detection in the whole picture; when that shows a group, small faces or more bodies than faces, again in
    /// four overlapping parts, where the people at the back are twice as big. Then landmarks, quality and identity
    /// for every face from the big picture.
    private static func findFaces(in image: CGImage, known: [DetectedFace], embedder: FaceEmbedder?) throws -> [DetectedFace] {
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        let detect = VNDetectFaceRectanglesRequest()
        let bodies = VNDetectHumanRectanglesRequest()
        let large = max(image.width, image.height) >= 1600
        Processors.prepare([detect, bodies])
        try handler.perform([detect])
        var boxes = (detect.results ?? []).filter { $0.confidence >= 0.5 }.map(box)
        if large {
            try? handler.perform([bodies])
            let people = (bodies.results ?? []).filter { $0.confidence >= 0.5 }.count
            let small = boxes.contains { $0.rect.width < 0.06 }
            if boxes.count >= 3 || small || people > boxes.count { boxes += inParts(image, besides: boxes) }
        }
        boxes = boxes.filter { $0.rect.width * CGFloat(image.width) >= 16 && $0.rect.width >= 0.008 }
        for f in known {
            let r = CGRect(x: CGFloat(f.x), y: CGFloat(1 - f.y - f.h), width: CGFloat(f.w), height: CGFloat(f.h))
            if !boxes.contains(where: { overlap($0.rect, r) >= 0.4 }) {
                boxes.append(Box(rect: r, confidence: f.quality, yaw: 0, quality: f.quality))
            }
        }
        guard !boxes.isEmpty else { return [] }

        // landmarks of exactly these faces
        let observations = boxes.map { b in
            VNFaceObservation(requestRevision: VNDetectFaceRectanglesRequestRevision3, boundingBox: b.rect,
                              roll: nil, yaw: NSNumber(value: b.yaw), pitch: nil)
        }
        let marks = VNDetectFaceLandmarksRequest()
        marks.inputFaceObservations = observations
        Processors.prepare([marks])
        try? handler.perform([marks])
        let withMarks = marks.results ?? []
        let candidates = zip(boxes, observations).map { b, plain -> FaceEmbedder.Candidate in
            let o = result(for: b.rect, in: withMarks) ?? plain
            return FaceEmbedder.Candidate(face: o, confidence: b.confidence, yaw: b.yaw, quality: b.quality)
        }
        var found = FaceEmbedder.faces(candidates, in: image, embedder: embedder)

        // Ask Vision to score these exact detections. A missing score must never
        // discard landmarks, a face, or the rest of a photo's analysis.
        let quality = VNDetectFaceCaptureQualityRequest()
        quality.inputFaceObservations = candidates.map(\.face)
        Processors.prepare([quality])
        try? handler.perform([quality])
        let scores = quality.results ?? []
        for i in found.indices {
            found[i].captureQuality = result(for: candidates[i].face.boundingBox, in: scores)?.faceCaptureQuality
        }
        return found
    }

    private static func box(_ o: VNFaceObservation) -> Box {
        Box(rect: o.boundingBox, confidence: o.confidence, yaw: o.yaw?.floatValue ?? 0, quality: nil)
    }

    /// Faces the whole picture did not show, from four parts that overlap (each 60 % of the width and height).
    private static func inParts(_ image: CGImage, besides seen: [Box]) -> [Box] {
        let W = CGFloat(image.width), H = CGFloat(image.height), share: CGFloat = 0.6
        var new: [Box] = []
        for left in [0, 1 - share] {
            for top in [0, 1 - share] {
                let part = CGRect(x: left * W, y: top * H, width: share * W, height: share * H).integral
                guard let crop = image.cropping(to: part) else { continue }
                let detect = VNDetectFaceRectanglesRequest()
                Processors.prepare([detect])
                try? VNImageRequestHandler(cgImage: crop, orientation: .up, options: [:]).perform([detect])
                let w = CGFloat(crop.width), h = CGFloat(crop.height)
                for o in detect.results ?? [] where o.confidence >= 0.6 {
                    let b = o.boundingBox
                    // part (origin bottom left) → whole picture
                    let r = CGRect(x: (part.minX + b.minX * w) / W, y: (H - part.minY - h + b.minY * h) / H,
                                   width: b.width * w / W, height: b.height * h / H)
                    let face = Box(rect: r, confidence: o.confidence, yaw: o.yaw?.floatValue ?? 0, quality: nil)
                    // a face cut by the part's edge is whole in the next part
                    let cut = (b.minX < 0.01 && part.minX > 1) || (b.maxX > 0.99 && part.maxX < W - 1)
                        || (b.maxY > 0.99 && part.minY > 1) || (b.minY < 0.01 && part.maxY < H - 1)
                    guard !cut, !(seen + new).contains(where: { overlap($0.rect, r) >= 0.3 || covers($0.rect, r) }) else { continue }
                    new.append(face)
                }
            }
        }
        return new
    }

    /// Intersection over union.
    private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        let both = i.width * i.height
        return both / max(a.width * a.height + b.width * b.height - both, .leastNormalMagnitude)
    }

    /// One lies mostly inside the other (a nose taken for a face).
    private static func covers(_ a: CGRect, _ b: CGRect) -> Bool {
        let i = a.intersection(b)
        guard !i.isNull else { return false }
        return i.width * i.height >= 0.6 * min(a.width * a.height, b.width * b.height)
    }

    /// What a request answered for the face at this place.
    private static func result(for rect: CGRect, in list: [VNFaceObservation]) -> VNFaceObservation? {
        var best: (face: VNFaceObservation, overlap: CGFloat)?
        for o in list {
            let s = overlap(o.boundingBox, rect)
            if s >= 0.6, s > (best?.overlap ?? 0) { best = (o, s) }
        }
        return best?.face
    }

    /// The picture with this long edge (unchanged when it is not clearly bigger).
    static func scaled(_ image: CGImage, _ edge: CGFloat) -> CGImage {
        let long = CGFloat(max(image.width, image.height))
        guard long > edge * 1.1 else { return image }
        let w = Int((CGFloat(image.width) * edge / long).rounded()), h = Int((CGFloat(image.height) * edge / long).rounded())
        guard w > 0, h > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    /// The picture as it is seen (EXIF orientation applied), so face boxes and crops need no further turning.
    static func upright(_ cg: CGImage, _ o: CGImagePropertyOrientation) -> CGImage {
        guard o != .up else { return cg }
        let ci = CIImage(cgImage: cg).oriented(o)
        return FaceEmbedder.ci.createCGImage(ci, from: ci.extent) ?? cg
    }

    /// Confident labels only: either Vision's own curve says the label is right 9 times in 10 at this confidence
    /// (Apple's "high precision" filter for search), or the confidence is high on its own.
    private static func keep(_ o: VNClassificationObservation) -> Bool {
        guard o.confidence >= 0.05 else { return false }
        if o.hasPrecisionRecallCurve, o.hasMinimumRecall(0.01, forPrecision: 0.9) { return true }
        return o.confidence >= 0.25
    }

    // MARK: Categories (Apple's Utilities: Receipts, Handwriting, Illustrations, QR Codes, Documents; Pets)

    static func categories(labels: [String: Float], lines: [String], qr: Bool, pets: Bool) -> [String] {
        var out: [String] = []
        func has(_ names: [String], _ min: Float = 0.3) -> Bool { names.contains { (labels[$0] ?? 0) >= min } }
        let words = lines.reduce(0) { $0 + $1.split(whereSeparator: \.isWhitespace).count }
        let joined = SearchText.fold(lines.joined(separator: " "))

        if qr { out.append("QR-Codes") }
        if pets || has(["dog", "cat", "puppy", "kitten"], 0.5) { out.append("Haustiere") }

        let receiptWords = ["total", "subtotal", "sub total", "grand total", "amount", "tax", "gst", "cgst", "sgst", "vat",
                            "invoice", "receipt", "bill", "cash", "change", "qty", "summe", "mwst", "betrag", "rechnung",
                            "quittung", "beleg", "paid", "payment", "card", "upi", "inr", "rs."]
        let money = lines.filter { $0.range(of: #"(?:[$€£₹¥]|rs\.?|inr)\s?\d|\d[.,]\d{2}\b"#, options: [.regularExpression, .caseInsensitive]) != nil }.count
        let receiptHits = receiptWords.filter { joined.range(of: "\\b\(NSRegularExpression.escapedPattern(for: $0))\\b", options: .regularExpression) != nil }.count
        if has(["receipt"], 0.3) || (money >= 3 && receiptHits >= 2) { out.append("Belege") }

        if has(["handwriting"], 0.3) { out.append("Handschrift") }
        if has(["illustrations", "painting"], 0.5) { out.append("Illustrationen") }
        if has(["document", "printed_page"], 0.3) || words >= 40 {
            if !out.contains("Belege") { out.append("Dokumente") }
        }
        return out
    }

    // MARK: Matching a search

    /// How well a photo matches the words typed (0 = not at all). Labels count by confidence, text and categories fully.
    static func score(_ a: ContentAnalysis, words: [String]) -> Float {
        guard !words.isEmpty else { return 0 }
        var total: Float = 0
        let text = SearchText.fold(a.text)
        for w in words {
            var best: Float = 0
            for (label, conf) in a.labels where SearchText.labelMatches(label, w) { best = max(best, 0.5 + conf / 2) }
            if SearchText.textContains(text, w) { best = max(best, 0.9) }
            for c in a.categories where SearchText.categoryMatches(c, w) { best = max(best, 1) }
            if best == 0 { return 0 }      // every word must match something
            total += best
        }
        return total / Float(words.count)
    }
}

/// Text normalisation for search: case, accents and width folded, so "Cafe" finds "CAFÉ".
enum SearchText {
    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// Live Text match: anywhere for a real word, only at the start of a word for one or two letters
    /// (typing "a" must not list every photo with text in it). `text` and `word` are folded.
    static func textContains(_ text: String, _ word: String) -> Bool {
        guard word.count < 3 else { return text.contains(word) }
        var from = text.startIndex
        while let r = text.range(of: word, range: from..<text.endIndex) {
            if r.lowerBound == text.startIndex { return true }
            let before = text[text.index(before: r.lowerBound)]
            if !before.isLetter && !before.isNumber { return true }
            from = text.index(after: r.lowerBound)
        }
        return false
    }

    static func words(_ q: String) -> [String] {
        fold(q).split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { !$0.isEmpty && !stopWords.contains($0) }
    }

    static let stopWords: Set<String> = ["a", "an", "the", "my", "our", "of", "in", "on", "at", "with", "and", "photo", "photos",
                                         "picture", "pictures", "pic", "pics", "image", "images", "ein", "eine", "der", "die", "das",
                                         "mein", "meine", "im", "am", "mit", "und", "von", "foto", "fotos", "bild", "bilder"]

    /// Singular of an English or German search word ("dogs" → "dog", "beaches" → "beach").
    static func stem(_ w: String) -> String {
        if w.count > 4, w.hasSuffix("ies") { return String(w.dropLast(3)) + "y" }
        if w.count > 4, w.hasSuffix("ches") || w.hasSuffix("shes") || w.hasSuffix("xes") { return String(w.dropLast(2)) }
        if w.count > 3, w.hasSuffix("s"), !w.hasSuffix("ss") { return String(w.dropLast()) }
        return w
    }

    /// Vision label identifiers are English with underscores ("sports_car", "sunset_sunrise").
    static func labelMatches(_ label: String, _ word: String) -> Bool {
        let parts = label.split(separator: "_").map(String.init)
        let w = stem(word)
        if parts.contains(where: { $0 == word || $0 == w }) { return true }
        return (synonyms[w] ?? synonyms[word])?.contains(label) == true
    }

    static func categoryMatches(_ category: String, _ word: String) -> Bool {
        let w = stem(word)
        return (categoryWords[category] ?? []).contains { $0 == word || $0 == w }
    }

    /// Words people type that are not in a label's name (English and German).
    static let synonyms: [String: Set<String>] = [
        "puppy": ["dog"], "doggy": ["dog"], "hund": ["dog"], "welpe": ["dog"],
        "kitty": ["cat", "kitten"], "kitten": ["cat", "kitten"], "katze": ["cat", "kitten"],
        "pet": ["dog", "cat"], "haustier": ["dog", "cat"],
        "auto": ["car", "automobile", "vehicle"], "wagen": ["car", "automobile"], "sportscar": ["sportscar"],
        "strand": ["beach", "shore"], "sea": ["ocean", "water_body", "shore"], "meer": ["ocean", "water_body"],
        "berg": ["mountain"], "hill": ["hill", "mountain"], "hugel": ["hill"],
        "sonnenuntergang": ["sunset_sunrise"], "sonnenaufgang": ["sunset_sunrise"], "sunset": ["sunset_sunrise"],
        "sunrise": ["sunset_sunrise"], "dusk": ["sunset_sunrise"], "dawn": ["sunset_sunrise"],
        "essen": ["food"], "meal": ["food"], "dinner": ["food"], "lunch": ["food"], "breakfast": ["food"],
        "schnee": ["snow"], "winter": ["snow"], "baum": ["tree"], "blume": ["flower"],
        "himmel": ["sky"], "wolken": ["cloudy"], "cloud": ["cloudy"],
        "kind": ["child", "baby"], "kinder": ["child"], "kid": ["child"], "toddler": ["child", "baby"],
        "geburtstag": ["birthday_cake", "cake"], "birthday": ["birthday_cake", "cake"], "kuchen": ["cake"],
        "hochzeit": ["wedding", "bride", "wedding_dress"], "marriage": ["wedding", "bride"],
        "party": ["celebration", "nightclub"], "fest": ["celebration"], "festival": ["celebration", "fireworks"],
        "diwali": ["fireworks", "sparkler", "celebration"], "konzert": ["concert"],
        "gebaude": ["building", "structure"], "house": ["house_single", "building"], "haus": ["house_single", "building"],
        "stadt": ["cityscape", "street"], "city": ["cityscape", "street"], "skyline": ["cityscape"],
        "wasser": ["water"], "see": ["lake"], "fluss": ["river"], "wald": ["forest"], "woods": ["forest"],
        "pferd": ["horse"], "vogel": ["bird"], "fisch": ["fish"], "boot": ["boat"], "ship": ["cruise_ship", "warship", "watercraft", "boat"],
        "schiff": ["cruise_ship", "watercraft", "boat"], "flugzeug": ["airplane", "aircraft"], "plane": ["airplane", "aircraft"],
        "flight": ["airplane", "aircraft"], "zug": ["train"], "fahrrad": ["bicycle"], "bike": ["bicycle", "motorcycle"],
        "motorrad": ["motorcycle"], "garten": ["garden"], "drink": ["drink", "juice", "tea_drink"], "getrank": ["drink"],
        "tea": ["tea_drink", "teapot", "bubble_tea"], "kaffee": ["coffee"], "bier": ["beer"], "wein": ["wine", "sparkling_wine"],
        "burger": ["hamburger"], "eis": ["ice_cream", "ice"], "cash": ["money"], "geld": ["money"],
        "tower": ["tower", "clock_tower", "belltower"], "turm": ["tower"], "strasse": ["street", "road"],
    ]

    /// Search words for the category tags.
    static let categoryWords: [String: [String]] = [
        "Belege": ["receipt", "receipts", "bill", "invoice", "beleg", "belege", "quittung", "rechnung"],
        "Dokumente": ["document", "documents", "dokument", "dokumente", "paper", "papers"],
        "Handschrift": ["handwriting", "handwritten", "handschrift", "notes", "note"],
        "Illustrationen": ["illustration", "illustrations", "drawing", "drawings", "cartoon", "illustrationen", "zeichnung"],
        "QR-Codes": ["qr", "qrcode", "barcode"],
        "Haustiere": ["pet", "pets", "haustier", "haustiere"],
    ]
}
