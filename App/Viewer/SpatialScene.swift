import SwiftUI
import MetalKit
import CoreImage
import CoreML
import CoreMotion
import Vision

// Spatial scenes as in Photos on iOS 26: a flat photo gains depth and moves with the iPhone. Apple's own maker is not
// public on iOS (RealityKit's `Spatial3DImage` exists on visionOS only), so this builds one:
//   depth      – from the photo itself (portraits), else estimated on the iPhone (Depth Anything V2, if in the app),
//                else the subject in front of a ground that rises to the horizon
//   two layers – `SpatialLayers`: the subject cut out by Vision, and the background continued behind it
//   drawing    – `SpatialShader`: both layers displaced by their depth for the eye's position, 60 times a second

/// On/off for the whole viewer: like in Photos the scene stays on while one swipes to the next photo.
@MainActor @Observable
final class SpatialState {
    var on = false
    /// The photo at rest, if a scene can be made of it: shows the button
    private(set) var offeredID: String?
    /// The photo whose scene is being made. The pages share this state: one that is done must not speak for another.
    private(set) var making: String?
    var working: Bool { making != nil }
    func began(_ id: String) { making = id }
    func ended(_ id: String) { if making == id { making = nil } }
    /// The editor, the info or a sheet is over it: it stands still (no light, no motion sensor)
    var covered = false

    /// Not for videos and screenshots, like Photos
    func offer(_ a: Asset?) {
        let id = a.flatMap { Self.suits($0) ? $0.id : nil }
        if offeredID != id { offeredID = id }
    }
    private static func suits(_ a: Asset) -> Bool {
        guard a.isImage, MTLCreateSystemDefaultDevice() != nil else { return false }
        return MediaSource.shared.phAsset(a.id)?.mediaSubtypes.contains(.photoScreenshot) != true
    }
}

// MARK: Button

/// Top right under the bar: a small dark pill, blue with its name while the scene is on
struct SpatialPill: View {
    let state: SpatialState
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "spatial.capture.fill").resizable().scaledToFit().frame(width: 15, height: 15)
                if state.on { Text("SPATIAL SCENE").font(.system(size: 11, weight: .semibold)) }
                else { Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)) }
            }
            .foregroundStyle(.white.opacity(state.on ? 1 : 0.85))
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(state.on ? AnyShapeStyle(Color.blue) : AnyShapeStyle(.ultraThinMaterial), in: .capsule)
            .opacity(state.on && state.working ? 0.7 : 1)
            .padding(.vertical, 10).padding(.leading, 12)   // easier to hit than it looks
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .animation(.snappy(duration: 0.28), value: state.on)
        .accessibilityLabel(String(localized: "Räumliche Szene"))
        .accessibilityAddTraits(state.on ? .isSelected : [])
        .accessibilityIdentifier("viewer.spatial")
    }
}

/// Light that runs over the photo while its scene is being made
struct SpatialShimmer: View {
    @State private var way: CGFloat = -0.6
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            ProgressView().tint(.white)
        } else {
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .white.opacity(0.26), location: 0.5),
                                   .init(color: .clear, location: 1)],
                           startPoint: UnitPoint(x: way, y: way), endPoint: UnitPoint(x: way + 0.6, y: way + 0.6))
                .blendMode(.plusLighter)
                .allowsHitTesting(false)
                .onAppear { withAnimation(.easeInOut(duration: 1.3).repeatForever(autoreverses: false)) { way = 1 } }
        }
    }
}

// MARK: Scenes

/// A finished scene: everything the shader needs
final class SpatialScene: @unchecked Sendable {
    let textures: [MTLTexture]   // photo, back, back depth, front depth, alpha
    let pivot: Float
    let aspect: Float
    init(textures: [MTLTexture], pivot: Float, aspect: Float) { self.textures = textures; self.pivot = pivot; self.aspect = aspect }
}

/// Makes scenes and keeps the last ones, so turning one on again or swiping back is immediate
@MainActor
final class SpatialScenes {
    static let shared = SpatialScenes()
    private var kept: [(String, SpatialScene)] = []
    private var running: [String: Task<SpatialScene?, Never>] = [:]

    func scene(_ id: String) async -> SpatialScene? {
        if let hit = kept.first(where: { $0.0 == id })?.1 { return hit }
        let t = running[id] ?? Task { await Self.make(id) }
        running[id] = t
        let s = await t.value
        // edited meanwhile (`forget`): made of the old pixels
        guard running[id] == t || kept.contains(where: { $0.0 == id }) else { return nil }
        running[id] = nil
        if let s, !kept.contains(where: { $0.0 == id }) {
            kept.append((id, s))
            if kept.count > 3 { kept.removeFirst() }
        }
        return s
    }
    func forget(_ id: String) { kept.removeAll { $0.0 == id }; running[id] = nil }
    /// The viewer closes: textures and the model are tens of MB
    func clear() { kept = []; running = [:]; DepthModel.shared?.unload() }

    private static func make(_ id: String) async -> SpatialScene? {
        // the preview is as sharp as the screen, and there is one for items only in Drime too (nothing is downloaded)
        var image = ImageCache.shared.get("\(id)-preview") ?? OriginalImages.shared.cached(id)
        if image == nil { image = await ImageCache.shared.load(id, .preview) }
        guard let image else { return nil }
        let original = OriginalImages.shared.portraitData(id)
        return await SpatialMaker.make(image, original: original)
    }
}

enum SpatialMaker {
    /// Longest side of the depth and the background (the photo itself stays as sharp as it is)
    private static let work: CGFloat = 1024

    private struct Input: @unchecked Sendable {
        let gpu: SpatialPipeline
        let photo: CGContext
        let small: CGContext
        let image: CGImage
        let depth: SpatialPlane?
    }
    private struct Found: Sendable {
        let subject: SpatialPlane?
        let depth: SpatialPlane?
    }

    static func make(_ image: UIImage, original: Data?) async -> SpatialScene? {
        let input = await Task.detached(priority: .userInitiated) { () -> Input? in
            guard let gpu = SpatialPipeline.shared, let photo = bitmap(image, side: 2048), let small = bitmap(image, side: work),
                  let cg = small.makeImage() else { return nil }
            let own = original.flatMap { depth(of: $0, aspect: CGFloat(photo.width) / CGFloat(photo.height)) }
            return Input(gpu: gpu, photo: photo, small: small, image: cg, depth: own)
        }.value
        guard let input else { return nil }
        // Vision and Core ML block their thread: only on their own queue
        let found = await VisionWork.run(.userInitiated) {
            Found(subject: subject(input.image), depth: input.depth ?? DepthModel.shared?.depth(input.image))
        }
        return await Task.detached(priority: .userInitiated) { () -> SpatialScene? in
            scene(input, found)
        }.value
    }

    private static func scene(_ input: Input, _ found: Found) -> SpatialScene? {
        let w = input.small.width, h = input.small.height
        let subject = found.subject?.resized(w, h)
        var depth: SpatialPlane
        if var d = found.depth, d.normalize() {
            depth = d.resized(w, h)
        } else if let subject {
            depth = subject   // no estimate: the subject in front of a ground that comes closer towards the bottom
            for y in 0..<h {
                let ground = 0.6 * Float(y) / Float(h)
                for x in 0..<w { depth.v[y * w + x] = max(ground, subject.v[y * w + x] * 0.9) }
            }
        } else { return nil }
        guard let data = input.small.data else { return nil }
        let rgba = [UInt8](UnsafeRawBufferPointer(start: data, count: w * h * 4))
        let l = SpatialLayers.make(rgba: rgba, depth: depth, subject: subject)

        guard let bytes = input.photo.data,
              let photo = input.gpu.texture(bytes, input.photo.width, input.photo.height, .rgba8Unorm, input.photo.bytesPerRow),
              let back = l.back.withUnsafeBytes({ input.gpu.texture($0.baseAddress, w, h, .rgba8Unorm, w * 4) }),
              let backDepth = plane(l.backDepth, input.gpu), let frontDepth = plane(l.frontDepth, input.gpu),
              let alpha = plane(l.alpha, input.gpu) else { return nil }
        return SpatialScene(textures: [photo, back, backDepth, frontDepth, alpha], pivot: l.pivot,
                            aspect: Float(input.photo.width) / Float(input.photo.height))
    }

    private static func plane(_ p: SpatialPlane, _ gpu: SpatialPipeline) -> MTLTexture? {
        // 16 bit: with 256 steps of depth a smooth ground would move in terraces
        let v = p.v.map { UInt16(max(0, min(1, $0)) * 65535) }
        return v.withUnsafeBytes { gpu.texture($0.baseAddress, p.w, p.h, .r16Unorm, p.w * 2) }
    }

    /// The photo upright as RGBA in Display P3, rows from the top, `side` pixels at most
    private static func bitmap(_ image: UIImage, side: CGFloat) -> CGContext? {
        let px = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        guard px.width >= 2, px.height >= 2, let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        let k = min(1, side / max(px.width, px.height))
        let w = max(2, Int((px.width * k).rounded())), h = max(2, Int((px.height * k).rounded()))
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        c.interpolationQuality = .high
        c.translateBy(x: 0, y: CGFloat(h))
        c.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(c)
        image.draw(in: CGRect(x: 0, y: 0, width: w, height: h))
        UIGraphicsPopContext()
        return c
    }

    /// Depth map saved in the photo (portraits). nil when it no longer fits the picture (cropped by an edit).
    private static func depth(of data: Data, aspect: CGFloat) -> SpatialPlane? {
        guard let d = DepthMaps(data: data)?.disparity else { return nil }
        let e = d.extent, w = Int(e.width), h = Int(e.height)
        guard w > 1, h > 1, abs(e.width / e.height / aspect - 1) < 0.02 else { return nil }
        var v = [Float](repeating: 0, count: w * h)
        let c = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
        v.withUnsafeMutableBytes { b in
            guard let to = b.baseAddress else { return }
            c.render(d, toBitmap: to, rowBytes: w * 4, bounds: CGRect(x: e.minX, y: e.minY, width: CGFloat(w), height: CGFloat(h)),
                     format: .Rf, colorSpace: nil)
        }
        return SpatialPlane(w: w, h: h, v: v)
    }

    /// The subject cut out by Vision (1 = subject). Only on `VisionWork`'s queue.
    private static func subject(_ image: CGImage) -> SpatialPlane? {
        let h = VNImageRequestHandler(cgImage: image)
        let cut = VNGenerateForegroundInstanceMaskRequest()
        if (try? h.perform([cut])) != nil, let o = cut.results?.first, !o.allInstances.isEmpty,
           let mask = try? o.generateScaledMaskForImage(forInstances: o.allInstances, from: h) {
            return SpatialPlane(buffer: mask)
        }
        let person = VNGeneratePersonSegmentationRequest()
        person.qualityLevel = .accurate
        guard (try? h.perform([person])) != nil, let mask = person.results?.first?.pixelBuffer,
              let p = SpatialPlane(buffer: mask), p.v.contains(where: { $0 > 0.5 }) else { return nil }
        return p
    }
}

extension SpatialPlane {
    /// One-channel picture from Vision or Core ML; nil for any other format
    init?(buffer b: CVPixelBuffer) {
        guard CVPixelBufferLockBaseAddress(b, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(b) else { return nil }
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b), row = CVPixelBufferGetBytesPerRow(b)
        guard w > 1, h > 1 else { return nil }
        var v = [Float](repeating: 0, count: w * h)
        switch CVPixelBufferGetPixelFormatType(b) {
        case kCVPixelFormatType_OneComponent8:
            for y in 0..<h {
                let r = (base + y * row).assumingMemoryBound(to: UInt8.self)
                for x in 0..<w { v[y * w + x] = Float(r[x]) / 255 }
            }
        case kCVPixelFormatType_OneComponent16Half:
            for y in 0..<h {
                let r = (base + y * row).assumingMemoryBound(to: UInt16.self)
                for x in 0..<w { v[y * w + x] = SpatialPlane.half(r[x]) }
            }
        case kCVPixelFormatType_OneComponent32Float:
            for y in 0..<h {
                let r = (base + y * row).assumingMemoryBound(to: Float.self)
                for x in 0..<w { v[y * w + x] = r[x] }
            }
        default: return nil
        }
        self.init(w: w, h: h, v: v)
    }
}

/// Depth Anything V2 Small (Apache 2.0, Apple's Core ML version; `scripts/depth-model.sh`). nil if the build has none.
final class DepthModel: @unchecked Sendable {
    static let shared: DepthModel? = Bundle.main.url(forResource: "DepthAnything", withExtension: "mlmodelc").map { DepthModel(url: $0) }
    private let url: URL
    private let lock = NSLock()
    private var model: MLModel?
    private init(url: URL) { self.url = url }

    func unload() { DispatchQueue.global(qos: .utility).async { self.lock.withLock { self.model = nil } } }

    /// Larger = nearer. Only on `VisionWork`'s queue.
    func depth(_ image: CGImage) -> SpatialPlane? {
        lock.withLock {
            if model == nil {
                let c = MLModelConfiguration()
                c.computeUnits = .all
                model = try? MLModel(contentsOf: url, configuration: c)
            }
            // the photo is stretched to the model's shape: portraits gave the same depth that way as in their own shape
            guard let model,
                  let input = model.modelDescription.inputDescriptionsByName.first(where: { $0.value.imageConstraint != nil }),
                  let constraint = input.value.imageConstraint,
                  let value = try? MLFeatureValue(cgImage: image, constraint: constraint,
                                                  options: [.cropAndScale: NSNumber(value: VNImageCropAndScaleOption.scaleFill.rawValue)]),
                  let provider = try? MLDictionaryFeatureProvider(dictionary: [input.key: value]),
                  let out = try? model.prediction(from: provider) else { return nil }
            for name in out.featureNames {
                if let b = out.featureValue(for: name)?.imageBufferValue { return SpatialPlane(buffer: b) }
            }
            return nil
        }
    }
}

// MARK: Drawing

/// Device, queue and compiled shader; made once, off the main thread
final class SpatialPipeline: @unchecked Sendable {
    static let shared = SpatialPipeline()
    let device: MTLDevice
    let queue: MTLCommandQueue
    let state: MTLRenderPipelineState

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        do {
            let library = try device.makeLibrary(source: SpatialShader.source, options: nil)
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: "spatial_vertex")
            d.fragmentFunction = library.makeFunction(name: "spatial_fragment")
            d.colorAttachments[0].pixelFormat = .bgra8Unorm
            state = try device.makeRenderPipelineState(descriptor: d)
        } catch {
            print("[Fotos] spatial scene shader:", error)
            return nil
        }
        self.device = device
        self.queue = queue
    }

    func texture(_ bytes: UnsafeRawPointer?, _ w: Int, _ h: Int, _ format: MTLPixelFormat, _ row: Int) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = .shaderRead
        guard let bytes, let t = device.makeTexture(descriptor: d) else { return nil }
        t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: bytes, bytesPerRow: row)
        return t
    }
}

/// Way of the finger that holds the photo (no observed state: the drawing reads it every frame)
@MainActor final class SpatialFinger { var way: CGSize? }

/// The scene in place of the photo
struct SpatialPhotoView: UIViewRepresentable {
    let scene: SpatialScene
    let finger: SpatialFinger
    let paused: Bool

    func makeUIView(context: Context) -> SpatialMetalView { SpatialMetalView(scene: scene, finger: finger) }
    func updateUIView(_ v: SpatialMetalView, context: Context) { v.held = paused }
    static func dismantleUIView(_ v: SpatialMetalView, coordinator: ()) { v.held = true }
}

final class SpatialMetalView: MTKView {
    /// Same layout as `Scene` in the shader
    private struct Uniforms {
        var camera: SIMD2<Float>
        var strength: Float
        var pivot: Float
        var aspect: Float
        var zoom: Float
        var sweep: Float
        var glow: Float
    }
    private static let motion = CMMotionManager()
    private let scene: SpatialScene
    private let finger: SpatialFinger
    private var camera = SpatialCamera(still: UIAccessibility.isReduceMotionEnabled)
    private var last: CFTimeInterval = 0
    /// Nothing of it is to be seen (zoomed in, covered)
    var held = false { didSet { isPaused = held || away } }
    /// The app is in the background: neither pictures nor the sensor
    private var away = false { didSet { isPaused = held || away; Self.sense() } }
    /// Half as many pictures while the iPhone saves power or is hot
    private static var pace: Int {
        let p = ProcessInfo.processInfo
        return p.isLowPowerModeEnabled || p.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue ? 30 : 60
    }
    private var paced: CFTimeInterval = 0

    init(scene: SpatialScene, finger: SpatialFinger) {
        self.scene = scene
        self.finger = finger
        super.init(frame: .zero, device: SpatialPipeline.shared?.device)
        colorPixelFormat = .bgra8Unorm
        (layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        preferredFramesPerSecond = Self.pace
        backgroundColor = .clear
        isUserInteractionEnabled = false
        let c = NotificationCenter.default
        c.addObserver(self, selector: #selector(left), name: UIApplication.didEnterBackgroundNotification, object: nil)
        c.addObserver(self, selector: #selector(returned), name: UIApplication.willEnterForegroundNotification, object: nil)
    }
    @objc private func left() { away = true }
    @objc private func returned() { last = 0; away = false }
    required init(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard !camera.still, Self.motion.isDeviceMotionAvailable else { return }
        if window != nil {
            Self.shown.add(self)
            Self.sense()
        } else {
            // the next photo's scene may be there already and need the sensor
            DispatchQueue.main.async { Self.sense() }
        }
    }
    /// The sensor runs while a scene is on the screen, as often as a picture is drawn
    private static func sense() {
        guard shown.allObjects.contains(where: { $0.window != nil && !$0.away }) else { return motion.stopDeviceMotionUpdates() }
        motion.deviceMotionUpdateInterval = 1 / Double(pace)
        if !motion.isDeviceMotionActive { motion.startDeviceMotionUpdates() }
    }
    private static let shown = NSHashTable<SpatialMetalView>.weakObjects()

    /// Turn of the iPhone about the screen's axes, however it is held
    private var rate: (x: Double, y: Double) {
        guard !camera.still, let r = Self.motion.deviceMotion?.rotationRate else { return (0, 0) }
        switch window?.windowScene?.interfaceOrientation {
        case .landscapeRight: return (-r.y, r.x)
        case .landscapeLeft: return (r.y, -r.x)
        case .portraitUpsideDown: return (-r.x, -r.y)
        default: return (r.x, r.y)
        }
    }

    override func draw(_ rect: CGRect) {
        guard bounds.width > 1, let gpu = SpatialPipeline.shared, let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
              let buffer = gpu.queue.makeCommandBuffer(), let e = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        let now = CACurrentMediaTime()
        // Low Power Mode or heat may come and go meanwhile
        if now - paced > 2 {
            paced = now
            if preferredFramesPerSecond != Self.pace { preferredFramesPerSecond = Self.pace; Self.sense() }
        }
        let way = finger.way.map { (x: Double($0.width / bounds.width), y: Double($0.height / bounds.width)) }
        camera.step(dt: last == 0 ? 0 : now - last, rate: rate, finger: way)
        last = now

        let strength: Float = 0.04
        // How far an edge can come into the picture. Below a half, or `zoom` turns over: a panorama would get there
        let farthest = max(scene.pivot, 1 - scene.pivot) * strength
        let reach = min(scene.aspect > 1 ? farthest * scene.aspect : farthest, 0.4)
        var u = Uniforms(camera: SIMD2(Float(camera.x), Float(camera.y)), strength: strength, pivot: scene.pivot, aspect: scene.aspect,
                         zoom: 1 / (1 - 2 * reach), sweep: Float(camera.sweep), glow: camera.still ? 0 : 1)
        e.setRenderPipelineState(gpu.state)
        e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        for (i, t) in scene.textures.enumerated() { e.setFragmentTexture(t, index: i) }
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }
}
