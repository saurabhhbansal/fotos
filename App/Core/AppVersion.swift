import Foundation

/// A version of the app as its releases are named: "v1.0", "v1.1.2", "v1.2-beta.3". A beta comes before its final version.
/// Foundation only – scripts/check-version.swift tests it.
struct AppVersion: Comparable, Hashable {
    let parts: [Int]
    /// nil: the finished version
    let beta: Int?

    init?(_ text: String) {
        var t = Substring(text.trimmingCharacters(in: .whitespaces))
        if t.hasPrefix("v") { t = t.dropFirst() }
        let halves = t.split(separator: "-", omittingEmptySubsequences: false)
        let numbers = halves[0].split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard halves.count <= 2, (1...3).contains(numbers.count), !numbers.contains(where: { $0 == nil || $0! < 0 }) else { return nil }
        if halves.count == 2 {
            let b = halves[1].split(separator: ".", omittingEmptySubsequences: false)
            guard b.count == 2, b[0] == "beta", let n = Int(b[1]), n > 0 else { return nil }
            beta = n
        } else { beta = nil }
        parts = numbers.map { $0! } + Array(repeating: 0, count: 3 - numbers.count)
    }

    /// "1.0", "1.1.2", "1.2 beta 3"
    var name: String {
        let n = parts[2] == 0 ? "\(parts[0]).\(parts[1])" : parts.map(String.init).joined(separator: ".")
        return beta.map { "\(n) beta \($0)" } ?? n
    }

    /// As in a release's name, without the v: "1.0", "1.1.2", "1.2-beta.3"
    var tag: String { name.replacingOccurrences(of: " beta ", with: "-beta.") }

    static func < (a: AppVersion, b: AppVersion) -> Bool {
        if a.parts != b.parts { return a.parts.lexicographicallyPrecedes(b.parts) }
        return (a.beta ?? .max) < (b.beta ?? .max)
    }
}

/// What GitHub says about a release, only what the update notice needs
struct AppRelease: Decodable {
    struct File: Decodable {
        let name: String
        var size: Int? = nil
        /// "sha256:…", made by GitHub when the file was attached
        var digest: String? = nil
        var browser_download_url: String? = nil
    }
    let tag_name: String
    let prerelease: Bool
    let draft: Bool
    let published_at: Date?
    let assets: [File]

    /// Before 1.0 the numbers went up to 2.1.0 beta 8 (25 Dec 2026): those releases are older, whatever their number says.
    static let first = Date(timeIntervalSince1970: 1_798_200_000)

    static func decode(_ data: Data) -> [AppRelease] {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        return (try? d.decode([AppRelease].self, from: data)) ?? []
    }

    /// The newest version there is to install. Without `betas` only finished ones; never one whose app file is still missing.
    static func newest(_ all: [AppRelease], betas: Bool) -> AppVersion? { best(all, betas: betas)?.version }

    private static func best(_ all: [AppRelease], betas: Bool) -> (version: AppVersion, release: AppRelease)? {
        all.filter { r in
            guard !r.draft, let at = r.published_at, at > first, r.assets.contains(where: { $0.name.hasSuffix(".ipa") }) else { return false }
            return betas || !r.prerelease
        }
        .compactMap { r in AppVersion(r.tag_name).map { (version: $0, release: r) } }
        .filter { betas || $0.version.beta == nil }
        .max { $0.version < $1.version }
    }

    /// The app file of the newest version, if the app may fetch it itself: from the project's own releases, and with a checksum to compare it with
    static func file(_ all: [AppRelease], betas: Bool, from place: String) -> UpdateFile? {
        guard let (version, r) = best(all, betas: betas), let f = r.assets.first(where: { $0.name == "Fotos.ipa" }), let size = f.size, size > 0,
              let digest = f.digest?.lowercased(), digest.hasPrefix("sha256:"), let address = f.browser_download_url,
              address == "\(place)/releases/download/\(r.tag_name)/Fotos.ipa" else { return nil }
        let sum = String(digest.dropFirst(7))
        guard sum.count == 64, sum.allSatisfy(\.isHexDigit) else { return nil }
        return UpdateFile(version: version.tag, address: address, size: size, sha256: sum)
    }
}

/// A new version as it lies on GitHub, kept until it is installed
struct UpdateFile: Codable, Equatable, Sendable {
    /// "1.4", "1.4-beta.2": what the file says about itself as well
    let version: String
    let address: String
    let size: Int
    let sha256: String
}
