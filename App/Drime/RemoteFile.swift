import Foundation
import AVFoundation
import Network
import UniformTypeIdentifiers

/// Which pieces of a file have arrived. Pure bookkeeping (scripts/check-stream.swift).
struct PieceMap: Equatable, Sendable {
    static let piece: Int64 = 512 * 1024
    let size: Int64
    private(set) var have: [Bool]
    private(set) var missing: Int

    init(size: Int64) {
        self.size = size
        missing = Int((size + Self.piece - 1) / Self.piece)
        have = Array(repeating: false, count: missing)
    }

    /// Stored form: the size, then a bit for each piece.
    init?(_ d: Data) {
        guard d.count > 8 else { return nil }
        let bytes = [UInt8](d)
        let size = bytes[0..<8].reduce(Int64(0)) { $0 << 8 | Int64($1) }
        guard size > 0, size < 1 << 42 else { return nil }
        self.init(size: size)
        guard bytes.count == 8 + (have.count + 7) / 8 else { return nil }
        for i in have.indices where bytes[8 + i / 8] & (1 << UInt8(i % 8)) != 0 { add(i) }
    }
    var data: Data {
        var bytes = (0..<8).map { UInt8(truncatingIfNeeded: size >> (56 - 8 * Int64($0))) } + [UInt8](repeating: 0, count: (have.count + 7) / 8)
        for i in have.indices where have[i] { bytes[8 + i / 8] |= 1 << UInt8(i % 8) }
        return Data(bytes)
    }

    var complete: Bool { missing == 0 }
    var fraction: Double { have.isEmpty ? 1 : Double(have.count - missing) / Double(have.count) }
    func range(_ i: Int) -> Range<Int64> { Int64(i) * Self.piece ..< min(size, Int64(i + 1) * Self.piece) }
    func index(_ offset: Int64) -> Int { Int(offset / Self.piece) }

    mutating func add(_ i: Int) {
        guard have.indices.contains(i), !have[i] else { return }
        have[i] = true; missing -= 1
    }

    /// Bytes that are there without a gap from `offset` on.
    func ready(from offset: Int64) -> Int64 {
        guard offset >= 0, offset < size else { return 0 }
        var i = index(offset)
        while i < have.count, have[i] { i += 1 }
        return max(0, min(size, Int64(i) * Self.piece) - offset)
    }

    /// The pieces to load now, most urgent first: what each reader waits for, then onwards from the newest reader's
    /// place up to `ahead` bytes, then (`all`) whatever is left.
    func wanted(_ readers: [Int64], ahead: Int64, all: Bool, limit: Int) -> [Int] {
        var out: [Int] = []
        func take(_ i: Int) { if out.count < limit, !have[i], !out.contains(i) { out.append(i) } }
        let places = readers.filter { $0 >= 0 && $0 < size }
        for r in places { if let i = have[index(r)...].firstIndex(of: false) { take(i) } }
        if let r = places.first {
            for i in index(r)...index(min(size - 1, r + ahead)) where out.count < limit { take(i) }
        }
        if all { for i in have.indices where out.count < limit { take(i) } }
        return out
    }

    /// Is a reader stuck because its next piece is missing?
    func starving(_ readers: [Int64]) -> Bool { readers.contains { $0 >= 0 && $0 < size && !have[index($0)] } }
}

/// A file in Drime that is loaded in pieces, several at a time, into a file on this iPhone: a video plays while it
/// arrives, a lost connection only pauses it, and what was loaded is not loaded again. A complete file moves to `target`.
/// All state belongs to `queue`. Lives as long as somebody holds it (an asset holds its file).
final class RemoteFile: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    /// Gives the request for the file (without a range); asked again when an address has run out.
    typealias Source = @Sendable () async throws -> URLRequest

    static let scheme = "fotos-drime"
    /// For the check
    nonisolated(unsafe) static var log: ((String) -> Void)?
    private static let parallel = 6
    /// Until a reader has this much, the connection belongs to the next piece it waits for (start, jump). After that it
    /// reads as fast as anything arrives, and all connections load.
    private static let start: Int64 = 1024 * 1024
    /// Read by one request of the player before it has to ask again, so it does not take a whole film into memory
    private static let gulp: Int64 = 12 * 1024 * 1024

    static var folder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("streams", isDirectory: true)
    }

    // one open file per entry
    private final class Weak { weak var file: RemoteFile?; init(_ f: RemoteFile) { file = f } }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var open: [String: Weak] = [:]

    static func file(_ key: String, target: URL, folder: URL = RemoteFile.folder, source: @escaping Source) -> RemoteFile? {
        lock.withLock {
            if let f = open[key]?.file { return f }
            guard let f = RemoteFile(key, target: target, folder: folder, source: source) else { return nil }
            open = open.filter { $0.value.file != nil }
            open[key] = Weak(f)
            return f
        }
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 8     // without a single byte: a dead connection must not hold up the picture
        c.timeoutIntervalForResource = 180
        c.waitsForConnectivity = false
        c.httpMaximumConnectionsPerHost = 6
        c.urlCache = nil; c.httpCookieStorage = nil
        return URLSession(configuration: c)
    }()
    private static let network: NWPathMonitor = { let m = NWPathMonitor(); m.start(queue: .global(qos: .utility)); return m }()
    /// How far to load ahead of the picture
    private static var ahead: Int64 {
        let p = network.currentPath
        return (p.isConstrained ? 16 : p.isExpensive ? 64 : 256) * 1024 * 1024
    }

    private let queue = DispatchQueue(label: "remote-file", qos: .userInitiated)
    private let part: URL, notes: URL, target: URL
    private let source: Source
    private let fd: Int32
    private var map: PieceMap?
    private var request: URLRequest?
    private var asking = false
    private var tasks: [Int: (task: URLSessionDataTask, turn: Int)] = [:]
    private var turns = 0
    /// The player's open requests, the newest first
    private var readers: [(request: AVAssetResourceLoadingRequest, served: Int64)] = []
    /// Where the player read last: loading goes on from there while it has enough
    private var place: Int64?
    private var cancelled = Set<UUID>()
    private var finishers: [UUID: (done: CheckedContinuation<URL, Error>, progress: (@Sendable (Double) -> Void)?)] = [:]
    /// Failures in a row
    private var failures = 0
    private var pausing = false
    private var done = false
    private var lastSaved = 0

    private init?(_ key: String, target: URL, folder: URL, source: @escaping Source) {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        part = folder.appendingPathComponent(key + ".part"); notes = folder.appendingPathComponent(key + ".map")
        self.target = target; self.source = source
        fd = Darwin.open(part.path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { return nil }
        super.init()
        _ = Self.network
        // the notes are written after the pieces they name
        if let d = try? Data(contentsOf: notes), let m = PieceMap(d), lseek(fd, 0, SEEK_END) > 0 { map = m } else { try? fm.removeItem(at: notes) }
    }

    deinit {
        for t in tasks.values { t.task.cancel() }
        if !done, let map { try? map.data.write(to: notes, options: .atomic) }
        for f in finishers.values { f.done.resume(throwing: CancellationError()) }
        close(fd)
    }

    // MARK: For a player

    nonisolated(unsafe) private static let holder = malloc(1)!
    /// The asset that plays this file while it arrives. It keeps the file open.
    func asset(filename: String?) -> AVURLAsset {
        let ext = ((filename ?? "") as NSString).pathExtension.lowercased()
        let a = AVURLAsset(url: URL(string: "\(Self.scheme)://file/video.\(ext == "mp4" || ext == "m4v" ? ext : "mov")")!)
        a.resourceLoader.setDelegate(self, queue: queue)
        objc_setAssociatedObject(a, Self.holder, self, .OBJC_ASSOCIATION_RETAIN)
        return a
    }

    func resourceLoader(_ l: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource r: AVAssetResourceLoadingRequest) -> Bool {
        readers.insert((r, 0), at: 0)
        Self.log?("asks \(r.dataRequest.map { "\($0.requestedOffset) + \($0.requestsAllDataToEndOfResource ? "all" : String($0.requestedLength))" } ?? "nothing"), about the file: \(r.contentInformationRequest != nil), open \(readers.count)")
        failures = 0
        pump()
        return true
    }
    func resourceLoader(_ l: AVAssetResourceLoader, didCancel r: AVAssetResourceLoadingRequest) {
        Self.log?("cancels at \(r.dataRequest?.currentOffset ?? -1)")
        readers.removeAll { $0.request === r }
        pump()
    }

    // MARK: For the whole file

    /// The complete file, at `target`. Goes on where an earlier try or a player stopped.
    func complete(progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                queue.async {
                    if self.cancelled.remove(id) != nil { c.resume(throwing: CancellationError()); return }
                    if self.done { c.resume(returning: self.target); return }
                    self.finishers[id] = (c, progress)
                    self.failures = 0
                    self.pump()
                }
            }
        } onCancel: {
            queue.async {
                guard let f = self.finishers.removeValue(forKey: id) else { self.cancelled.insert(id); return }
                f.done.resume(throwing: CancellationError())
                self.pump()
            }
        }
    }

    // MARK: Loading

    private var offsets: [Int64] { readers.compactMap { $0.request.dataRequest?.currentOffset } }

    private func pump() {
        serve()
        if pausing { return }    // what is still on its way may arrive
        guard !done, !(readers.isEmpty && place == nil && finishers.isEmpty) else { return drop(keeping: []) }
        guard let request else { return ask() }
        guard let map else { return load(0, request) }
        // while the picture waits, nothing else takes the connection from the piece it waits for
        let now = offsets, hungry = map.starving(readers.filter { $0.served < Self.start }.compactMap { $0.request.dataRequest?.currentOffset })
        let limit = hungry ? 2 : Self.parallel
        let want = map.wanted(now.isEmpty ? [place].compactMap { $0 } : now, ahead: Self.ahead, all: !finishers.isEmpty, limit: limit)
        drop(keeping: hungry ? Set(want) : Set(want).union(tasks.keys))
        for i in want where tasks[i] == nil && tasks.count < limit { load(i, request) }
    }

    private func drop(keeping keep: Set<Int>) {
        for (i, t) in tasks where !keep.contains(i) { t.task.cancel(); tasks[i] = nil }
    }

    private func ask() {
        guard !asking else { return }
        asking = true
        let source = source
        Task { [weak self] in
            let r: Result<URLRequest, Error>
            do { r = .success(try await source()) } catch { r = .failure(error) }
            guard let self else { return }
            self.queue.async {
                self.asking = false
                switch r {
                case .success(let q): self.request = q; self.pump()
                case .failure(let e): self.failed(e)
                }
            }
        }
    }

    private func load(_ i: Int, _ request: URLRequest) {
        guard tasks[i] == nil else { return }
        let range = map?.range(i) ?? 0..<PieceMap.piece
        var r = request
        r.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        turns += 1
        let turn = turns
        let t = Self.session.dataTask(with: r) { [weak self] d, resp, err in
            guard let self else { return }
            let h = resp as? HTTPURLResponse
            self.queue.async {
                // a piece that was given up, or asked for again meanwhile
                guard self.tasks[i]?.turn == turn else { return }
                self.tasks[i] = nil
                self.arrived(i, d, h, err)
            }
        }
        tasks[i] = (t, turn)
        t.resume()
    }

    private func arrived(_ i: Int, _ d: Data?, _ h: HTTPURLResponse?, _ err: Error?) {
        guard let h, let d, err == nil else { return failed(err ?? URLError(.badServerResponse)) }
        Self.log?("piece \(i): \(h.statusCode)")
        guard h.statusCode == 206, let total = Self.total(h) else {
            // an address runs out, or the storage changed its mind: ask Drime for a new one
            request = nil
            return failed(DrimeError.http(h.statusCode, ""))
        }
        if map == nil { map = PieceMap(size: total) }
        guard var m = map, m.size == total, d.count == m.range(i).count else {
            if map?.size != total {
                ftruncate(fd, 0)
                try? FileManager.default.removeItem(at: notes)
                map = nil
            }     // another file than the pieces here
            return failed(DrimeError.integrity)
        }
        let at = m.range(i).lowerBound
        let written = d.withUnsafeBytes { p -> Bool in
            var n = 0
            while n < p.count {
                let k = pwrite(fd, p.baseAddress! + n, p.count - n, off_t(at) + off_t(n))
                if k <= 0 { return false }
                n += k
            }
            return true
        }
        guard written else { return end(CocoaError(.fileWriteOutOfSpace)) }
        failures = 0
        m.add(i); map = m
        for f in finishers.values { f.progress?(m.fraction) }
        if m.complete { finish() } else if lastSaved - m.missing >= 32 || lastSaved == 0 {
            lastSaved = m.missing
            try? m.data.write(to: notes, options: .atomic)
        }
        pump()
    }

    private static func total(_ h: HTTPURLResponse) -> Int64? {
        h.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int64($0) }.flatMap { $0 > 0 ? $0 : nil }
    }

    /// Everything is here. The open file stays readable under its new name.
    private func finish() {
        let fm = FileManager.default
        if let size = map?.size { ftruncate(fd, off_t(size)) }
        try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard rename(part.path, target.path) == 0 else { return end(CocoaError(.fileWriteUnknown)) }
        try? fm.removeItem(at: notes)
        done = true
        for f in finishers.values { f.done.resume(returning: target) }
        finishers = [:]
    }

    /// Tries again after a pause. A player waits as long as it is open; a download gives up after about a minute without
    /// a single piece (what is here stays).
    private func failed(_ e: Error) {
        switch e {
        // gone, or (200) nothing can be loaded in pieces from there
        case DrimeError.http(404, _), DrimeError.http(416, _), DrimeError.http(200, _), DrimeError.notConnected: return end(e)
        default: break
        }
        // several pieces fail together when the connection goes: that is one failure and one pause
        guard !pausing else { return }
        failures += 1
        Self.log?("failed \(failures): \(e)")
        if failures >= 10, !finishers.isEmpty {
            for f in finishers.values { f.done.resume(throwing: e) }
            finishers = [:]
        }
        pausing = true
        queue.asyncAfter(deadline: .now() + min(8, 0.4 * pow(2, Double(min(failures, 6) - 1)))) { [weak self] in
            self?.pausing = false
            self?.pump()
        }
    }

    private func end(_ e: Error) {
        drop(keeping: [])
        for r in readers { r.request.finishLoading(with: e) }
        readers = []
        for f in finishers.values { f.done.resume(throwing: e) }
        finishers = [:]
    }

    /// Gives the player's requests what is here.
    private func serve() {
        guard let map else { return }
        var open: [(request: AVAssetResourceLoadingRequest, served: Int64)] = []
        for (n, var r) in readers.enumerated() {
            if r.request.isCancelled || r.request.isFinished { continue }
            if let c = r.request.contentInformationRequest, c.contentLength == 0 {
                let ext = r.request.request.url?.pathExtension ?? "mov"
                c.contentType = (UTType(filenameExtension: ext) ?? .quickTimeMovie).identifier
                c.contentLength = map.size
                c.isByteRangeAccessSupported = true
            }
            guard let q = r.request.dataRequest else { r.request.finishLoading(); continue }
            let end = q.requestsAllDataToEndOfResource ? map.size : min(map.size, q.requestedOffset + Int64(q.requestedLength))
            var broken = false
            while q.currentOffset < end, r.served < Self.gulp || !q.requestsAllDataToEndOfResource {
                let n = min(map.ready(from: q.currentOffset), end - q.currentOffset, 1024 * 1024)
                guard n > 0 else { break }
                var d = Data(count: Int(n))
                let got = d.withUnsafeMutableBytes { pread(fd, $0.baseAddress!, Int(n), off_t(q.currentOffset)) }
                guard got == Int(n) else { broken = true; break }
                q.respond(with: d); r.served += n
            }
            if n == 0 { place = q.currentOffset }
            if broken { r.request.finishLoading(with: CocoaError(.fileReadCorruptFile)) }
            else if q.currentOffset >= end || (r.served >= Self.gulp && q.requestsAllDataToEndOfResource) { r.request.finishLoading() }
            else { open.append(r) }
        }
        readers = open
    }

    // MARK: Tidying

    /// Parts nobody has used for a day, and beyond 2 GB the oldest.
    static func trim(_ folder: URL = RemoteFile.folder) {
        let fm = FileManager.default, keys: Set<URLResourceKey> = [.contentModificationDateKey, .totalFileAllocatedSizeKey]
        let busy = lock.withLock { Set(open.filter { $0.value.file != nil }.keys) }
        let list = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? [])
            .filter { !busy.contains($0.deletingPathExtension().lastPathComponent) }
            .map { u in (u, try? u.resourceValues(forKeys: keys)) }
            .sorted { ($0.1?.contentModificationDate ?? .distantPast) > ($1.1?.contentModificationDate ?? .distantPast) }
        var total = 0
        for (u, v) in list {
            total += v?.totalFileAllocatedSize ?? 0
            if total > 2_000_000_000 || Date().timeIntervalSince(v?.contentModificationDate ?? .distantPast) > 86_400 { try? fm.removeItem(at: u) }
        }
    }
}
