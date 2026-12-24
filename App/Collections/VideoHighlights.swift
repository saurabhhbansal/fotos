import AVFoundation
#if canImport(MediaIntelligence)
import MediaIntelligence
#endif

/// Where a video gets good (iOS 27): a memory plays that part, not simply the first seconds.
enum VideoHighlights {
    struct Part: Equatable { var start: Double, end: Double, level: Double }

    /// The start of the clip of `length` seconds: the best highlight, begun early enough to fit before the video ends.
    static func start(of parts: [Part], video: Double, clip length: Double) -> Double {
        guard video > length, let best = parts.filter({ $0.end > $0.start }).max(by: { $0.level < $1.level }) else { return 0 }
        // a long highlight is played from its start, a short one lies in the middle of the clip
        let from = best.end - best.start >= length ? best.start : (best.start + best.end - length) / 2
        return min(max(0, from), video - length)
    }

    static func parts(_ file: URL) async -> [Part] {
        #if os(iOS) && canImport(MediaIntelligence) && !targetEnvironment(simulator)
        guard #available(iOS 27, *) else { return [] }
        do {
            let r = try await VideoAnalyzer.shared.analyze(MediaIntelligenceVideoAsset(id: .init(file.absoluteString), kind: .url(file)), for: HighlightAnalysisRequest()).get()
            return r.highlights.map { h in
                let over = r.levels.filter { !$0.timeRange.intersection(h).isEmpty }
                return Part(start: h.start.seconds, end: h.end.seconds, level: Double(over.map(\.level).max() ?? 0))
            }
        } catch { Log.note("highlights: \(error.localizedDescription)"); return [] }
        #else
        return []
        #endif
    }
}
