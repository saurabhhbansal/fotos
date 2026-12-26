import Foundation
import Network

/// The in-app MCP server: plain HTTP in the local network, only while it is switched on and the app is on screen.
/// What it answers is decided in `MCPCore`; this only moves bytes, with limits on size, time and connections.
final class AgentServer: @unchecked Sendable {
    enum Status: Equatable, Sendable { case off, starting, on, failed(String) }

    private let core: MCPCore
    private let port: UInt16
    private let report: @Sendable (Status) -> Void
    private let queue = DispatchQueue(label: "fotos.agents", qos: .userInitiated)
    // on `queue`
    private var listener: NWListener?
    private var open: [ObjectIdentifier: Peer] = [:]
    static let maxConnections = 16
    /// To send a whole request
    static let readTime: TimeInterval = 20

    init(core: MCPCore, port: UInt16, report: @escaping @Sendable (Status) -> Void) {
        self.core = core; self.port = port; self.report = report
    }

    func start() {
        queue.async { [self] in
            guard listener == nil else { return }
            report(.starting)
            let p = NWParameters.tcp
            p.allowLocalEndpointReuse = true
            p.acceptLocalOnly = true
            #if DEBUG && targetEnvironment(simulator)
            if SiteShots.active { p.acceptLocalOnly = false }
            #endif
            p.includePeerToPeer = false
            #if !targetEnvironment(simulator)
            p.requiredInterfaceType = .wifi
            #endif
            guard let port = NWEndpoint.Port(rawValue: port), let l = try? NWListener(using: p, on: port) else {
                report(.failed(String(localized: "The server could not be started."))); return
            }
            l.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready: self.report(.on)
                case .waiting: self.report(.starting)
                case .failed:
                    self.close()
                    self.report(.failed(String(localized: "The server stopped. Is another app using the same port?")))
                default: break
                }
            }
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            listener = l
            l.start(queue: queue)
        }
    }

    /// Nothing listens and no connection is left afterwards.
    func stop() {
        queue.async { [self] in close(); report(.off) }
    }

    private func close() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel(); listener = nil
        for p in open.values { p.connection.cancel() }
        open = [:]
    }

    private final class Peer {
        let connection: NWConnection
        let address: String
        var data = Data()
        var answered = false
        /// Ended then, unless something moves
        var until = Date().addingTimeInterval(180)
        init(_ c: NWConnection) {
            connection = c
            if case .hostPort(let host, _) = c.endpoint { address = "\(host)" } else { address = "?" }
        }
    }

    private func accept(_ c: NWConnection) {
        guard listener != nil, open.count < Self.maxConnections else { c.cancel(); return }
        let p = Peer(c), key = ObjectIdentifier(p)
        open[key] = p
        c.stateUpdateHandler = { [weak self] s in
            switch s {
            case .failed, .cancelled: self?.open[key] = nil
            default: break
            }
        }
        c.start(queue: queue)
        read(p)
        queue.asyncAfter(deadline: .now() + Self.readTime) { [weak self, weak p] in
            guard let self, let p, !p.answered else { return }
            self.send(HTTPReply(status: 408), p)
        }
        watch(p)
    }

    /// Ends a connection on which nothing moves any more.
    private func watch(_ p: Peer) {
        queue.asyncAfter(deadline: .now() + 30) { [weak self, weak p] in
            guard let self, let p, self.open[ObjectIdentifier(p)] != nil else { return }
            if Date() > p.until { p.connection.cancel() } else { self.watch(p) }
        }
    }

    private func read(_ p: Peer) {
        p.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] d, _, end, error in
            guard let self, !p.answered else { return }
            if let d { p.data.append(d) }
            switch HTTPRequest.parse(p.data) {
            case .refuse(let status): self.send(HTTPReply(status: status), p)
            case .request(let r):
                p.answered = true
                p.data = Data()
                // a file may first have to come out of iCloud or Drime
                if r.path.hasPrefix("/f/") { p.until = Date().addingTimeInterval(900) }
                let core = self.core, from = p.address
                Task {
                    let reply = await core.answer(r, from: from)
                    self.queue.async { self.write(reply, p) }
                }
            case .more:
                if end || error != nil { p.connection.cancel() } else { self.read(p) }
            }
        }
    }

    private func send(_ r: HTTPReply, _ p: Peer) { p.answered = true; write(r, p) }

    private func write(_ r: HTTPReply, _ p: Peer) {
        if let piece = r.piece {
            guard let h = try? FileHandle(forReadingFrom: piece.url), (try? h.seek(toOffset: UInt64(piece.start))) != nil else { p.connection.cancel(); return }
            p.until = Date().addingTimeInterval(60)
            p.connection.send(content: r.data, completion: .contentProcessed { [weak self] error in
                if error == nil, let self { self.stream(h, piece.length, p) } else { try? h.close(); p.connection.cancel() }
            })
            return
        }
        p.connection.send(content: r.data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            p.connection.cancel()
        })
    }

    /// Piece by piece: the next one is read when the one before has gone out.
    private func stream(_ h: FileHandle, _ left: Int64, _ p: Peer) {
        guard left > 0 else {
            try? h.close()
            p.connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in p.connection.cancel() })
            return
        }
        // cut short (the file is gone): the client sees that bytes are missing
        guard let d = (try? h.read(upToCount: Int(min(left, 262_144)))) ?? nil, !d.isEmpty else { try? h.close(); p.connection.cancel(); return }
        p.until = Date().addingTimeInterval(60)
        p.connection.send(content: d, completion: .contentProcessed { [weak self] error in
            if error == nil, let self { self.stream(h, left - Int64(d.count), p) } else { try? h.close(); p.connection.cancel() }
        })
    }

    /// The iPhone's address in the Wi-Fi, e.g. "192.168.1.5".
    static func wifiAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var next = list
        while let i = next {
            defer { next = i.pointee.ifa_next }
            guard let a = i.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET), String(cString: i.pointee.ifa_name) == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            return String(cString: host)
        }
        return nil
    }
}
