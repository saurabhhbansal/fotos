import Foundation

// When a photo counts as backed up and its original may leave the phone, with several clouds (docs/devices-format.md, section 10).
// Foundation only – tested by scripts/check-clouds.swift.

enum CopyRules {
    enum State: Equatable, Sendable {
        case ready
        /// Full, signed out or out of reach since then
        case failing(since: Double)
        /// This phone has never signed in to it
        case neverSignedIn
        /// A drive set up on this phone
        case drive(plugged: Bool)
    }
    struct Copy: Equatable, Sendable {
        let state: State
        /// The cloud has proven to hold the photo
        let proven: Bool
    }
    enum Backed: Equatable, Sendable { case none, some, all }

    static let pauseDays = 3.0

    static func backed(_ copies: [Copy]) -> Backed {
        let n = copies.count(where: \.proven)
        return n == 0 ? .none : n == copies.count ? .all : .some
    }
    static func paused(_ state: State, now: Double) -> Bool {
        if case .failing(let since) = state { return now - since >= pauseDays * 86_400 }
        return false
    }
    /// Every cloud has it, but one that has been failing for days is not waited for. One that can be asked now must have it.
    static func mayFree(_ copies: [Copy], now: Double) -> Bool {
        var here = false
        for c in copies {
            switch c.state {
            case .neverSignedIn: return false
            case .drive(let plugged): if !plugged || !c.proven { return false }; here = true
            case .ready: if !c.proven { return false }; here = true
            case .failing: if !c.proven && !paused(c.state, now: now) { return false }
            }
        }
        return here
    }
    /// Photos that would be gone with this cloud: offered to be copied elsewhere before it is removed or stops being the main one.
    static func only(on cloud: String, _ holders: [String: Set<String>]) -> [String] {
        holders.compactMap { $0.value == [cloud] ? $0.key : nil }.sorted()
    }
}
