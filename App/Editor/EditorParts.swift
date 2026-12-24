import SwiftUI

/// Photos' aspect ratios, in its order.
enum AspectChoice: String, CaseIterable, Identifiable {
    case original, free, square, wallpaper, r916, r45, r57, r34, r35, r23
    var id: String { rawValue }
    /// Short side : long side
    private var sides: (short: Int, long: Int)? {
        switch self {
        case .r916: (9, 16); case .r45: (4, 5); case .r57: (5, 7); case .r34: (3, 4); case .r35: (3, 5); case .r23: (2, 3)
        default: nil
        }
    }
    func title(wide: Bool) -> String {
        switch self {
        case .free: "Freeform"; case .original: "Original"; case .square: "Square"; case .wallpaper: "Wallpaper"
        default: sides.map { wide ? "\($0.long):\($0.short)" : "\($0.short):\($0.long)" } ?? ""
        }
    }
    /// Portrait and landscape differ
    var turns: Bool { sides != nil }
    /// Width / height; nil = any
    func ratio(_ size: CGSize, wide: Bool, screen: CGSize) -> CGFloat? {
        switch self {
        case .free: return nil
        case .original: return size.width / size.height
        case .square: return 1
        case .wallpaper: return min(screen.width, screen.height) / max(screen.width, screen.height)
        default:
            guard let s = sides else { return nil }
            return wide ? CGFloat(s.long) / CGFloat(s.short) : CGFloat(s.short) / CGFloat(s.long)
        }
    }
}

/// A row of round buttons that is a dial itself: the one in the middle is active. A swipe chooses, a tap on another
/// one brings it to the middle, a tap on the middle one is `press`. While the ruler moves only the middle one is there.
struct DialRow<Item: Hashable, Label: View>: View {
    let items: [Item]
    @Binding var shown: Item
    let scrubbing: Bool
    var press: (Item) -> Void = { _ in }
    @ViewBuilder let label: (Item) -> Label
    @State private var current: Item?
    @State private var width: CGFloat = 390

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: AdjustDial.gap) {
                ForEach(items, id: \.self) { d in
                    label(d)
                        .contentShape(Circle())
                        .onTapGesture { if d == shown { press(d) } else { withAnimation(.snappy) { current = d } } }
                        .opacity(scrubbing && d != shown ? 0 : 1)
                }
            }
            .scrollTargetLayout()
            .padding(.vertical, 3)      // room for the rings, else they are cut off at the top and bottom
        }
        .contentMargins(.horizontal, max(0, (width - AdjustDial.size) / 2), for: .scrollContent)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .scrollTargetBehavior(.viewAligned)
        .scrollPosition(id: $current, anchor: .center)
        .scrollIndicators(.hidden)
        .scrollDisabled(scrubbing)
        .frame(height: AdjustDial.size + 6)
        .onChange(of: current) { _, new in
            guard let new, new != shown else { return }
            shown = new
            Haptics.selection()
        }
        // scrollPosition does not jump to the chosen button by itself when it is built
        .onAppear { let start = shown; Task { @MainActor in current = start } }
    }
}

/// Eintrag in der Reglerreihe: zuerst „Auto“, dann die 15 Regler.
enum DialItem: Hashable {
    case auto
    case adjust(Adjust)
    static let all: [DialItem] = [.auto] + Adjust.allCases.map(DialItem.adjust)
    var title: String {
        switch self { case .auto: String(localized: "Auto"); case .adjust(let a): a.title }
    }
    var range: ClosedRange<Double> {
        switch self { case .auto: -1...1; case .adjust(let a): a.range }
    }
}

extension Color {
    /// Inside of the editor's round buttons
    static let dialFill = Color(uiColor: UIColor { $0.userInterfaceStyle == .light ? UIColor(white: 0.93, alpha: 1) : UIColor(white: 0.12, alpha: 1) })
}

/// The round button's ring: grey, with an arc for the value (clockwise for +, the other way for −).
struct ValueRing: View {
    let share: Double
    let tint: Color
    var body: some View {
        ZStack {
            Circle().fill(Color.dialFill)
            if share != 0 {
                Circle().stroke(tint.opacity(0.3), lineWidth: 2)
                Circle().trim(from: 0, to: min(1, abs(share)))
                    .stroke(tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .scaleEffect(x: share < 0 ? -1 : 1)
            } else {
                Circle().strokeBorder(Color(uiColor: .systemGray2).opacity(0.62), lineWidth: 2.2)
            }
        }
    }
}

/// Runder Regler-Knopf wie in Fotos: grauer Ring, bei Wert ≠ 0 gelber Bogen (Auto-Vorschlag: weißer Bogen),
/// der Knopf in der Mitte zeigt statt des Symbols die Zahl. Ausgeschaltet = blass.
struct AdjustDial: View {
    static let size: CGFloat = 50.7
    /// Between two buttons (Photos: 71 pt from middle to middle)
    static let gap: CGFloat = 20.3
    let item: DialItem
    /// The value the slider would have, on or not
    let value: Double
    let on: Bool
    /// Only Auto set it: white ring instead of yellow
    let auto: Bool
    let centered: Bool

    init(item: DialItem, state: EditState, centered: Bool) {
        self.item = item; self.centered = centered
        switch item {
        case .auto: value = 0; on = state.auto; auto = true
        case .adjust(let a): value = state.storedValue(a); on = !state.disabled.contains(a); auto = state.isAuto(a)
        }
    }

    var body: some View {
        Group {
            switch item {
            case .auto:
                ZStack {
                    Circle().fill(on ? Color.primary : Color(uiColor: .systemGray4))
                    Image(systemName: "wand.and.stars").font(.system(size: 23))
                        .foregroundStyle(on ? Color(uiColor: .systemBackground) : .primary)
                }
            case .adjust(let a):
                let v = value
                let tint: Color = auto ? .primary : .yellow
                ZStack {
                    ValueRing(share: on ? v : 0, tint: tint)
                    if centered && v != 0 && on {
                        Text("\(Int((v * 100).rounded()))").font(.system(size: 17, weight: .regular).monospacedDigit())
                            .foregroundStyle(tint)
                    } else {
                        AdjustGlyph(adjust: a).frame(width: 19, height: 19)
                    }
                }
                .opacity(on ? 1 : 0.35)
            }
        }
        .frame(width: Self.size, height: Self.size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.title)
        .accessibilityValue(item == .auto ? "" : String(Int((value * 100).rounded())))
        .accessibilityAddTraits(on && item == .auto ? [.isButton, .isSelected] : .isButton)
    }
}

/// Die Symbole aus Fotos, wo es kein passendes SF-Symbol gibt, selbst gezeichnet.
struct AdjustGlyph: View {
    let adjust: Adjust
    private let line: CGFloat = 1.4

    var body: some View {
        switch adjust {
        case .exposure: sf("plusminus.circle")
        case .brilliance:
            GeometryReader { g in
                let d = g.size.width, bg = Color.dialFill
                ZStack {
                    Rectangle().fill(.primary).frame(width: d / 2, height: d).offset(x: d / 4)
                    Circle().fill(.primary).frame(width: d / 2, height: d / 2).offset(y: -d / 4)
                    Circle().fill(bg).frame(width: d / 2, height: d / 2).offset(y: d / 4)
                    Circle().fill(bg).frame(width: d / 7, height: d / 7).offset(y: -d / 4)
                    Circle().fill(.primary).frame(width: d / 7, height: d / 7).offset(y: d / 4)
                }
                .frame(width: d, height: d)
                .clipShape(Circle())
                .overlay(Circle().stroke(.primary, lineWidth: line))
            }
        case .highlights: halfCircle(leftStriped: true, rightFilled: false)
        case .shadows: halfCircle(leftStriped: false, rightFilled: true)
        case .contrast: sf("circle.lefthalf.filled")
        case .brightness: sf("sun.min.fill")
        case .blackPoint:
            ZStack { Circle().fill(.primary); Circle().fill(Color.dialFill).frame(width: 6, height: 6) }
        case .saturation:
            Circle().fill(LinearGradient(colors: Self.rainbow, startPoint: .leading, endPoint: .trailing))
        case .vibrance:
            Canvas { ctx, size in
                let n = 9, w = size.width / CGFloat(n)
                ctx.clip(to: Path(ellipseIn: CGRect(origin: .zero, size: size)))
                for i in 0..<n {
                    let c = Self.rainbow[i * (Self.rainbow.count - 1) / (n - 1)]
                    ctx.fill(Path(CGRect(x: CGFloat(i) * w + w * 0.25, y: 0, width: w * 0.5, height: size.height)), with: .color(c))
                }
            }
        case .warmth: sf("thermometer.medium")
        case .tint: sf("drop.halffull")
        case .sharpness: sf("righttriangle.fill")
        case .definition: sf("righttriangle")
        case .noiseReduction:
            Canvas { ctx, size in
                let r = CGRect(origin: .zero, size: size)
                ctx.stroke(Path(ellipseIn: r.insetBy(dx: line / 2, dy: line / 2)), with: .color(.primary), lineWidth: line)
                // untere rechte Hälfte gerastert
                var half = Path(); half.move(to: CGPoint(x: size.width, y: 0)); half.addLine(to: CGPoint(x: 0, y: size.height))
                half.addLine(to: CGPoint(x: size.width, y: size.height)); half.closeSubpath()
                ctx.clip(to: Path(ellipseIn: r)); ctx.clip(to: half)
                let c: CGFloat = 2.2
                for yi in 0..<Int(size.height / c) + 1 {
                    for xi in 0..<Int(size.width / c) + 1 where (xi + yi) % 2 == 0 {
                        ctx.fill(Path(CGRect(x: CGFloat(xi) * c, y: CGFloat(yi) * c, width: c, height: c)), with: .color(.primary))
                    }
                }
            }
        case .vignette:
            ZStack {
                Circle().stroke(.primary, lineWidth: line)
                Circle().stroke(.primary, style: StrokeStyle(lineWidth: line, dash: [1.4, 2])).padding(4.5)
            }
        }
    }

    static let rainbow: [Color] = [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .pink]

    private func sf(_ name: String) -> some View {
        Image(systemName: name).resizable().scaledToFit().fontWeight(.medium).foregroundStyle(.primary)
    }

    /// Kreis halb gestreift / halb gefüllt (Glanzlichter, Schatten).
    private func halfCircle(leftStriped: Bool, rightFilled: Bool) -> some View {
        Canvas { ctx, size in
            let r = CGRect(origin: .zero, size: size)
            ctx.stroke(Path(ellipseIn: r.insetBy(dx: line / 2, dy: line / 2)), with: .color(.primary), lineWidth: line)
            ctx.clip(to: Path(ellipseIn: r))
            let leftHalf = CGRect(x: 0, y: 0, width: size.width / 2, height: size.height)
            let rightHalf = CGRect(x: size.width / 2, y: 0, width: size.width / 2, height: size.height)
            if rightFilled { ctx.fill(Path(leftHalf), with: .color(.primary)) }
            let striped = leftStriped ? leftHalf : rightHalf
            var y: CGFloat = 1.5
            while y < size.height {
                ctx.fill(Path(CGRect(x: striped.minX, y: y, width: striped.width, height: 1)), with: .color(.primary))
                y += 2.6
            }
            ctx.fill(Path(CGRect(x: size.width / 2 - line / 2, y: 0, width: line, height: size.height)), with: .color(.primary))
        }
    }
}

/// Steuerfeld der Fotografischen Stile (Apple: PhotoStyleDPad): senkrecht Ton, waagerecht Farbe, Punkteraster.
struct StylePad: View {
    @Binding var tone: Double
    @Binding var color: Double
    var onEditing: (Bool) -> Void = { _ in }
    @State private var active = false

    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(LinearGradient(colors: [Color(white: 0.22), Color(white: 0.1)], startPoint: .top, endPoint: .bottom))
                // Punkteraster 7 × 7
                Canvas { ctx, size in
                    for i in 0..<7 { for j in 0..<7 {
                        let x = size.width * (CGFloat(i) + 0.5) / 7, y = size.height * (CGFloat(j) + 0.5) / 7
                        ctx.fill(Path(ellipseIn: CGRect(x: x - 1.2, y: y - 1.2, width: 2.4, height: 2.4)), with: .color(.white.opacity(0.35)))
                    } }
                }
                Circle().fill(Color.yellow).frame(width: active ? 22 : 16, height: active ? 22 : 16)
                    .shadow(color: .black.opacity(0.4), radius: 3)
                    .position(x: w / 2 + CGFloat(color) * (w / 2 - 12), y: h / 2 - CGFloat(tone) * (h / 2 - 12))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    if !active { active = true; onEditing(true) }
                    // in kleine Schritte zerlegt: sonst meldet der Compiler im neuen SDK "ambiguous use of operator"
                    let nx: CGFloat = max(-1, min(1, (v.location.x - w / 2) / (w / 2 - 12)))
                    let ny: CGFloat = max(-1, min(1, -(v.location.y - h / 2) / (h / 2 - 12)))
                    color = Double(nx * 100).rounded() / 100
                    tone = Double(ny * 100).rounded() / 100
                }
                .onEnded { _ in active = false; onEditing(false) })
            .onTapGesture(count: 2) { withAnimation(.snappy) { tone = 0; color = 0 }; Haptics.rigid() }
            .onChange(of: Int(tone * 10) * 100 + Int(color * 10)) { if active { Haptics.selection() } }
        }
        .accessibilityElement()
        .accessibilityLabel(String(localized: "Steuerfeld Ton und Farbe"))
        .accessibilityValue(String(localized: "Ton \(Int(tone * 100)), Farbe \(Int(color * 100))"))
    }
}

enum PortraitPane { case light, aperture }

/// Portrait's ruler as in Photos: thirds of a stop from ƒ1.4 to ƒ16, full stops darker, a dot over the aperture the photo
/// was taken with. Measured in Apple's pictures of the editor.
struct ApertureDial: View {
    @Binding var value: Double
    var home: Double
    var enabled = true
    var onEditing: (Bool) -> Void = { _ in }
    static let stops: [Double] = [1.4, 1.6, 1.8, 2.0, 2.2, 2.5, 2.8, 3.2, 3.5, 4.0, 4.5, 5.0, 5.6, 6.3, 7.1, 8, 9, 10, 11, 13, 14, 16]
    static let full: Set<Double> = [1.4, 2.0, 2.8, 4.0, 5.6, 8, 11, 16]
    static func stop(_ f: Double) -> Int { stops.indices.min { abs(stops[$0] - f) < abs(stops[$1] - f) } ?? 0 }
    private let spacing: CGFloat = 15
    @State private var start: (x: CGFloat, index: Int)?

    var body: some View {
        let index = Self.stop(value), original = Self.stop(home)
        Canvas { ctx, size in
            let mid = size.width / 2, base = size.height - 14
            for i in Self.stops.indices {
                let x = mid + CGFloat(i - index) * spacing
                guard x > -10 && x < size.width + 10 else { continue }
                if i == original { ctx.fill(Path(ellipseIn: CGRect(x: x - 3, y: base - 26, width: 6, height: 6)), with: .color(Color(white: 0.6))) }
                guard i != index else { continue }
                ctx.fill(Path(CGRect(x: x - 0.75, y: base - 13, width: 1.5, height: 13)), with: .color(.primary.opacity(Self.full.contains(Self.stops[i]) ? 0.85 : 0.4)))
            }
            ctx.fill(Path(CGRect(x: mid - 1, y: base - 26, width: 2, height: 26)), with: .color(enabled ? .yellow : .primary))
        }
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.12),
                                     .init(color: .black, location: 0.88), .init(color: .clear, location: 1)],
                             startPoint: .leading, endPoint: .trailing))
        .opacity(enabled ? 1 : 0.45)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { g in
                if start == nil { start = (g.startLocation.x, index); onEditing(true) }
                guard let s = start else { return }
                let i = max(0, min(Self.stops.count - 1, s.index - Int(((g.location.x - s.x) / spacing).rounded())))
                if i != Self.stop(value) { value = Self.stops[i]; Haptics.selection() }
            }
            .onEnded { _ in start = nil; onEditing(false) })
        .accessibilityElement()
        .accessibilityLabel(String(localized: "Blendenöffnung"))
        .accessibilityValue("ƒ " + FNumber.text(value))
        .accessibilityIdentifier("editor.aperture.dial")
        .accessibilityAdjustableAction { d in value = Self.stops[max(0, min(Self.stops.count - 1, index + (d == .increment ? 1 : -1)))] }
    }
}

/// Portrait's lights as in Photos: small lamps on a wheel over the lower edge of the photo, the chosen one in a yellow cube.
/// Measured in Apple's pictures of the editor: radius 190, 15.5° apart, 226 for the disc behind them.
struct LightWheel: View {
    @Binding var light: PortraitLight
    let active: Bool
    var onEditing: (Bool) -> Void = { _ in }
    /// Which one is at the top; between two of them while a finger turns the wheel
    @State private var turn: Double?
    @State private var from: Double?
    static let height: CGFloat = 150, top: CGFloat = 80
    private static let radius: CGFloat = 190, step = 15.5
    private var chosen: Int { PortraitLight.allCases.firstIndex(of: light) ?? 0 }

    var body: some View {
        let now = turn ?? Double(chosen)
        GeometryReader { g in
            let mid = g.size.width / 2
            Circle().fill(.white.opacity(0.3)).overlay { Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.5) }
                .frame(width: 452, height: 452).position(x: mid, y: Self.top - 36 + 226)
                .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.7), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
            ForEach(Array(PortraitLight.allCases.enumerated()), id: \.element) { i, l in
                let away: Double = Double(i) - now, near: Double = max(0, 1 - abs(away))
                let place = Self.place(away)
                LampBall(light: l, ring: 1 - near).scaleEffect(1 + 0.2 * near)
                    .opacity(max(0, min(1, 4.2 - abs(away))))
                    .position(x: mid + place.x, y: Self.top + place.y)
            }
            Cube().stroke(active ? Color.yellow : .white, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round)).frame(width: 43, height: 47).position(x: mid, y: Self.top)
            Text(light.title).font(.system(size: 15)).kerning(0.3).foregroundStyle(active ? Color.black.opacity(0.8) : .secondary)
                .padding(.horizontal, 8).frame(height: 24)
                .background(active ? AnyShapeStyle(Color.yellow) : AnyShapeStyle(.regularMaterial), in: .rect(cornerRadius: 4))
                .position(x: mid, y: Self.top - 59)
        }
        .frame(height: Self.height)
        .contentShape(Rectangle().inset(by: 4))
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { g in
                guard abs(g.translation.width) > 6 || from != nil else { return }
                if from == nil { from = now; onEditing(true) }
                let wanted: Double = (from ?? 0) - Double(g.translation.width) / 53
                let t: Double = max(-0.3, min(Double(PortraitLight.allCases.count) - 0.7, wanted))
                turn = t; choose(Int(t.rounded()))
            }
            .onEnded { g in
                if from == nil {        // a tap on a lamp
                    let x: Double = max(-0.95, min(0.95, Double((g.location.x - half) / Self.radius)))
                    let further: Double = asin(x) * 180 / Double.pi / Self.step
                    let i = Int((Double(chosen) + further).rounded())
                    withAnimation(.snappy) { turn = nil; choose(i) }
                } else { from = nil; withAnimation(.snappy) { turn = nil }; onEditing(false) }
            })
        .onGeometryChange(for: CGFloat.self) { $0.size.width / 2 } action: { half = $0 }
        .accessibilityElement()
        .accessibilityLabel("Portrait Lighting").accessibilityValue(light.title).accessibilityIdentifier("editor.light")
        .accessibilityAdjustableAction { choose(chosen + ($0 == .increment ? 1 : -1)) }
    }
    @State private var half: CGFloat = 200
    /// Where a lamp lies, so many steps away from the top
    private static func place(_ steps: Double) -> CGPoint {
        let a: Double = steps * step * Double.pi / 180, r = Double(radius)
        return CGPoint(x: r * sin(a), y: r * (1 - cos(a)))
    }
    private func choose(_ i: Int) {
        let l = PortraitLight.allCases[max(0, min(PortraitLight.allCases.count - 1, i))]
        if l != light || !active { Haptics.selection(); light = l }
    }

    /// A cube seen from above one corner
    private struct Cube: Shape {
        func path(in r: CGRect) -> Path {
            let c = CGPoint(x: r.midX, y: r.midY), q = r.height / 4
            let p = [CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.minY + q), CGPoint(x: r.maxX, y: r.maxY - q),
                     CGPoint(x: r.midX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY - q), CGPoint(x: r.minX, y: r.minY + q)]
            var path = Path(); path.addLines(p); path.closeSubpath()
            for i in [1, 3, 5] { path.move(to: c); path.addLine(to: p[i]) }
            return path
        }
    }
}
/// A small ball in the light it stands for
private struct LampBall: View {
    let light: PortraitLight
    let ring: Double
    private var look: (bright: Double, dark: Double, from: UnitPoint) {
        switch light {
        case .natural: (1, 0.8, .init(x: 0.5, y: 0.35)); case .studio: (0.95, 0.5, .init(x: 0.5, y: 0.25)); case .contour: (0.8, 0.12, .init(x: 0.3, y: 0.3))
        case .stage: (0.6, 0.05, .init(x: 0.45, y: 0.2)); case .stageMono: (0.5, 0.1, .init(x: 0.55, y: 0.2)); case .highKeyMono: (1, 0.72, .init(x: 0.5, y: 0.4))
        }
    }
    var body: some View {
        Circle().fill(RadialGradient(colors: [Color(white: look.bright), Color(white: look.dark)], center: look.from, startRadius: 0, endRadius: 11))
            .frame(width: 14, height: 14)
            .overlay {
                Circle().strokeBorder(style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: light == .natural ? [0.1, 3.6] : [])).foregroundStyle(Color(white: 0.5).opacity(0.6 * ring))
                    .frame(width: 24, height: 24)
            }
            .shadow(color: .black.opacity(0.2), radius: 1.5, y: 0.5)
    }
}

enum FNumber {
    /// „4.5“, „16“ – Punkt als Trenner auch auf Deutsch, ab 10 ohne Nachkommastelle (wie Fotos)
    static func text(_ f: Double) -> String { f >= 10 ? String(Int(f.rounded())) : String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), f) }
}
