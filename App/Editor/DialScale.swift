import Foundation

/// The ruler under the photo: one mark is 5 of 100, the value sits under the fixed line in the middle.
struct DialScale: Equatable {
    var range: ClosedRange<Double> = -1...1
    /// Points per mark
    var spacing: Double = 9
    /// Value per mark
    var step: Double = 0.05
    /// Smallest change of the value
    var unit: Double = 0.01

    var length: Double { (range.upperBound - range.lowerBound) / step * spacing }
    var marks: ClosedRange<Int> { Int((range.lowerBound / step).rounded())...Int((range.upperBound / step).rounded()) }

    /// Scrolled distance from the lower end for a value
    func offset(_ v: Double) -> Double { (clamp(v) - range.lowerBound) / step * spacing }
    func clamp(_ v: Double) -> Double { min(range.upperBound, max(range.lowerBound, v)) }
    /// Value at a scrolled distance: whole units, and 0 holds on for a moment.
    func value(_ offset: Double) -> Double {
        let v = clamp(range.lowerBound + offset / spacing * step)
        if abs(v) < step * 0.3 { return 0 }
        let r = (v / unit).rounded() * unit
        return (r * 10_000).rounded() / 10_000
    }
    /// Where a flick should come to rest
    func rest(_ offset: Double) -> Double { self.offset(value(offset)) }

    enum Tick { case none, mark, stop }
    /// What the finger should feel between two values: a tick per mark, a firm stop at 0 and at both ends.
    func tick(from a: Double, to b: Double) -> Tick {
        guard a != b else { return .none }
        if b == 0 || (a < 0 && b > 0) || (a > 0 && b < 0) || b == range.lowerBound || b == range.upperBound { return .stop }
        return (a / step + 1e-6).rounded(.down) != (b / step + 1e-6).rounded(.down) ? .mark : .none
    }
}

/// Undo and redo: one step per finished gesture, never one per moved point.
struct EditHistory<State: Equatable> {
    private(set) var undoSteps: [State] = []
    private(set) var redoSteps: [State] = []
    private(set) var committed: State
    init(_ s: State) { committed = s }

    var canUndo: Bool { !undoSteps.isEmpty }
    var canRedo: Bool { !redoSteps.isEmpty }

    /// A gesture or a tap is done; the same state again changes nothing (undo itself ends up here).
    mutating func commit(_ s: State) {
        guard s != committed else { return }
        undoSteps.append(committed); redoSteps = []; committed = s
    }
    mutating func undo(from current: State) -> State? {
        commit(current)
        guard let s = undoSteps.popLast() else { return nil }
        redoSteps.append(committed); committed = s
        return s
    }
    mutating func redo() -> State? {
        guard let s = redoSteps.popLast() else { return nil }
        undoSteps.append(committed); committed = s
        return s
    }
}

/// What Auto suggests, from the brightness (sorted, 0…1) and mean saturation of a tiny copy of the photo.
enum AutoTone {
    static func values(_ lum: [Double], saturation: Double) -> [Adjust: Double] {
        guard !lum.isEmpty else { return [:] }
        func pct(_ p: Double) -> Double { lum[min(lum.count - 1, Int(Double(lum.count) * p))] }
        func clamp(_ x: Double, _ a: Double, _ b: Double) -> Double { (min(b, max(a, x)) * 100).rounded() / 100 }
        let mean = lum.reduce(0, +) / Double(lum.count)
        let lo = pct(0.02), lo10 = pct(0.10), hi = pct(0.98), spread = hi - lo
        var out: [Adjust: Double] = [:]
        // Towards a middle brightness, in stops (slider = EV / 1.2). Dark photos are lifted; bright ones (snow, paper,
        // a white wall) are meant to be bright and only pulled back a little, never made grey.
        out[.exposure] = clamp(log2(pow(0.46 / max(mean, 0.02), 2.2)) / 1.2 * 0.5, mean > 0.6 ? -0.08 : -0.15, 0.5)
        out[.brilliance] = spread > 0.75 ? 0.25 : 0.12
        out[.highlights] = hi > 0.94 && mean < 0.7 ? clamp(-(hi - 0.9) * 4, -0.4, 0) : 0
        out[.shadows] = clamp((0.14 - lo10) * 2.5, 0, 0.4)
        out[.contrast] = spread < 0.6 ? clamp((0.6 - spread) * 0.6, 0, 0.25) : 0
        out[.blackPoint] = lo > 0.06 && lo < 0.5 ? clamp(lo * 1.5, 0, 0.3) : 0
        out[.vibrance] = saturation < 0.3 ? 0.2 : 0.1
        return out.filter { $0.value != 0 }
    }
}
