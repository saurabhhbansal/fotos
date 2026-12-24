/// Captions exist here and, since iOS 27, in Photos. `base` is what both had when they last agreed. No dependencies
/// (scripts/check-people-groups.swift).
enum CaptionMerge: Equatable {
    case same
    /// The caption in Photos is the newer one (nil: removed there)
    case take(String?)
    /// Ours goes to Photos
    case write(String?)

    static func decide(here: String?, inPhotos: String?, base: String?) -> CaptionMerge {
        let here = text(here), there = text(inPhotos), base = text(base)
        if here == there { return .same }
        // changed in Photos since: that wins, unless it was only removed there while something new was written here
        if there != base, there != nil || here == base { return .take(there) }
        return .write(here)
    }
    static func text(_ s: String?) -> String? { s.flatMap { $0.isEmpty ? nil : $0 } }
}
