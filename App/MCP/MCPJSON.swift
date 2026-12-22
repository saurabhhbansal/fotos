import Foundation

/// Any JSON value: requests of an AI client and the answers to them.
enum JSON: Codable, Equatable, Sendable {
    case null, bool(Bool), int(Int64), double(Double), string(String), array([JSON]), object([String: JSON])

    init(from d: Decoder) throws {
        let c = try d.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([String: JSON].self) { self = .object(v) }
        else { self = .array(try c.decode([JSON].self)) }
    }

    func encode(to e: Encoder) throws {
        var c = e.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    subscript(_ key: String) -> JSON? { if case .object(let o) = self { return o[key] }; return nil }
    var string: String? { if case .string(let s) = self { return s }; return nil }
    var int: Int? { if case .int(let i) = self { return Int(exactly: i) }; return nil }
    var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    var array: [JSON]? { if case .array(let a) = self { return a }; return nil }
    var object: [String: JSON]? { if case .object(let o) = self { return o }; return nil }
    var number: Double? {
        switch self { case .int(let i): return Double(i); case .double(let d): return d; default: return nil }
    }
    var strings: [String]? { array?.compactMap(\.string) }

    var text: String { (try? AgentCoding.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? "null" }

    /// An object without the keys that have no value.
    static func make(_ pairs: KeyValuePairs<String, JSON?>) -> JSON {
        var o: [String: JSON] = [:]
        for (k, v) in pairs { if let v { o[k] = v } }
        return .object(o)
    }
    static func ids(_ l: [String]) -> JSON { .array(l.map { .string($0) }) }
}

extension JSON {
    static func n(_ v: Int?) -> JSON? { v.map { .int(Int64($0)) } }
    static func n(_ v: Int64?) -> JSON? { v.map { .int($0) } }
    static func n(_ v: Double?) -> JSON? { v.map { .double($0) } }
    static func s(_ v: String?) -> JSON? { v.map { .string($0) } }
    static func b(_ v: Bool?) -> JSON? { v.map { .bool($0) } }
    /// Only when true: flags that are left out otherwise
    static func flag(_ v: Bool?) -> JSON? { v == true ? .bool(true) : nil }
}

/// The part of JSON Schema the tools use (docs/mcp-format.md, section 3).
enum MCPSchema {
    /// What is wrong with the value, or nil.
    static func problem(_ v: JSON, _ s: JSON, at: String = "arguments", depth: Int = 0) -> String? {
        guard depth < 12 else { return "\(at) is nested too deeply." }
        if let type = s["type"]?.string {
            let ok: Bool
            switch (type, v) {
            case ("object", .object), ("array", .array), ("string", .string), ("boolean", .bool), ("integer", .int), ("number", .int), ("number", .double): ok = true
            default: ok = false
            }
            guard ok else { return "\(at) must be \(type)." }
        }
        if let allowed = s["enum"]?.array, !allowed.contains(v) {
            return "\(at) must be one of: \(allowed.compactMap(\.string).joined(separator: ", "))."
        }
        switch v {
        case .string(let t):
            let n = t.unicodeScalars.count
            if let min = s["minLength"]?.int, n < min || t.allSatisfy(\.isWhitespace) { return "\(at) is empty." }
            if let max = s["maxLength"]?.int, n > max { return "\(at) is too long (at most \(max) characters)." }
            // \A…\z: "$" alone would let a trailing line break through
            if let p = s["pattern"]?.string, t.range(of: "\\A(?:\(p))\\z", options: .regularExpression) == nil { return "\(at) has the wrong form." }
        case .int, .double:
            let n = v.number ?? 0
            if let min = s["minimum"]?.number, n < min { return "\(at) must be at least \(s["minimum"]!.text)." }
            if let max = s["maximum"]?.number, n > max { return "\(at) must be at most \(s["maximum"]!.text)." }
        case .array(let l):
            if let min = s["minItems"]?.int, l.count < min { return "\(at) is empty." }
            if let max = s["maxItems"]?.int, l.count > max { return "\(at) has too many entries (at most \(max)); split the call." }
            if let item = s["items"] {
                for (i, x) in l.enumerated() { if let p = problem(x, item, at: "\(at)[\(i)]", depth: depth + 1) { return p } }
            }
        case .object(let o):
            for k in s["required"]?.strings ?? [] where o[k] == nil { return "\(at).\(k) is missing." }
            for (k, x) in o.sorted(by: { $0.key < $1.key }) {
                guard let sub = s["properties"]?[k] else {
                    if s["additionalProperties"] == .bool(false) { return "\(at).\(AgentText.line(k, 40)) is not a known parameter." }
                    continue
                }
                if let p = problem(x, sub, at: "\(at).\(k)", depth: depth + 1) { return p }
            }
        default: break
        }
        return nil
    }
}

/// Resources/agent-tools.json, shared with the Worker.
struct AgentToolSet: Sendable {
    /// `needs`: only there while the owner shares this ("originals")
    struct Tool: Sendable { let name: String; let schema: JSON; let readOnly: Bool; let needs: String?; let json: JSON }
    let instructions: String
    let tools: [Tool]

    init?(_ data: Data) {
        guard let j = try? JSONDecoder().decode(JSON.self, from: data), let list = j["tools"]?.array else { return nil }
        instructions = (j["instructions"]?.strings ?? []).joined(separator: "\n")
        tools = list.compactMap { t in
            guard let n = t["name"]?.string, let s = t["inputSchema"] else { return nil }
            return Tool(name: n, schema: s, readOnly: t["annotations"]?["readOnlyHint"]?.bool == true, needs: j["needs"]?[n]?.string, json: t)
        }
        guard !tools.isEmpty, tools.count == list.count else { return nil }
    }
}
