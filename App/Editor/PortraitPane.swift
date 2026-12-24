import SwiftUI

/// Something set in the editor holds on for a moment before the bars come back.
@MainActor
enum Linger {
    #if DEBUG
    /// Tests: long enough for a picture of what is only there while a finger is down
    static let extra = Double(ProcessInfo.processInfo.environment["HR_EDIT_LINGER"] ?? "") ?? 0
    #else
    static let extra = 0.0
    #endif
    static func after(_ seconds: Double, _ work: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        guard seconds + extra > 0 else { work(); return nil }
        return Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds + extra))
            if !Task.isCancelled { work() }
        }
    }
}

enum PortraitPane { case light, aperture }

/// Portrait's ruler as in Photos: thirds of a stop from ƒ1.4 to ƒ16 and, one further, OFF. Full stops are brighter, a dot
/// stands over the aperture the photo was taken with. What the needle has just passed stands up and sinks back.
/// Measured in the owner's recording and Apple's pictures of the editor.
struct ApertureDial: View {
    /// nil: Portrait is off
    @Binding var value: Double?
    var home: Double
    var onEditing: (Bool) -> Void = { _ in }
    static let stops: [Double] = [1.4, 1.6, 1.8, 2.0, 2.2, 2.5, 2.8, 3.2, 3.5, 4.0, 4.5, 5.0, 5.6, 6.3, 7.1, 8, 9, 10, 11, 13, 14, 16]
    static let full: Set<Double> = [1.4, 2.0, 2.8, 4.0, 5.6, 8, 11, 16]
    static func stop(_ f: Double) -> Int { stops.indices.min { abs(stops[$0] - f) < abs(stops[$1] - f) } ?? 0 }
    /// The last mark
    static var off: Int { stops.count }
    private static let spacing: CGFloat = 15
    @State private var start: (x: CGFloat, index: Int)?
    @GestureState private var touched = false
    /// When the needle passed a mark
    @State private var passed: [Int: Date] = [:]
    @State private var moving = false
    @State private var rest: Task<Void, Never>?
    private var index: Int { value.map(Self.stop) ?? Self.off }

    var body: some View {
        TimelineView(.animation(paused: !moving)) { time in
            Marks(at: Double(index), original: Self.stop(home), passed: moving ? passed : [:], now: time.date)
        }
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.12),
                                     .init(color: .black, location: 0.88), .init(color: .clear, location: 1)],
                             startPoint: .leading, endPoint: .trailing))
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .updating($touched) { _, on, _ in on = true }
            .onChanged { g in
                if start == nil { rest?.cancel(); start = (g.startLocation.x, index); moving = true; onEditing(true) }
                guard let s = start else { return }
                let steps = Int(((g.location.x - s.x) / Self.spacing).rounded())
                go(to: s.index - steps)
            }
            .onEnded { _ in settle() })
        .onChange(of: touched) { _, on in if !on { settle() } }
        .onDisappear { rest?.cancel(); if start != nil || moving { start = nil; moving = false; onEditing(false) } }
        .accessibilityElement()
        .accessibilityLabel(String(localized: "Blendenöffnung"))
        .accessibilityValue(value.map { "ƒ " + FNumber.text($0) } ?? "Off")
        .accessibilityIdentifier("editor.aperture.dial")
        .accessibilityAdjustableAction { d in go(to: index + (d == .increment ? 1 : -1)) }
    }
    private func go(to wanted: Int) {
        let old = index, new = max(0, min(Self.off, wanted))
        guard new != old else { return }
        let now = Date.now
        for i in min(old, new)...max(old, new) where i != new { passed[i] = now }
        value = new == Self.off ? nil : Self.stops[new]
        if new == Self.off || old == Self.off { Haptics.rigid() } else { Haptics.selection() }
    }
    /// The finger is gone: the marks sink back, then everything is quiet again
    private func settle() {
        guard start != nil else { return }
        start = nil
        rest = Linger.after(0) { onEditing(false) }
        Task { try? await Task.sleep(for: .seconds(0.7)); if start == nil { moving = false; passed = [:] } }
    }

    /// Slides when Portrait is switched on or off; under a finger it goes from mark to mark
    private struct Marks: View, Animatable {
        var at: Double
        let original: Int
        let passed: [Int: Date]
        let now: Date
        var animatableData: Double { get { at } set { at = newValue } }
        var body: some View {
            Canvas { ctx, size in
                let mid = size.width / 2, base = size.height - 14
                for i in 0...ApertureDial.off {
                    let x: CGFloat = mid + CGFloat(Double(i) - at) * ApertureDial.spacing
                    guard x > -10 && x < size.width + 10 else { continue }
                    if i == original { ctx.fill(Path(ellipseIn: CGRect(x: x - 3, y: base - 26, width: 6, height: 6)), with: .color(.primary.opacity(0.35))) }
                    guard abs(Double(i) - at) > 0.5 else { continue }
                    let age: Double = passed[i].map { now.timeIntervalSince($0) } ?? 1
                    let left: Double = max(0, min(1, 1 - (age - 0.08) / 0.42)), up: Double = left * left * (3 - 2 * left)
                    let full = i == ApertureDial.off || ApertureDial.full.contains(ApertureDial.stops[i])
                    let bright: Double = full ? 0.8 : 0.4, h: CGFloat = 13 + 13 * CGFloat(up)
                    ctx.fill(Path(CGRect(x: x - 0.75, y: base - h, width: 1.5, height: h)), with: .color(.primary.opacity(bright + (1 - bright) * up)))
                }
                ctx.fill(Path(CGRect(x: mid - 1, y: base - 26, width: 2, height: 26)), with: .color(.yellow))
            }
        }
    }
}

/// Portrait's lights as in Photos. At rest the lamps stand in a row below the photo, the chosen one in a yellow cube; under
/// a finger they rise onto a wheel over the photo's lower edge, with the light's name. Its own frame is only the row.
/// Measured in the owner's recording (402 pt wide): wheel of radius 190, 15.5° apart, the disc behind it 226.
struct LightWheel: View {
    @Binding var light: PortraitLight
    let active: Bool
    var onEditing: (Bool) -> Void = { _ in }
    /// Which one is in the middle; between two of them while a finger turns the wheel
    @State private var turn: Double?
    @State private var from: Double?
    @State private var raised = false
    @State private var rest: Task<Void, Never>?
    @State private var half: CGFloat = 200
    @GestureState private var touched = false
    static let height: CGFloat = 71
    private static let radius = 190.0, step = 15.5
    /// The middle of the cube, from the lower edge of the photo
    private static let low: CGFloat = 35, high: CGFloat = -29
    private static let lamps = PortraitLight.allCases
    private var chosen: Int { Self.lamps.firstIndex(of: light) ?? 0 }

    var body: some View {
        let now = turn ?? Double(chosen), top = raised ? Self.high : Self.low
        GeometryReader { g in
            let mid = g.size.width / 2
            disc.position(x: mid, y: top + 190).opacity(raised ? 1 : 0)
            ForEach(Array(Self.lamps.enumerated()), id: \.element) { i, l in
                lamp(l, away: Double(i) - now, mid: mid, top: top)
            }
            LampCube(turn: now, light: light, line: active ? .yellow : .primary)
                .frame(width: 60, height: 60).scaleEffect(raised ? 1 : 0.77).position(x: mid, y: top)
            name.position(x: mid, y: top - 58).opacity(raised ? 1 : 0)
        }
        .frame(height: Self.height)
        .contentShape(.rect)
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .updating($touched) { _, on, _ in on = true }
            .onChanged { g in
                guard abs(g.translation.width) > 6 || from != nil else { return }
                if from == nil { from = now; rise() }
                let wanted: Double = (from ?? 0) - Double(g.translation.width) / 53
                let t: Double = max(-0.3, min(Double(Self.lamps.count) - 0.7, wanted))
                turn = t; choose(Int(t.rounded()))
            }
            .onEnded { g in
                guard abs(g.translation.width) <= 6, from == nil else { release(); return }
                // a tap on a lamp
                let x: CGFloat = g.location.x - half
                let i = Self.lamps.indices.min { abs(lampX($0) - x) < abs(lampX($1) - x) } ?? chosen
                rise()
                withAnimation(.snappy) { choose(i) }
                sink(after: 0.6)
            })
        .onChange(of: touched) { _, on in if !on { release() } }        // also when the system took the finger away
        .onGeometryChange(for: CGFloat.self) { $0.size.width / 2 } action: { half = $0 }
        .onDisappear { rest?.cancel(); if raised { raised = false; onEditing(false) } }
        .accessibilityElement()
        .accessibilityLabel("Portrait Lighting").accessibilityValue(light.title).accessibilityIdentifier("editor.light")
        .accessibilityAdjustableAction { choose(chosen + ($0 == .increment ? 1 : -1)) }
    }
    private var disc: some View {
        Circle().fill(Color(.systemBackground).opacity(0.35)).overlay { Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5) }
            .frame(width: 452, height: 452)
            .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.2), .init(color: .clear, location: 0.4)], startPoint: .top, endPoint: .bottom))
            .allowsHitTesting(false)
    }
    private var name: some View {
        Text(light.title).font(.system(size: 15)).kerning(0.3).foregroundStyle(Color.black.opacity(0.8)).lineLimit(1).fixedSize()
            .contentTransition(.opacity)
            .padding(.horizontal, 8).frame(height: 24)
            .background(Color.yellow, in: .rect(cornerRadius: 4))
    }
    private func lamp(_ l: PortraitLight, away: Double, mid: CGFloat, top: CGFloat) -> some View {
        let far: Double = abs(away), near: Double = max(0, 1 - far * 2)
        let size: Double = raised ? 1 : 0.76 * pow(0.945, far)
        let seen: Double = raised ? 4.6 - far : 1.15 - 0.16 * far
        let place: CGPoint = Self.place(away, raised: raised)
        return LampBall(light: l, ring: l == .natural ? 1 : 1 - near)
            .scaleEffect(size).opacity(max(0, min(1, seen)))
            .position(x: mid + place.x, y: top + place.y)
    }
    private func release() {
        guard from != nil else { return }
        from = nil
        withAnimation(.snappy) { turn = nil }
        sink(after: 0.35)
    }
    private func rise() {
        rest?.cancel()
        guard !raised else { return }
        withAnimation(.snappy(duration: 0.3)) { raised = true }
        onEditing(true)
    }
    private func sink(after seconds: Double) {
        rest?.cancel()
        rest = Linger.after(seconds) {
            withAnimation(.snappy(duration: 0.35)) { raised = false }
            onEditing(false)
        }
    }
    private func lampX(_ i: Int) -> CGFloat { Self.place(Double(i - chosen), raised: raised).x }
    /// Where a lamp stands, so many steps away from the middle: on the wheel, or in the row that gets smaller outwards
    private static func place(_ steps: Double, raised: Bool) -> CGPoint {
        if raised {
            let a: Double = steps * step * Double.pi / 180
            return CGPoint(x: radius * sin(a), y: radius * (1 - cos(a)))
        }
        let x: Double = 47.5 * (1 - pow(0.91, abs(steps))) / 0.09
        return CGPoint(x: steps < 0 ? -x : x, y: 0)
    }
    private func choose(_ i: Int) {
        let l = Self.lamps[max(0, min(Self.lamps.count - 1, i))]
        if l != light || !active { Haptics.selection(); light = l }
    }
}

/// The cube around the chosen lamp, seen from above. It turns with the wheel; its walls are lit the way the light does it.
private struct LampCube: View, Animatable {
    var turn: Double
    let light: PortraitLight
    let line: Color
    var animatableData: Double { get { turn } set { turn = newValue } }

    /// Brightness of the top, of the walls' upper and lower edge
    private var walls: (top: Double, upper: Double, lower: Double)? {
        switch light {
        case .natural: nil
        case .studio: (0.95, 0.85, 0.55)
        case .contour: (0.88, 0.5, 0.82)
        case .stage: (0.05, 0.08, 0.85)
        case .stageMono: (0.05, 0.16, 0.7)
        case .highKeyMono: (1, 0.96, 0.7)
        }
    }

    var body: some View {
        let half: Double = 14.4, off: Double = turn - turn.rounded(), angle: Double = (0.5 + off) * Double.pi / 2
        // 35.3°: at rest a regular hexagon
        let up: Double = 0.8165, deep: Double = 0.5774
        func point(_ x: Double, _ y: Double, _ z: Double) -> CGPoint {
            let side: Double = x * cos(angle) - z * sin(angle), front: Double = x * sin(angle) + z * cos(angle)
            let across: Double = 30 + half * side, down: Double = 30 + half * (front * deep - y * up)
            return CGPoint(x: across, y: down)
        }
        func face(_ p: [CGPoint]) -> Path {
            var path = Path()
            path.addLines(p)
            path.closeSubpath()
            return path
        }
        let top: Path = face([point(-1, 1, -1), point(1, 1, -1), point(1, 1, 1), point(-1, 1, 1)])
        // the walls that look at us; each stands between two corners
        let corners: [SIMD2<Double>] = [SIMD2(-1, 1), SIMD2(1, 1), SIMD2(1, -1), SIMD2(-1, -1)]
        var paths: [Path] = []
        for i in 0..<4 {
            let a = corners[i], b = corners[(i + 1) % 4], out = (a + b) / 2
            let towards: Double = out.x * sin(angle) + out.y * cos(angle)
            guard towards > 0.01 else { continue }
            paths.append(face([point(a.x, 1, a.y), point(b.x, 1, b.y), point(b.x, -1, b.y), point(a.x, -1, a.y)]))
        }
        return drawing(top, paths)
    }
    private func drawing(_ top: Path, _ paths: [Path]) -> some View {
        Canvas { ctx, _ in
            if let w = walls {
                ctx.fill(top, with: .color(Color(white: w.top).opacity(0.9)))
                for p in paths {
                    let r = p.boundingRect
                    ctx.fill(p, with: .linearGradient(Gradient(colors: [Color(white: w.upper).opacity(0.9), Color(white: w.lower).opacity(0.9)]),
                                                      startPoint: CGPoint(x: r.midX, y: r.minY), endPoint: CGPoint(x: r.midX, y: r.maxY)))
                }
                // the lamp shines through
                let ball = Path(ellipseIn: CGRect(x: 23, y: 22, width: 14, height: 14)), dark: Double = w.top < 0.5 ? 0.45 : 0.62
                ctx.fill(ball, with: .radialGradient(Gradient(colors: [Color(white: 0.92), Color(white: dark)]), center: CGPoint(x: 29, y: 26), startRadius: 0, endRadius: 10))
            }
            for p in paths + [top] { ctx.stroke(p, with: .color(line), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round)) }
        }
        .allowsHitTesting(false)
    }
}

/// A small ball in the light it stands for
private struct LampBall: View {
    let light: PortraitLight
    let ring: Double
    private var look: (bright: Double, dark: Double, from: UnitPoint) {
        switch light {
        case .natural: (1, 0.72, .init(x: 0.5, y: 0.35)); case .studio: (0.75, 0.35, .init(x: 0.5, y: 0.3)); case .contour: (1, 0.12, .init(x: 0.5, y: 0.1))
        case .stage: (0.6, 0.1, .init(x: 0.5, y: 0.95)); case .stageMono: (0.5, 0.05, .init(x: 0.5, y: 0.05)); case .highKeyMono: (0.9, 0.5, .init(x: 0.5, y: 0.4))
        }
    }
    var body: some View {
        Circle().fill(RadialGradient(colors: [Color(white: look.bright), Color(white: look.dark)], center: look.from, startRadius: 0, endRadius: 12))
            .frame(width: 16, height: 16)
            .overlay {
                Circle().strokeBorder(style: StrokeStyle(lineWidth: light == .natural ? 1.5 : 1, lineCap: .round, dash: light == .natural ? [0.1, 5.4] : []))
                    .foregroundStyle(light == .natural ? Color.primary.opacity(0.85 * ring) : Color(white: 0.55).opacity(0.75 * ring))
                    .frame(width: 28, height: 28)
            }
            .shadow(color: .black.opacity(0.2), radius: 1.5, y: 0.5)
    }
}
