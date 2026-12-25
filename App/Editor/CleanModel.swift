import CoreImage
import CoreML
import Vision

/// Clean Up on the iPhone: LaMa (Apache-2.0, `scripts/inpaint-model.sh`) goes on with the surroundings where something was
/// marked. Nothing leaves the iPhone. nil if the build has no model.
final class CleanModel: @unchecked Sendable {
    static let shared: CleanModel? = Bundle.main.url(forResource: "CleanUp", withExtension: "mlmodelc").map { CleanModel(url: $0) }
    static let side = 512
    private let url: URL
    private let lock = NSLock()
    private var model: MLModel?
    private init(url: URL) { self.url = url }

    func unload() { DispatchQueue.global(qos: .utility).async { self.lock.withLock { self.model = nil } } }

    /// Both pictures `side` × `side`; mask: white is made up. Only on `VisionWork`'s queue.
    func fill(_ image: CGImage, mask: CGImage) throws -> CIImage {
        try lock.withLock {
            if model == nil {
                let c = MLModelConfiguration()
                #if targetEnvironment(simulator)
                c.computeUnits = .cpuOnly
                #else
                c.computeUnits = .cpuAndGPU
                #endif
                model = try MLModel(contentsOf: url, configuration: c)
            }
            guard let model, let a = model.modelDescription.inputDescriptionsByName["image"]?.imageConstraint,
                  let b = model.modelDescription.inputDescriptionsByName["mask"]?.imageConstraint else { throw EditError.render }
            let scale: [MLFeatureValue.ImageOption: Any] = [.cropAndScale: NSNumber(value: VNImageCropAndScaleOption.scaleFill.rawValue)]
            let input = try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(cgImage: image, constraint: a, options: scale),
                                                                     "mask": MLFeatureValue(cgImage: mask, constraint: b, options: scale)])
            guard let out = try model.prediction(from: input).featureValue(for: "result")?.imageBufferValue else { throw EditError.render }
            // the model hands back plain sRGB values
            return CIImage(cvPixelBuffer: out, options: [.colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
        }
    }
}
