import Foundation

/// Several phones, one server (docs/mcp-format.md, section 8b). Foundation only: runs in scripts/check-mcp.swift.

/// The code a connected phone shows and another one takes: the keys of the server and the folder it reads.
struct AgentJoinCode: Codable, Sendable, Equatable {
    /// The MCP address, "https://…/mcp"
    var url: String
    var access: String
    var manage: String
    var folder: Int64
    /// The Cloudflare account, if the app made the server: with it the other phone can update or remove it too
    var account: String?

    static let prefix = "fotos-join-1:"

    var text: String {
        let json = (try? AgentCoding.encode(self)) ?? Data()
        return Self.prefix + json.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// The server's address without "/mcp": what the app calls
    var base: URL? {
        guard let c = URLComponents(string: url), c.scheme == "https", let host = c.host, host.contains("."),
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil, c.path == "/mcp" else { return nil }
        var base = c
        base.path = ""
        return base.url
    }

    /// nil: not a code, or not a whole one. Messengers wrap long lines, so white space does not count.
    static func read(_ s: String) -> AgentJoinCode? {
        let t = String(s.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.map(Character.init))
        guard t.hasPrefix(prefix), t.utf8.count <= 4_096 else { return nil }
        var b = String(t.dropFirst(prefix.count)).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b += String(repeating: "=", count: (4 - b.count % 4) % 4)
        guard let d = Data(base64Encoded: b), let c = try? JSONDecoder().decode(AgentJoinCode.self, from: d), c.base != nil,
              key(c.access, "hrk_"), key(c.manage, "hrm_"), c.folder > 0, c.account.map(Cloudflare.isAccount) != false else { return nil }
        return c
    }

    /// Goes into a header: nothing that could not be a key of the server
    private static func key(_ s: String, _ prefix: String) -> Bool {
        s.hasPrefix(prefix) && (20...128).contains(s.utf8.count)
            && s.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-") }
    }
}

/// "agent-writer-v1.json" in the agent folder: the one phone that writes the list and applies changes.
struct AgentWriter: Codable, Sendable, Equatable {
    var format = "homeroll-agent-writer"
    var version = AgentFormat.version
    /// Device ID (docs/devices-format.md). nil: no phone writes
    var writer: String?
    var name: String?
    var platform: String?
    /// Unix seconds: when the writer took over. nil: it always was this one
    var since: Int64?
    /// A second phone has joined
    var shared: Bool?

    static let prefix = "agent-writer-v1"

    /// What the folder says
    enum Content: Equatable, Sendable {
        /// No file: a connection from before there was one
        case missing
        case file(AgentWriter)
        /// Written by a newer version of the app
        case newer
        case unreadable
    }

    /// What that means for this phone
    enum Turn: Equatable, Sendable {
        case mine
        /// Nobody is named yet: this phone may name itself once the server has taken its key
        case claim
        /// Another phone writes (`name`), or none does
        case another(name: String?)
        case outdated
    }

    static func content(_ data: Data) -> Content {
        struct Head: Decodable { let format: String; let version: Int }
        guard data.count <= 10_000, let head = try? JSONDecoder().decode(Head.self, from: data), head.format == "homeroll-agent-writer" else { return .unreadable }
        guard head.version <= AgentFormat.version else { return .newer }
        guard var w = try? JSONDecoder().decode(AgentWriter.self, from: data) else { return .unreadable }
        w.name = w.name.map { AgentText.line($0, 60) }
        return .file(w)
    }

    static func turn(_ content: Content, device: String) -> Turn {
        switch content {
        case .missing: .claim
        case .newer: .outdated
        case .unreadable: .another(name: nil)
        case .file(let w): w.writer == device ? .mine : .another(name: w.writer == nil ? nil : w.name)
        }
    }

    /// A change made looking at the list of the phone that wrote before: it names that phone's library.
    func outdates(_ change: AgentChange) -> Bool {
        guard let since, change.base > 0 else { return false }
        return change.base < since
    }
}
