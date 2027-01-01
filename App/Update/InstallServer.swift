#if !APPSTORE
import Foundation
import Network

/// Hands the signed update to iOS: the installer of iOS takes an app only from an address, so for these minutes the app gives this one file on
/// 127.0.0.1, under a name nobody can guess. Nothing outside this iPhone can reach it.
final class InstallServer: @unchecked Sendable {
    enum Event: Sendable, Equatable { case asked(String), sent, broken }

    private let queue = DispatchQueue(label: "fotos.install")
    private let file: URL, size: Int64, heard: @Sendable (Event) -> Void
    let path: String
    // on `queue`
    private var listener: NWListener?
    private var open: [ObjectIdentifier: NWConnection] = [:]
    /// What iOS has got so far: it may fetch the file in parts
    private var got: [Range<Int64>] = []

    init?(file: URL, heard: @escaping @Sendable (Event) -> Void) {
        guard let n = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value, n > 0 else { return nil }
        self.file = file; size = n; self.heard = heard
        path = "/" + (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined() + "/Fotos.ipa"
    }

    /// The port it answers on
    func start() async throws -> UInt16 {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let l = try NWListener(using: p)
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<UInt16, Error>) in
            queue.async { [self] in
                nonisolated(unsafe) var waiting: CheckedContinuation<UInt16, Error>? = c
                listener = l
                l.newConnectionHandler = { [weak self] in self?.accept($0) }
                l.stateUpdateHandler = { [weak l] s in
                    switch s {
                    case .ready: waiting?.resume(returning: l?.port?.rawValue ?? 0); waiting = nil
                    case .failed(let e), .waiting(let e): waiting?.resume(throwing: e); waiting = nil
                    case .cancelled: waiting?.resume(throwing: CancellationError()); waiting = nil
                    default: break
                    }
                }
                l.start(queue: queue)
            }
        }
    }

    func stop() {
        queue.async { [self] in
            listener?.newConnectionHandler = nil
            listener?.cancel(); listener = nil
            for c in open.values { c.cancel() }
            open = [:]
        }
    }

    private func accept(_ c: NWConnection) {
        guard listener != nil, open.count < 12 else { c.cancel(); return }
        open[ObjectIdentifier(c)] = c
        c.stateUpdateHandler = { [weak self, weak c] s in
            guard let c else { return }
            switch s { case .failed, .cancelled: self?.open[ObjectIdentifier(c)] = nil; default: break }
        }
        c.start(queue: queue)
        read(c, Data())
    }

    private func read(_ c: NWConnection, _ before: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] d, _, end, error in
            guard let self else { return }
            let all = before + (d ?? Data())
            if let stop = all.range(of: Data("\r\n\r\n".utf8)) {
                self.answer(c, String(decoding: all[..<stop.lowerBound], as: UTF8.self), rest: Data(all[stop.upperBound...]))
            } else if end || error != nil || all.count > 16_384 { c.cancel() } else { self.read(c, all) }
        }
    }

    private func answer(_ c: NWConnection, _ head: String, rest: Data) {
        let r = InstallReply(head, path: path, size: size)
        let range = r.range.map { "\($0.lowerBound)-\($0.upperBound - 1)" } ?? "nothing"
        heard(.asked("\(r.method) \(r.status) \(range)"))
        c.send(content: Data(r.head.utf8), completion: .contentProcessed { [weak self] e in
            guard let self, e == nil else { c.cancel(); return }
            guard let part = r.range, r.method == "GET" else { self.read(c, rest); return }      // the next question on the same connection
            guard let h = try? FileHandle(forReadingFrom: self.file), (try? h.seek(toOffset: UInt64(part.lowerBound))) != nil else { c.cancel(); return }
            self.send(h, part.lowerBound, part, c, rest)
        })
    }

    /// Piece by piece: the next one is read when the one before has gone out
    private func send(_ h: FileHandle, _ at: Int64, _ part: Range<Int64>, _ c: NWConnection, _ rest: Data) {
        guard at < part.upperBound else {
            try? h.close()
            arrived(part)
            read(c, rest)
            return
        }
        guard let d = try? h.read(upToCount: Int(min(1 << 20, part.upperBound - at))), !d.isEmpty else { try? h.close(); c.cancel(); return }
        c.send(content: d, completion: .contentProcessed { [weak self] e in
            guard let self, e == nil else { try? h.close(); self?.heard(.broken); c.cancel(); return }
            self.send(h, at + Int64(d.count), part, c, rest)
        })
    }

    private func arrived(_ part: Range<Int64>) {
        got.append(part)
        if InstallReply.whole(got, size) { heard(.sent) }
    }
}

/// The answer to one request. No network in it – scripts/check-update.swift tests it.
struct InstallReply {
    let method: String
    let status: Int
    /// Of the file, for a request it is given to
    let range: Range<Int64>?
    let head: String

    init(_ request: String, path: String, size: Int64) {
        let lines = request.components(separatedBy: "\r\n"), first = (lines.first ?? "").split(separator: " ").map(String.init)
        method = first.first ?? ""
        let asked = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }.map { $0.dropFirst(6).trimmingCharacters(in: .whitespaces).lowercased() }
        var status = 200, range: Range<Int64>? = 0..<size
        if first.count != 3 || !["GET", "HEAD"].contains(method) { status = 405; range = nil }
        else if first[1] != path { status = 404; range = nil }
        else if let asked, asked.hasPrefix("bytes="), !asked.contains(",") {
            let ends = asked.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).map { Int64($0) }
            if ends.count == 2, let a = ends[0], a < size, a <= ends[1] ?? .max { range = a..<min(size, (ends[1] ?? size - 1) + 1); status = 206 }
            else if ends.count == 2, ends[0] == nil, let n = ends[1], n > 0 { range = max(0, size - n)..<size; status = 206 }
            else { status = 416; range = nil }
        }
        let words = [200: "OK", 206: "Partial Content", 404: "Not Found", 405: "Method Not Allowed", 416: "Range Not Satisfiable"]
        var out = ["HTTP/1.1 \(status) \(words[status] ?? "")", "Content-Type: application/octet-stream", "Accept-Ranges: bytes", "Cache-Control: no-store",
                   "Content-Length: \(range.map { $0.upperBound - $0.lowerBound } ?? 0)"]
        if status == 206, let range { out.append("Content-Range: bytes \(range.lowerBound)-\(range.upperBound - 1)/\(size)") }
        if status == 416 { out.append("Content-Range: bytes */\(size)") }
        self.status = status; self.range = range
        head = out.joined(separator: "\r\n") + "\r\n\r\n"
    }

    /// Everything from 0 to `size` has been sent, in whatever parts
    static func whole(_ parts: [Range<Int64>], _ size: Int64) -> Bool {
        var at: Int64 = 0
        for p in parts.sorted(by: { $0.lowerBound < $1.lowerBound }) { if p.lowerBound > at { return false }; at = max(at, p.upperBound) }
        return at >= size
    }
}
#endif
