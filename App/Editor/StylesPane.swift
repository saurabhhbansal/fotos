import SwiftUI

extension PhotoStyle {
    /// Photos' two groups; Standard stands between them
    var group: String {
        let all = Self.allCases, me = all.firstIndex(of: self) ?? 0, standard = all.firstIndex(of: .standard) ?? 0
        return me <= standard ? "UNDERTONE" : "MOOD"
    }
    /// What the tile is tinted with: from the upper right to the lower left
    fileprivate var tint: (Color, Color)? {
        switch self {
        case .coolRose: (Color(red: 0.45, green: 0.72, blue: 0.95), Color(red: 0.62, green: 0.58, blue: 0.70))
        case .neutral: (Color(red: 0.64, green: 0.64, blue: 0.88), Color(red: 0.80, green: 0.70, blue: 0.66))
        case .bright: (Color(red: 0.97, green: 0.72, blue: 0.82), Color(red: 0.82, green: 0.25, blue: 0.55))
        case .roseGold: (Color(red: 0.92, green: 0.72, blue: 0.64), Color(red: 0.66, green: 0.55, blue: 0.50))
        case .gold: (Color(red: 0.97, green: 0.76, blue: 0.20), Color(red: 0.75, green: 0.62, blue: 0.32))
        case .amber: (Color(red: 0.95, green: 0.60, blue: 0.40), Color(red: 0.64, green: 0.46, blue: 0.38))
        case .standard: (Color(red: 0.60, green: 0.76, blue: 0.82), Color(red: 0.50, green: 0.60, blue: 0.63))
        case .vibrant: (Color(red: 0.95, green: 0.22, blue: 0.40), Color(red: 0.12, green: 0.52, blue: 0.45))
        case .natural: (Color(red: 0.65, green: 0.65, blue: 0.85), Color(red: 0.55, green: 0.60, blue: 0.67))
        case .luminous: (Color(red: 0.82, green: 0.52, blue: 0.82), Color(red: 0.42, green: 0.60, blue: 0.77))
        case .dramatic: (Color(red: 0.12, green: 0.78, blue: 0.86), Color(red: 0.58, green: 0.22, blue: 0.20))
        case .quiet: (Color(red: 0.92, green: 0.75, blue: 0.44), Color(red: 0.32, green: 0.60, blue: 0.60))
        case .cozy: (Color(red: 0.96, green: 0.56, blue: 0.26), Color(red: 0.42, green: 0.50, blue: 0.60))
        case .ethereal: (Color(red: 0.48, green: 0.60, blue: 0.95), Color(red: 0.88, green: 0.66, blue: 0.58))
        case .mutedBW, .starkBW: nil
        }
    }
}

/// How far a style was taken: Photos' Tone, Colour and Palette
struct StyleLook: Equatable {
    var tone = 0.0, color = 0.0, palette = 1.0
    init() {}
    init(_ s: EditState) { tone = s.styleTone; color = s.styleColor; palette = s.stylePalette }
}

/// Photos' strip of styles: the one under the dot is the chosen one, undertones on the left of Standard, moods on the right.
/// Measured in the owner's recording (402 pt wide): tiles 52, 3 apart, bars 4 × 35 around Standard.
struct StyleStrip: View {
    let session: EditSession
    let customise: () -> Void
    @State private var current: PhotoStyle?
    @State private var placed = false
    @State private var width: CGFloat = 402
    private static let side: CGFloat = 52

    var body: some View {
        let chosen = session.state.style
        VStack(spacing: 0) {
            Circle().fill(.primary).frame(width: 5, height: 5).padding(.top, 6).padding(.bottom, 6)
            ScrollView(.horizontal) {
                HStack(spacing: 3) {
                    ForEach(PhotoStyle.allCases, id: \.self) { st in       // the id has to be of `current`'s type
                        Button { withAnimation(.snappy) { current = st } } label: { tile(st) }
                            .buttonStyle(.plain)
                            .accessibilityLabel(st.title).accessibilityAddTraits(st == chosen ? .isSelected : [])
                            .accessibilityIdentifier("editor.style.\(st.rawValue)")
                    }
                }
                .scrollTargetLayout()
                .frame(height: Self.side)
            }
            .contentMargins(.horizontal, max(0, (width - Self.side) / 2), for: .scrollContent)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            // Standard is wider than the others: by the middle, not by the edge
            .scrollTargetBehavior(.viewAligned(limitBehavior: .automatic, anchor: .center))
            .scrollPosition(id: $current, anchor: .center)
            .scrollIndicators(.hidden)
            .onScrollPhaseChange { _, p in if placed { session.interacting = p != .idle } }     // one undo step per swipe
            .frame(height: Self.side)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0.05), .init(color: .black, location: 0.12),
                                         .init(color: .black, location: 0.88), .init(color: .clear, location: 0.95)], startPoint: .leading, endPoint: .trailing))
            Button { Haptics.light(); customise() } label: {
                Text("CUSTOMIZE").font(.system(size: 13, weight: .medium)).kerning(0.2).foregroundStyle(.primary)
                    .padding(.horizontal, 12).frame(height: 26).background(Color(.systemGray4), in: .capsule)
                    .frame(height: 44).contentShape(.rect)
            }
            .buttonStyle(.plain).padding(.top, 8.5)
            .accessibilityLabel("Customize").accessibilityIdentifier("editor.style.customize")
        }
        .frame(height: EditorView.pane, alignment: .top)
        .onChange(of: current) { _, st in
            guard placed, let st, st != session.state.style else { return }
            Haptics.selection()
            session.choose(st)
        }
        .onChange(of: chosen) { _, st in if current != st { withAnimation(.snappy) { current = st } } }      // undo
        .onAppear { let start = chosen; Task { @MainActor in current = start; try? await Task.sleep(for: .milliseconds(150)); placed = true } }
        .onDisappear { if placed { session.interacting = false } }
        .task { await session.renderStyleThumb() }
    }

    private func tile(_ st: PhotoStyle) -> some View {
        HStack(spacing: 14.5) {
            if st == .standard { bar }
            Color.appFill2
                .overlay { if let image = session.styleThumb { Image(uiImage: image).resizable().scaledToFill() } }
                .overlay {
                    if let t = st.tint { LinearGradient(colors: [t.0, t.1], startPoint: .topTrailing, endPoint: .bottomLeading).blendMode(.color) }
                }
                .compositingGroup()
                .frame(width: Self.side, height: Self.side).clipShape(.rect(cornerRadius: 6))
            if st == .standard { bar }
        }
        .padding(.horizontal, st == .standard ? 11.5 : 0)
        .contentShape(.rect)
    }
    private var bar: some View { Capsule().fill(.primary.opacity(0.16)).frame(width: 4, height: 35).accessibilityHidden(true) }
}

/// Photos' "Customise": Tone up and down, Colour left and right on a field of dots, below it the Palette, which turns into a
/// ruler with a big number while it is dragged. Everything else is gone meanwhile; a tap on the photo goes back.
struct StyleCustomPane: View {
    @Bindable var session: EditSession
    @State private var palette = false
    @State private var rest: Task<Void, Never>?
    @State private var field = false

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                StylePad(tone: $session.state.styleTone, color: $session.state.styleColor) { on in field = on; session.interacting = on }
                    .frame(width: StylePad.side, height: StylePad.side).opacity(palette ? 0 : 1)
                Text("\(percent)").font(.system(size: 36)).monospacedDigit().contentTransition(.numericText(value: Double(percent)))
                    .animation(.snappy(duration: 0.15), value: percent)
                    .opacity(palette ? 1 : 0).accessibilityHidden(true)
            }
            .padding(.top, 11.5)
            ZStack {
                // the ruler takes the touch from the start and only shows itself then
                TickDial(value: $session.state.stylePalette, scale: DialScale(range: 0...1, spacing: 7, step: 0.025), home: 1, lit: true,
                         label: "Palette") { on in turn(on) }
                    .frame(height: 44).opacity(palette ? 1 : 0.02)
                HStack(spacing: 0) {
                    button("minus", "Less Palette", -1)
                    bars.frame(width: 58).allowsHitTesting(false)
                    button("plus", "More Palette", 1)
                }
                .opacity(palette || field ? 0 : 1)
            }
            .frame(height: 44)
            .animation(.easeInOut(duration: 0.2), value: field)
        }
        .frame(maxWidth: .infinity)
        .frame(height: EditorView.pane, alignment: .top)       // it reaches over the place of the tabs, which are gone
        .onDisappear { rest?.cancel(); session.interacting = false }
    }
    private var percent: Int { Int((session.state.stylePalette * 100).rounded()) }

    private func turn(_ on: Bool) {
        rest?.cancel()
        if on {
            session.interacting = true
            withAnimation(.easeInOut(duration: 0.2)) { palette = true }
        } else {
            session.interacting = false
            rest = Linger.after(0.4) { withAnimation(.easeInOut(duration: 0.25)) { palette = false } }
        }
    }
    private var bars: some View {
        let on = Int((session.state.stylePalette * 9).rounded())
        return HStack(alignment: .bottom, spacing: 5.1) {
            ForEach(0..<9, id: \.self) { i in
                Capsule().fill(i < on ? Color.yellow : Color(red: 0.55, green: 0.68, blue: 0.74)).frame(width: 1.9, height: i < on ? 9.6 : 4.8)
            }
        }
        .frame(height: 10, alignment: .bottom)
        .animation(.snappy(duration: 0.2), value: on)
    }
    private func button(_ icon: String, _ name: String, _ way: Double) -> some View {
        Button {
            Haptics.selection()
            session.state.stylePalette = max(0, min(1, ((session.state.stylePalette + way * 0.1) * 100).rounded() / 100))
        } label: {
            Image(systemName: icon).font(.system(size: 11, weight: .medium)).frame(width: 40, height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain).accessibilityLabel(name)
    }
}

/// "TONE 35  COLOUR −10  PALETTE 75" and back to how the style is by itself
struct StyleValues: View {
    let session: EditSession
    var body: some View {
        let s = session.state, own = StyleLook(s) != StyleLook() || s.styleTexture != 0 || s.styleGrain != 0
        HStack(spacing: 18) {
            value("TONE", s.styleTone); value("COLOR", s.styleColor); value("PALETTE", s.stylePalette)
            Button {
                Haptics.light()
                withAnimation(.snappy) { session.resetStyle() }
            } label: { Image(systemName: "arrow.counterclockwise").font(.system(size: 13, weight: .medium)).frame(width: 30, height: 44).contentShape(.rect) }
                .buttonStyle(.plain).disabled(!own).opacity(own ? 1 : 0.3)
                .accessibilityLabel("Reset").accessibilityIdentifier("editor.style.reset")
        }
        .padding(.leading, 22).padding(.trailing, 6).frame(height: 28)
        .glassEffect(.regular, in: .capsule)
    }
    private func value(_ name: String, _ v: Double) -> some View {
        let n = Int((v * 100).rounded())
        return HStack(spacing: 5) {
            Text(name).font(.system(size: 12)).foregroundStyle(.secondary)
            Text("\(n)").font(.system(size: 12, weight: .bold)).monospacedDigit().contentTransition(.numericText(value: Double(n)))
                .frame(minWidth: 20, alignment: .leading)
        }
        .fixedSize()
        .animation(.snappy(duration: 0.15), value: n)
        .accessibilityElement(children: .ignore).accessibilityLabel(name.capitalized).accessibilityValue("\(n)")
        .accessibilityIdentifier("editor.style.\(name.lowercased())")
    }
}

/// 11 × 11 dots. The row and the column of the knob are lit; under a finger the knob grows and the dots around it swell.
struct StylePad: View {
    @Binding var tone: Double
    @Binding var color: Double
    var onEditing: (Bool) -> Void = { _ in }
    @GestureState private var touched = false
    @State private var active = false
    @State private var rest: Task<Void, Never>?
    static let side: CGFloat = 124
    /// Between two dots
    private static let gap: CGFloat = 9.75
    private var place: CGPoint { CGPoint(x: Self.side / 2 + CGFloat(color) * 5 * Self.gap, y: Self.side / 2 - CGFloat(tone) * 5 * Self.gap) }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 19, style: .continuous).fill(Color(white: 0.1))
                .overlay {
                    LinearGradient(colors: [Color(white: 0.48), Color(red: 0.27, green: 0.45, blue: 0.56)], startPoint: .leading, endPoint: .trailing)
                        .mask(LinearGradient(colors: [.black, .black.opacity(0.08)], startPoint: .top, endPoint: .bottom))
                }
                .clipShape(.rect(cornerRadius: 19, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 19, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.75) }
            Dots(x: place.x, y: place.y, swell: active ? 1 : 0)
            // how the style is by itself
            if tone != 0 || color != 0 { Circle().fill(.white.opacity(0.75)).frame(width: 6, height: 6) }
            Circle().fill(.white).frame(width: active ? 31 : 11.5, height: active ? 31 : 11.5)
                .shadow(color: .white.opacity(active ? 0.55 : 0), radius: 14)
                .position(place)
        }
        .frame(width: Self.side, height: Self.side)
        .contentShape(Rectangle().inset(by: -8))
        .gesture(DragGesture(minimumDistance: 0)
            .updating($touched) { _, on, _ in on = true }
            .onChanged { v in
                if !active { rest?.cancel(); withAnimation(.snappy(duration: 0.2)) { active = true }; onEditing(true) }
                set(v.location)
            }
            .onEnded { _ in release() })
        .onChange(of: touched) { _, on in if !on { release() } }
        .onDisappear { rest?.cancel(); if active { active = false; onEditing(false) } }
        .onChange(of: Int((tone * 5).rounded()) * 100 + Int((color * 5).rounded())) { if active { Haptics.selection() } }
        .accessibilityElement()
        .accessibilityLabel(String(localized: "Steuerfeld Ton und Farbe")).accessibilityIdentifier("editor.style.pad")
        .accessibilityValue(String(localized: "Ton \(Int((tone * 100).rounded())), Farbe \(Int((color * 100).rounded()))"))
        .accessibilityAdjustableAction { tone = max(-1, min(1, tone + ($0 == .increment ? 0.1 : -0.1))) }
    }
    private func release() {
        guard active else { return }
        rest?.cancel()
        rest = Linger.after(0) { withAnimation(.snappy(duration: 0.25)) { active = false }; onEditing(false) }
    }
    private func set(_ p: CGPoint) {
        let x: CGFloat = max(-1, min(1, (p.x - Self.side / 2) / (5 * Self.gap)))
        let y: CGFloat = max(-1, min(1, (Self.side / 2 - p.y) / (5 * Self.gap)))
        color = Double(x * 100).rounded() / 100
        tone = Double(y * 100).rounded() / 100
    }

    private struct Dots: View, Animatable {
        var x: CGFloat, y: CGFloat, swell: CGFloat
        var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
            get { AnimatablePair(x, AnimatablePair(y, swell)) }
            set { x = newValue.first; y = newValue.second.first; swell = newValue.second.second }
        }
        var body: some View {
            Canvas { ctx, size in
                let mid = size.width / 2, gap = StylePad.gap
                for i in -5...5 {
                    for j in -5...5 {
                        let px: CGFloat = mid + CGFloat(i) * gap, py: CGFloat = mid + CGFloat(j) * gap
                        let far: CGFloat = hypot(px - x, py - y)
                        let near: CGFloat = max(0, 1 - far / 32) * swell
                        let cross: CGFloat = (abs(px - x) < gap / 2 || abs(py - y) < gap / 2) ? 1 - swell : 0
                        let r: CGFloat = 1.35 + 3.2 * near
                        // towards the bottom the dots fade like the field
                        let quiet: CGFloat = 0.32 - 0.026 * CGFloat(j + 5)
                        let light: CGFloat = max(quiet + 0.3 * near, 0.9 * cross)
                        ctx.fill(Path(ellipseIn: CGRect(x: px - r, y: py - r, width: 2 * r, height: 2 * r)), with: .color(.white.opacity(Double(light))))
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }
}
