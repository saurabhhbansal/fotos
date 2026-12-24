#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// The models that turn a face into a vector. Vectors of different models live in different spaces and are never
/// compared; `id` is stored with every vector.
struct FaceModel: Sendable, Equatable {
    let id: String
    /// Name of the compiled model in the app bundle.
    let resource: String
    let dimension: Int
    let tuning: Tuning

    /// Cosine similarities, calibrated per model (docs/people-quality.md: how they were measured).
    struct Tuning: Sendable, Equatable {
        /// Average similarity between two groups of faces (or a face and a group) that makes them one person.
        let link: Float
        /// A face or group joins an existing person: average similarity to one of the person's looks …
        let join: Float
        /// … and this much more than to anyone else.
        let lead: Float
        /// Two existing groups are the same person.
        let merge: Float
        /// Below this a face put there automatically does not belong to the person at all.
        let different: Float
        /// "Is this …?" is worth asking from here on.
        let suggest: Float
        /// A contact's photo names a person by itself / is worth asking about.
        let nameByItself: Float
        let nameSuggest: Float
        /// Length of the raw vector below which the face is too blurred, small or covered to say who it is (0: not used).
        let minStrength: Float
    }

    /// OpenCV Zoo's SFace (Apache-2.0): the fallback when the better model is missing from the build.
    static let sface = FaceModel(id: "sface", resource: "FaceEmbedding", dimension: 128,
                                 tuning: Tuning(link: 0.42, join: 0.42, lead: 0.05, merge: 0.46, different: 0.14,
                                                suggest: 0.30, nameByItself: 0.50, nameSuggest: 0.38, minStrength: 0))
    /// GhostFaceNetV1 1.3-1 (MIT, trained with ArcFace): smaller than SFace and far better at age and pose.
    static let ghostface = FaceModel(id: "ghostface1", resource: "FaceIdentity", dimension: 512,
                                     tuning: Tuning(link: 0.34, join: 0.34, lead: 0.05, merge: 0.37, different: 0.10,
                                                    suggest: 0.22, nameByItself: 0.42, nameSuggest: 0.28, minStrength: 48))

    /// Best first.
    static let all = [ghostface, sface]
    /// Vectors stored before the model was noted next to them are SFace's.
    static func named(_ id: String?) -> FaceModel? { id == nil ? sface : all.first { $0.id == id } }
    /// 0 = best; a model this version does not know (a newer version made it) is never replaced.
    static func rank(_ id: String?) -> Int { all.firstIndex { $0.id == id ?? sface.id } ?? -1 }
}

/// A face found in a photo. Coordinates are normalized to the upright picture, origin top left.
struct DetectedFace: Codable, Sendable, Equatable {
    var x: Float, y: Float, w: Float, h: Float
    /// Face-detector confidence and how frontal the face is (1 = straight at the camera).
    var quality: Float
    /// Numbers describing who it is (L2-normalized); nil when the face model is not available.
    var embedding: [Float]?
    /// The face model looked at this face (true even when it found no landmarks to align it), so a face
    /// without a vector is not analyzed again and again. nil: analyzed before the model was there.
    var tried: Bool?
    /// Vision's capture score ranks photos of the same person only. Older records have no score.
    var captureQuality: Float?
    /// The model that made (or tried to make) the vector (`FaceModel.id`); nil: SFace, before there was another.
    var model: String?
    /// Width of the face in pixels of the picture it was read from.
    var pixels: Float?
    /// Length of the raw vector: how sure the model is that it sees a face it can tell apart.
    var strength: Float?
    /// The last model that looked at this face, with or without a result: it is not asked again and again.
    var triedWith: String?
    /// The face's name in Apple's own data (Media Intelligence, iOS 27)
    var apple: String?
    /// Apple's box is known to be counted from the top (`FaceBoxes`); nil: not checked yet, or not one of Apple's
    var fromTop: Bool?

    init(x: Float, y: Float, w: Float, h: Float, quality: Float, embedding: [Float]? = nil, tried: Bool? = nil,
         captureQuality: Float? = nil, model: String? = nil, pixels: Float? = nil, strength: Float? = nil,
         triedWith: String? = nil, apple: String? = nil, fromTop: Bool? = nil) {
        self.x = x; self.y = y; self.w = w; self.h = h
        self.quality = quality; self.embedding = embedding; self.tried = tried
        self.captureQuality = captureQuality; self.model = model; self.pixels = pixels; self.strength = strength
        self.triedWith = triedWith; self.apple = apple; self.fromTop = fromTop
    }

    var coverScore: Float { w * quality * (0.5 + (captureQuality ?? 0.5)) * (apple == nil ? 1 : triedWith == nil ? 0.3 : captureQuality == nil ? 0.01 : 1) }
    // (Apple's faces: one that was looked at here and really shows a face comes first, one where none was seen last)

    var box: CGRect { CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h)) }

    /// Below this many pixels across, a face says too little about who it is.
    static let minPixels: Float = 20

    /// Good enough to say who it is.
    var usable: Bool {
        guard embedding != nil, quality >= 0.45 else { return false }
        if let strength, let min = FaceModel.named(model)?.tuning.minStrength, strength < min { return false }
        // without a pixel size (older records): the share of the picture, as before
        return pixels.map { $0 >= Self.minPixels } ?? (w >= 0.035)
    }
    /// Worth giving to the face model.
    var wantsEmbedding: Bool { quality >= 0.45 }
    /// Has a vector this model can compare.
    func comparable(_ m: FaceModel) -> Bool { usable && embedding?.count == m.dimension && (model ?? FaceModel.sface.id) == m.id }

    /// Its vector is missing or from a weaker model (people keep their faces meanwhile).
    func outdated(for m: FaceModel) -> Bool {
        guard wantsEmbedding, triedWith != m.id else { return false }
        if embedding == nil { return tried != true || FaceModel.rank(model) > FaceModel.rank(m.id) }
        return FaceModel.rank(model) > FaceModel.rank(m.id)
    }

    // MARK: Storage

    // Same keys as before, so older rows read as they are. Vectors with a model name are written in 8 bits
    // ("vector"): 512 numbers as JSON text would take 6 KB per face.
    private enum CodingKeys: String, CodingKey {
        case x, y, w, h, quality, embedding, tried, captureQuality, model, pixels, strength, triedWith, vector, apple, fromTop
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        x = try c.decode(Float.self, forKey: .x); y = try c.decode(Float.self, forKey: .y)
        w = try c.decode(Float.self, forKey: .w); h = try c.decode(Float.self, forKey: .h)
        quality = try c.decode(Float.self, forKey: .quality)
        tried = try c.decodeIfPresent(Bool.self, forKey: .tried)
        captureQuality = try c.decodeIfPresent(Float.self, forKey: .captureQuality)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        pixels = try c.decodeIfPresent(Float.self, forKey: .pixels)
        strength = try c.decodeIfPresent(Float.self, forKey: .strength)
        triedWith = try c.decodeIfPresent(String.self, forKey: .triedWith)
        apple = try c.decodeIfPresent(String.self, forKey: .apple)
        fromTop = try c.decodeIfPresent(Bool.self, forKey: .fromTop)
        if let packed = try c.decodeIfPresent(String.self, forKey: .vector) {
            embedding = Self.unpack(packed)
        } else {
            embedding = try c.decodeIfPresent([Float].self, forKey: .embedding)
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(x, forKey: .x); try c.encode(y, forKey: .y)
        try c.encode(w, forKey: .w); try c.encode(h, forKey: .h)
        try c.encode(quality, forKey: .quality)
        try c.encodeIfPresent(tried, forKey: .tried)
        try c.encodeIfPresent(captureQuality, forKey: .captureQuality)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(pixels, forKey: .pixels)
        try c.encodeIfPresent(strength, forKey: .strength)
        try c.encodeIfPresent(triedWith, forKey: .triedWith)
        try c.encodeIfPresent(apple, forKey: .apple)
        try c.encodeIfPresent(fromTop, forKey: .fromTop)
        if model != nil, let embedding {
            try c.encode(Self.pack(embedding), forKey: .vector)
        } else {
            try c.encodeIfPresent(embedding, forKey: .embedding)
        }
    }

    /// 8 bits per number, scaled to the largest one (cosine error below 0.0001); base64.
    static func pack(_ v: [Float]) -> String {
        let top = max(v.reduce(Float(0)) { max($0, abs($1)) }, .leastNormalMagnitude)
        return Data(v.map { UInt8(bitPattern: Int8(max(-127, min(127, ($0 / top * 127).rounded())))) }).base64EncodedString()
    }

    /// Back to a vector of length 1 (whatever it was scaled with).
    static func unpack(_ s: String) -> [Float]? {
        guard let d = Data(base64Encoded: s), !d.isEmpty else { return nil }
        var v = d.map { Float(Int8(bitPattern: $0)) }
        let length = v.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
        guard length > 0 else { return nil }
        for i in v.indices { v[i] /= length }
        return v
    }
}
