import Foundation

/// What was said, cut into captions of at most two short lines (Foundation only, see scripts/check-viewer.swift).
struct CaptionLine: Equatable {
    let start: Double, end: Double, text: String

    /// A pause, the end of a sentence or too much text starts a new one.
    static func split(_ words: [(text: String, start: Double, end: Double)]) -> [CaptionLine] {
        var out: [CaptionLine] = [], text = "", start = 0.0, end = 0.0
        func close() {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { out.append(CaptionLine(start: start, end: max(end + 0.4, start + 1), text: t)) }
            text = ""
        }
        for w in words where !w.text.isEmpty {
            if !text.isEmpty, w.start - end > 1.2 || text.count + w.text.count > 70 { close() }
            if text.isEmpty { start = w.start }
            text += w.text; end = w.end
            if text.count > 25, let c = text.trimmingCharacters(in: .whitespacesAndNewlines).last, ".?!。？！।".contains(c) { close() }
        }
        close()
        return out
    }

    /// The caption at a second of the video; the newest one if two overlap.
    static func at(_ t: Double, in lines: [CaptionLine]) -> String? {
        lines.last { $0.start <= t }.flatMap { t < $0.end ? $0.text : nil }
    }
}
