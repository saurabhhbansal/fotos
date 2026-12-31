import CoreImage
import CoreImage.CIFilterBuiltins

// What a portrait's depth is used for: blur behind the person, and light on the face.
// The numbers decide how saved edits look. Changing one changes every portrait edited before.

extension CIImage {
    /// Every channel becomes `start + slope × value`, kept between 0 and 1 unless `open`
    func ramp(_ slope: Double, from start: Double, open: Bool = false) -> CIImage {
        let f = CIFilter.colorMatrix()
        f.inputImage = self
        let row = CIVector(x: slope, y: 0, z: 0, w: 0)
        (f.rVector, f.gVector, f.bVector) = (row, row, row)
        f.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        f.biasVector = CIVector(x: start, y: start, z: start, w: 1)
        guard let out = f.outputImage else { return self }
        return open ? out : out.applyingFilter("CIColorClamp")
    }
    /// Part of the way to another picture: 0 stays here, 1 is there
    func toward(_ other: CIImage, by amount: Double) -> CIImage {
        guard amount < 0.999 else { return other }
        let f = CIFilter.dissolveTransition()
        f.inputImage = self; f.targetImage = other; f.time = Float(amount)
        return f.outputImage ?? self
    }
    /// `other` shows where the mask is white
    func showing(_ other: CIImage, where mask: CIImage) -> CIImage {
        let f = CIFilter.blendWithMask()
        f.inputImage = other; f.backgroundImage = self; f.maskImage = mask
        return f.outputImage ?? self
    }
    /// Brighter or darker by so many stops
    func exposed(_ stops: Double) -> CIImage {
        let f = CIFilter.exposureAdjust()
        f.inputImage = self; f.ev = Float(stops)
        return f.outputImage ?? self
    }
    /// The lighter of two pictures at every place
    func lighter(_ other: CIImage) -> CIImage {
        let f = CIFilter.lightenBlendMode()
        f.inputImage = self; f.backgroundImage = other
        return f.outputImage ?? self
    }
}

// MARK: Blur

extension EditRenderer {
    /// The background out of focus, as a lens of this aperture would show it. What is at the focus or nearer stays sharp.
    /// Own arithmetic: `CIDepthBlurEffect` needs a private framework of Apple's and crashes without it.
    func depthBlur(_ img: CIImage, depth: DepthMaps, aperture: Double, focus: CGPoint? = nil) -> CIImage {
        let frame = img.extent, strongest = frame.width * 0.03
        guard strongest > 0.5, let range = depthRange(depth.disparity) else { return img }
        let plane = focus.flatMap { nearness(depth, around: $0) } ?? focusDisparity(depth)
            ?? range.upperBound - 0.15 * (range.upperBound - range.lowerBound)
        // Disparity is large for near things. The blur grows with the way behind the focus, faster for a small f-number,
        // and gently at first. No lens is faster than ƒ0.5 (0 in a damaged edit would blur everything).
        let growth = 2.8 / max(0.5, aperture)
        var blur = depth.disparity.ramp(-growth, from: growth * plane)
            .applyingFilter("CIGammaAdjust", parameters: ["inputPower": 1.3])
            .cropped(to: depth.disparity.extent)
        blur = Self.fit(blur, to: frame)
        // The person stays sharp as a whole, unless the focus was put beside them
        if let matte = depth.matte, focus.map({ isPerson(matte, at: $0) }) ?? true {
            let others = CIFilter.multiplyCompositing()
            others.inputImage = blur
            others.backgroundImage = Self.fit(matte, to: frame).ramp(-2, from: 1)
            blur = others.outputImage ?? blur
        }
        let lens = CIFilter.maskedVariableBlur()
        lens.inputImage = img.clampedToExtent()
        lens.mask = blur.clampedToExtent().applyingGaussianBlur(sigma: max(1, frame.width / 1500)).cropped(to: frame)
        lens.radius = Float(strongest)
        return lens.outputImage?.cropped(to: frame) ?? img
    }

    /// The farthest and the nearest value of a depth map; nil when it is flat and says nothing
    private func depthRange(_ map: CIImage) -> ClosedRange<Double>? {
        guard map.extent.width > 0, map.extent.height > 0 else { return nil }
        let f = CIFilter.areaMinMaxRed()
        f.inputImage = map; f.extent = map.extent
        guard let ends = f.outputImage.flatMap({ pixel($0) }) else { return nil }
        let a = Double(ends[0]), b = Double(ends[1])
        return abs(b - a) > 0.001 ? min(a, b)...max(a, b) : nil
    }

    /// Pixels of a map around a tapped point (0…1, y runs down), `side` wide and high
    private func patch(_ map: CGRect, around p: CGPoint, side: CGSize) -> CGRect {
        let middle = CGPoint(x: map.minX + map.width * p.x, y: map.maxY - map.height * p.y)
        return CGRect(origin: middle, size: .zero).insetBy(dx: -side.width / 2, dy: -side.height / 2).intersection(map)
    }

    private func isPerson(_ matte: CIImage, at p: CGPoint) -> Bool {
        let area = patch(matte.extent, around: p, side: CGSize(width: 4, height: 4))
        guard !area.isEmpty else { return false }
        let f = CIFilter.areaAverage()
        f.inputImage = matte; f.extent = area
        return f.outputImage.flatMap { pixel($0) }.map { $0[0] > 0.5 } ?? true
    }

    /// How near the tapped thing is. A fifth of the picture's width is looked at, and three quarters of it may lie farther
    /// away: a finger is seldom exact, and the nearer thing is the one that was meant.
    private func nearness(_ depth: DepthMaps, around p: CGPoint) -> Double? {
        let map = depth.disparity.extent, side = map.width * 0.2
        let area = patch(map, around: p, side: CGSize(width: side, height: min(side, map.height))).integral
        guard !area.isEmpty else { return nil }
        let across = Int(area.width), channels = 4
        var raw = [Float](repeating: 0, count: across * Int(area.height) * channels)
        context.render(depth.disparity, toBitmap: &raw, rowBytes: across * channels * MemoryLayout<Float>.size, bounds: area,
                       format: .RGBAf, colorSpace: nil)
        var found: [Float] = []
        for i in raw.indices where i % channels == 0 && raw[i].isFinite { found.append(raw[i]) }
        guard !found.isEmpty else { return nil }
        found.sort()
        return Double(found[found.count * 3 / 4])
    }
}

// MARK: Light

extension PortraitLight {
    /// How far the slider goes in truth. All effects come quickly at first, the dark ones even more so.
    func effect(at slider: Double) -> Double {
        let x = min(max(slider, 0), 1)
        return switch self {
        case .natural: 0
        case .studio, .highKeyMono: pow(x, 0.75)
        case .contour, .stage, .stageMono: x * (1.8 - 0.8 * x)
        }
    }
    /// Shadows on the sides of the face and around the person
    fileprivate var isDark: Bool { self == .contour || self == .stage || self == .stageMono }
    fileprivate var isMono: Bool { self == .stageMono || self == .highKeyMono }
    /// What stands behind the person instead of the room
    fileprivate var backdrop: CIColor? {
        switch self {
        case .stage, .stageMono: .black
        case .highKeyMono: .white
        case .natural, .studio, .contour: nil
        }
    }
}

/// A soft oval of light or shadow on a face
private struct Lamp {
    /// In widths and heights of the face, from its lower left corner
    let place: CGRect
    /// Brighter (+) or darker (−)
    var stops = 0.0
    /// 1 fades over most of the oval, 0 would be a hard edge
    var softness = 1.0

    static let face = Lamp(place: CGRect(x: -0.08, y: -0.12, width: 1.16, height: 1.24), softness: 0.8)
    /// Both cheeks catch light, the chin throws a shadow
    static let studio = [Lamp(place: CGRect(x: 0.12, y: 0.25, width: 0.32, height: 0.24), stops: 0.3),
                         Lamp(place: CGRect(x: 0.56, y: 0.25, width: 0.32, height: 0.24), stops: 0.3),
                         Lamp(place: CGRect(x: 0.2, y: -0.18, width: 0.6, height: 0.22), stops: -0.35)]
    static let sides = [Lamp(place: CGRect(x: -0.05, y: 0.1, width: 0.3, height: 0.75), stops: -0.55),
                        Lamp(place: CGRect(x: 0.75, y: 0.1, width: 0.3, height: 0.75), stops: -0.55)]

    /// White in the middle of the oval, black outside
    func mask(on face: CGRect, in frame: CGRect) -> CIImage {
        let half = CGSize(width: place.width * face.width / 2, height: place.height * face.height / 2)
        let r = max(half.width, half.height, 0.5)
        let disc = CIFilter.radialGradient()
        disc.center = .zero
        disc.radius0 = Float(r * (1 - 0.6 * softness)); disc.radius1 = Float(r)
        disc.color0 = .white; disc.color1 = .black
        let lay = CGAffineTransform(translationX: face.minX + place.midX * face.width, y: face.minY + place.midY * face.height)
            .scaledBy(x: half.width / r, y: half.height / r)
        return (disc.outputImage ?? .black).transformed(by: lay).cropped(to: frame)
    }
    func shine(on img: CIImage, _ face: CGRect) -> CIImage {
        img.showing(img.exposed(stops), where: mask(on: face, in: img.extent))
    }
}

extension EditRenderer {
    /// The chosen portrait light. Its strength decides about the face alone; a backdrop is there as a whole or not.
    func portraitLight(_ img: CIImage, depth: DepthMaps, _ s: EditState) -> CIImage {
        let light = s.light, frame = img.extent
        guard light != .natural else { return img }
        let faces = lightFaces(frame, depth)
        let ovals = faces.reduce(CIImage(color: .black).cropped(to: frame)) { Lamp.face.mask(on: $1, in: frame).lighter($0) }

        var lit = img.showing(freshened(img), where: ovals)
        for face in faces {
            for lamp in Lamp.studio + (light.isDark ? Lamp.sides : []) { lit = lamp.shine(on: lit, face) }
        }
        if light.isDark {
            let person = depth.matte.map { Self.fit($0, to: frame).lighter(ovals) } ?? ovals
            let soft = person.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: frame.width / 60]).cropped(to: frame)
            lit = lit.exposed(-0.6).showing(lit, where: soft)
                .applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: frame.width / 120, kCIInputIntensityKey: 0.25])
        }
        var out = img.toward(lit, by: light.effect(at: s.strength(light)))

        if let colour = light.backdrop, let matte = depth.matte {
            let person = Self.fit(matte, to: frame).applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.6])
                .applyingFilter("CIColorClamp").cropped(to: frame)
            if light == .highKeyMono { out = out.exposed(0.25) }
            out = CIImage(color: colour).cropped(to: frame)
                .showing(out.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: 0.3]), where: person)
        }
        if light.isMono {
            out = out.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0, kCIInputContrastKey: 1.12])
        }
        return out.cropped(to: frame)
    }

    /// The face as a studio lamp shows it: brighter, open shadows, a little more colour
    private func freshened(_ img: CIImage) -> CIImage {
        let open = CIFilter.highlightShadowAdjust()
        open.inputImage = img.exposed(0.35); open.shadowAmount = 0.35; open.highlightAmount = 0.95
        let rich = CIFilter.vibrance()
        rich.inputImage = open.outputImage; rich.amount = 0.15
        return rich.outputImage ?? img
    }
}

// MARK: Styles: texture and grain

extension EditRenderer {
    /// Fine contrast (+) or softened details (−). Sizes follow the picture's, so the preview shows what is saved.
    func textured(_ img: CIImage, _ amount: Double) -> CIImage {
        guard abs(amount) > 0.005 else { return img }
        let frame = img.extent, unit = max(frame.width, frame.height) / 1500, open = img.clampedToExtent()
        if amount < 0 {
            return img.toward(open.applyingGaussianBlur(sigma: 1.6 * unit).cropped(to: frame), by: -0.7 * amount)
        }
        let crisp = CIFilter.unsharpMask()
        crisp.inputImage = open; crisp.radius = Float(2.5 * unit); crisp.intensity = Float(0.9 * amount)
        return crisp.outputImage?.cropped(to: frame) ?? img
    }

    /// Film grain, the same at every render: one channel of Core Image's fixed noise, grey around the middle.
    func grained(_ img: CIImage, _ amount: Double) -> CIImage {
        guard amount > 0.005, let noise = CIFilter.randomGenerator().outputImage else { return img }
        let frame = img.extent, size = max(1, max(frame.width, frame.height) / 1500 * 1.2), depth = 0.55 * amount
        let lay = CGAffineTransform(translationX: frame.minX, y: frame.minY).scaledBy(x: size, y: size)
        let film = CIFilter.softLightBlendMode()
        // (the noise goes beyond white in places: those are the bright specks)
        film.inputImage = noise.transformed(by: lay).ramp(depth, from: (1 - depth) / 2, open: true).cropped(to: frame)
        film.backgroundImage = img
        return film.outputImage ?? img
    }
}
