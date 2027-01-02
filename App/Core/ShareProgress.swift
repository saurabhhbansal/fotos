import Observation

/// Progress of a share being prepared
@MainActor @Observable
final class ShareProgress {
    let total: Int
    /// Left out because their data can't be changed
    @ObservationIgnored var raw = 0
    @ObservationIgnored var title = "Preparing…"
    private(set) var done = 0
    private var partial: [Int: Double] = [:]
    @ObservationIgnored private var completed = Set<Int>()
    var value: Double? {
        guard done > 0 || !partial.isEmpty else { return nil }
        return Double(done) + partial.values.reduce(0, +)
    }

    func received(_ fraction: Double, for index: Int) {
        guard !cancelling, !completed.contains(index), fraction.isFinite else { return }
        // Coalesce byte callbacks. The final step includes validation and any conversion.
        let next = min(0.99, fraction)
        if next - (partial[index] ?? 0) >= 0.01 { partial[index] = next }
    }

    func finished(_ index: Int) {
        partial[index] = nil
        completed.insert(index)
        done = completed.count
    }

    var cancelling = false
    @ObservationIgnored var cancel: () -> Void = {}
    init(total: Int) { self.total = total }
}
