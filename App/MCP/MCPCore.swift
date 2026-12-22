import Foundation

/// What the in-app server speaks, without the network: HTTP parsing, access checks, and MCP 2026-07-28 plus the older
/// clients that start with "initialize" (docs/mcp-format.md, section 2). Foundation only.
struct HTTPRequest: Sendable, Equatable {
    var method = ""
    var path = ""
    /// Names in lower case
    var headers: [String: String] = [:]
    var body = Data()

    static let maxHead = 16_384
    static let maxBody = 1_000_000

    enum Parsed: Equatable { case more, request(HTTPRequest), refuse(Int) }

    /// Reads one request from the bytes so far. `.refuse`: answer with this status and close.
    static func parse(_ d: Data) -> Parsed {
        guard let end = d.range(of: Data("\r\n\r\n".utf8)) else { return d.count > maxHead ? .refuse(431) : .more }
        guard end.lowerBound - d.startIndex <= maxHead else { return .refuse(431) }
        guard let head = String(data: d[d.startIndex..<end.lowerBound], encoding: .utf8) else { return .refuse(400) }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard first.count == 3, first[2].hasPrefix("HTTP/1."), !first[0].isEmpty, first[1].hasPrefix("/") else { return .refuse(400) }
        var r = HTTPRequest(method: String(first[0]), path: String(first[1]))
        for l in lines {
            guard let c = l.firstIndex(of: ":"), c > l.startIndex, !l.contains("\n"), !l.contains("\r") else { return .refuse(400) }
            let name = l[..<c].lowercased()
            // no space before the colon, no folded lines; a header that decides something may come only once
            guard name.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else { return .refuse(400) }
            let value = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
            guard r.headers[name] == nil || !["host", "origin", "authorization", "content-length", "content-type"].contains(name) else { return .refuse(400) }
            r.headers[name] = value
        }
        if r.headers["transfer-encoding"] != nil { return .refuse(411) }
        guard let text = r.headers["content-length"] else {
            return r.method == "POST" ? .refuse(411) : .request(r)
        }
        guard !text.isEmpty, text.count < 12, text.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let n = Int(text) else { return .refuse(400) }
        guard n <= maxBody else { return .refuse(413) }
        let body = d[end.upperBound...]
        guard body.count >= n else { return .more }
        r.body = Data(body.prefix(n))
        return .request(r)
    }
}

struct HTTPReply: Sendable, Equatable {
    var status: Int
    var headers: [String: String] = [:]
    var body = Data()

    static func json(_ status: Int, _ j: JSON, _ headers: [String: String] = [:]) -> HTTPReply {
        HTTPReply(status: status, headers: headers.merging(["Content-Type": "application/json"]) { a, _ in a }, body: Data(j.text.utf8))
    }

    var data: Data {
        let words = [200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed",
                     408: "Request Timeout", 411: "Length Required", 413: "Content Too Large", 415: "Unsupported Media Type", 429: "Too Many Requests",
                     431: "Request Header Fields Too Large", 503: "Service Unavailable"]
        var head = "HTTP/1.1 \(status) \(words[status] ?? "Error")\r\n"
        for (k, v) in headers.sorted(by: { $0.key < $1.key }) { head += "\(k): \(v)\r\n" }
        head += "Content-Length: \(body.count)\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}

/// Counts events per key within a minute.
struct RateLimit: Sendable {
    let limit: Int
    private var seen: [String: [TimeInterval]] = [:]
    init(_ limit: Int) { self.limit = limit }

    func full(_ key: String, now: TimeInterval) -> Bool { (seen[key] ?? []).filter { now - $0 < 60 }.count >= limit }
    mutating func add(_ key: String, now: TimeInterval) {
        if seen.count > 200 { seen = seen.filter { now - ($0.value.last ?? 0) < 60 } }
        seen[key] = Array((seen[key] ?? []).filter { now - $0 < 60 }.suffix(limit)) + [now]
    }
}

enum AgentKey {
    /// Same time for every wrong key of the same length.
    static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count, !x.isEmpty else { return false }
        var d: UInt8 = 0
        for i in x.indices { d |= x[i] ^ y[i] }
        return d == 0
    }
    /// 256 random bits, base64url (SystemRandomNumberGenerator is cryptographically secure on Apple's systems and Linux).
    static func random(_ prefix: String) -> String {
        var g = SystemRandomNumberGenerator()
        let raw = Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &g) })
        return prefix + raw.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Answer of a tool: JSON for the agent, pictures, or a sentence that says what went wrong.
struct AgentToolAnswer: Sendable, Equatable {
    var json: JSON = .null
    var pictures: [Data] = []
    var error: String?
    static func problem(_ s: String) -> AgentToolAnswer { AgentToolAnswer(error: s) }
}

actor MCPCore {
    static let modern = "2026-07-28"
    static let legacy = ["2025-11-25", "2025-06-18", "2025-03-26"]

    private let set: AgentToolSet
    private let version: String
    private let port: Int
    private var key: String
    private let mayChange: @Sendable () async -> Bool
    private let run: @Sendable (_ tool: String, _ arguments: JSON, _ client: String?) async -> AgentToolAnswer
    private var failures = RateLimit(10), requests = RateLimit(120)
    /// Older clients say who they are only once
    private var client: String?

    init(tools: AgentToolSet, version: String, port: Int, key: String, mayChange: @escaping @Sendable () async -> Bool,
         run: @escaping @Sendable (String, JSON, String?) async -> AgentToolAnswer) {
        set = tools; self.version = version; self.port = port; self.key = key; self.mayChange = mayChange; self.run = run
    }

    func change(key: String) { self.key = key }

    // MARK: HTTP

    /// Is this the iPhone's own address? A web page that points its own name at the iPhone (DNS rebinding) sends that name.
    static func ownHost(_ host: String?, port: Int) -> Bool {
        guard let host, !host.isEmpty else { return false }
        var name = host.lowercased(), given = 80
        if name.hasPrefix("[") {
            guard let close = name.firstIndex(of: "]") else { return false }
            let rest = name[name.index(after: close)...]
            if !rest.isEmpty { guard rest.hasPrefix(":"), let p = Int(rest.dropFirst()) else { return false }; given = p }
            name = String(name[name.index(after: name.startIndex)..<close])
            guard given == port else { return false }
            return name.contains(":") && name.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." || $0 == "%" || $0.isLetter }
        }
        if let c = name.firstIndex(of: ":") {
            guard let p = Int(name[name.index(after: c)...]) else { return false }
            given = p; name = String(name[..<c])
        }
        guard given == port else { return false }
        if name.hasSuffix(".local") { return name.count > 6 }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { p in !p.isEmpty && p.count <= 3 && p.allSatisfy(\.isNumber) && (Int(p) ?? 256) < 256 }
    }

    func answer(_ r: HTTPRequest, from address: String, now: TimeInterval = Date().timeIntervalSince1970) async -> HTTPReply {
        guard r.headers["origin"] == nil else { return refuse(403, "Browsers are not allowed.") }
        guard Self.ownHost(r.headers["host"], port: port) else { return refuse(403, "Wrong Host.") }
        guard !failures.full(address, now: now) else { return HTTPReply(status: 429, headers: ["Retry-After": "60"]) }
        let given = r.headers["authorization"] ?? ""
        guard given.lowercased().hasPrefix("bearer "), AgentKey.same(given.dropFirst(7).trimmingCharacters(in: .whitespaces), key) else {
            failures.add(address, now: now)
            return HTTPReply(status: 401, headers: ["WWW-Authenticate": "Bearer"])
        }
        guard !requests.full("all", now: now) else { return HTTPReply(status: 429, headers: ["Retry-After": "30"]) }
        requests.add("all", now: now)
        guard r.path == "/mcp" || r.path == "/mcp/" else { return HTTPReply(status: 404) }
        guard r.method == "POST" else { return HTTPReply(status: 405, headers: ["Allow": "POST"]) }
        guard (r.headers["content-type"] ?? "").lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces) == "application/json" else {
            return HTTPReply(status: 415)
        }
        guard let m = try? JSONDecoder().decode(JSON.self, from: r.body) else { return error(400, nil, -32700, "Parse error") }
        return await message(m, r.headers)
    }

    private func refuse(_ status: Int, _ why: String) -> HTTPReply { error(status, nil, -32600, why) }

    private func error(_ status: Int, _ id: JSON?, _ code: Int, _ text: String, data: JSON? = nil) -> HTTPReply {
        .json(status, .make(["jsonrpc": "2.0", "id": id, "error": .make(["code": .n(code), "message": .string(text), "data": data])]))
    }

    // MARK: MCP

    private func message(_ m: JSON, _ headers: [String: String]) async -> HTTPReply {
        guard let o = m.object, o["jsonrpc"] == "2.0", let method = o["method"]?.string else { return error(400, nil, -32600, "Invalid request") }
        guard let id = o["id"] else { return HTTPReply(status: 202) }   // a notification: nothing here needs one
        switch id {
        case .string, .int: break
        default: return error(400, nil, -32600, "The id must be a string or an integer")
        }
        let params = o["params"] ?? .object([:])
        guard params.object != nil else { return error(400, id, -32602, "params must be an object") }
        let meta = params["_meta"]
        let asked = meta?["io.modelcontextprotocol/protocolVersion"]
        let said = headers["mcp-protocol-version"]
        guard asked != nil || said == Self.modern || method == "server/discover" else { return await old(id, method, params) }

        // current clients: every request stands alone and repeats the essentials in headers
        guard let asked = asked?.string else { return error(400, id, -32602, "_meta must name the protocol version") }
        guard said == asked, headers["mcp-method"] == method else { return error(400, id, -32020, "Header mismatch: the headers do not match the body") }
        guard asked == Self.modern else {
            return error(400, id, -32022, "Unsupported protocol version",
                         data: .make(["supported": .ids([Self.modern]), "requested": .string(AgentText.line(asked, 40))]))
        }
        guard meta?["io.modelcontextprotocol/clientCapabilities"]?.object != nil else { return error(400, id, -32602, "_meta must carry the client capabilities") }
        let info = meta?["io.modelcontextprotocol/clientInfo"]
        let who = info?["title"]?.string ?? info?["name"]?.string
        switch method {
        case "server/discover":
            return done(id, ["supportedVersions": .ids([Self.modern]), "capabilities": .object(["tools": .object([:])]),
                             "instructions": .string(set.instructions)], listed: true)
        case "tools/list": return done(id, ["tools": await tools()], listed: true)
        case "tools/call":
            guard let name = params["name"]?.string else { return error(400, id, -32602, "The tool's name is missing") }
            guard Self.decoded(headers["mcp-name"]) == name else { return error(400, id, -32020, "Header mismatch: Mcp-Name does not match the body") }
            guard let r = await call(name, params, who) else { return error(200, id, -32602, "Unknown tool") }
            return done(id, r, listed: false)
        default: return error(404, id, -32601, "Method not found")
        }
    }

    /// Header values that are not plain ASCII come as "=?base64?…?=".
    static func decoded(_ v: String?) -> String? {
        guard let v, v.hasPrefix("=?base64?"), v.hasSuffix("?="), v.count >= 11 else { return v }
        return Data(base64Encoded: String(v.dropFirst(9).dropLast(2))).flatMap { String(data: $0, encoding: .utf8) }
    }

    private var server: JSON { .make(["name": "homeroll-drime", "title": "HomeRoll for Drime", "version": .string(version)]) }

    private func done(_ id: JSON, _ result: [String: JSON], listed: Bool) -> HTTPReply {
        var r = result
        r["resultType"] = "complete"
        r["_meta"] = .object(["io.modelcontextprotocol/serverInfo": server])
        if listed { r["ttlMs"] = .int(3_600_000); r["cacheScope"] = "private" }
        return .json(200, .object(["jsonrpc": "2.0", "id": id, "result": .object(r)]))
    }

    /// Clients before 2026-07-28.
    private func old(_ id: JSON, _ method: String, _ params: JSON) async -> HTTPReply {
        func ok(_ r: [String: JSON]) -> HTTPReply { .json(200, .object(["jsonrpc": "2.0", "id": id, "result": .object(r)])) }
        switch method {
        case "initialize":
            client = params["clientInfo"]?["title"]?.string ?? params["clientInfo"]?["name"]?.string
            let wanted = params["protocolVersion"]?.string ?? ""
            return ok(["protocolVersion": .string(Self.legacy.contains(wanted) ? wanted : Self.legacy[0]),
                       "capabilities": .object(["tools": .object([:])]), "serverInfo": server, "instructions": .string(set.instructions)])
        case "ping": return ok([:])
        case "tools/list": return ok(["tools": await tools()])
        case "tools/call":
            guard let name = params["name"]?.string, let r = await call(name, params, client) else { return error(200, id, -32602, "Unknown tool") }
            return ok(r)
        default: return error(200, id, -32601, "Method not found")
        }
    }

    private func tools() async -> JSON {
        let all = await mayChange()
        return .array(set.tools.filter { all || $0.readOnly }.map(\.json))
    }

    /// nil: there is no such tool
    private func call(_ name: String, _ params: JSON, _ client: String?) async -> [String: JSON]? {
        guard let tool = set.tools.first(where: { $0.name == name }) else { return nil }
        let arguments = params["arguments"] ?? .object([:])
        var a: AgentToolAnswer
        let allowed = await mayChange()
        if !tool.readOnly, !allowed { a = .problem("Changes are switched off in the app (AI Assistants → Allow Changes).") }
        else if let p = MCPSchema.problem(arguments, tool.schema) { a = .problem(p) }
        else { a = await run(name, arguments, client.map { AgentText.line($0, 60) }) }
        if let e = a.error { return ["content": .array([.object(["type": "text", "text": .string(e)])]), "isError": .bool(true)] }
        var content: [JSON] = [.object(["type": "text", "text": .string(a.json.text)])]
        for p in a.pictures { content.append(.object(["type": "image", "mimeType": "image/jpeg", "data": .string(p.base64EncodedString())])) }
        a.pictures = []
        return ["content": .array(content)]
    }
}

extension JSON: ExpressibleByStringLiteral {
    init(stringLiteral v: String) { self = .string(v) }
}
