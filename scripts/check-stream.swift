import Foundation
import AVFoundation
import CoreVideo

// RemoteFile against a small server on this Mac: slow for each connection, with addresses that run out and a connection
// that breaks. swiftc App/Drime/{RemoteFile,DrimeAPI,OAuthCore}.swift scripts/check-stream.swift -parse-as-library

let server = #"""
import http.server, os, sys, time, threading, json
path, rate = sys.argv[1], float(sys.argv[2])
size = os.path.getsize(path)
state = {"bytes": 0, "until": 0.0, "epoch": 0, "requests": 0, "refused": 0}
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def answer(self, code, body=b"", headers={}):
        self.send_response(code)
        for k, v in headers.items(): self.send_header(k, v)
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        p = self.path.split("/")
        if p[1] == "state": return self.answer(200, json.dumps(state).encode())
        if p[1] == "break": state["until"] = time.time() + float(p[2]); return self.answer(200)
        if p[1] == "expire": state["epoch"] += 1; return self.answer(200)
        if p[1] == "address": return self.answer(200, str(state["epoch"]).encode())
        if time.time() < state["until"]:
            self.close_connection = True; self.connection.close(); return
        if p[2] != str(state["epoch"]): state["refused"] += 1; return self.answer(403)
        a, b = self.headers["Range"].split("=")[1].split("-")
        a = int(a); b = min(size - 1, int(b) if b else size - 1)
        state["requests"] += 1
        self.send_response(206)
        self.send_header("Content-Type", "application/octet-stream"); self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Range", f"bytes {a}-{b}/{size}"); self.send_header("Content-Length", str(b - a + 1)); self.end_headers()
        try:
            time.sleep(0.12)
            with open(path, "rb") as f:
                f.seek(a); left = b - a + 1; begun = time.time(); sent = 0
                while left:
                    if time.time() < state["until"]: self.connection.close(); return
                    d = f.read(min(32768, left)); self.wfile.write(d); left -= len(d); state["bytes"] += len(d); sent += len(d)
                    # by the clock: on a busy Mac a short sleep takes several times as long, and the connection was far slower than it says
                    time.sleep(max(0, begun + sent / rate - time.time()))
        except OSError: self.close_connection = True
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H); s.daemon_threads = True
print(s.server_port, flush=True); s.serve_forever()
"""#

struct Served: Decodable { let bytes: Int; let requests: Int; let refused: Int }

@main struct Check {
    nonisolated(unsafe) static var failures = 0
    static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        print("CHECK \(name): \(ok ? "ok" : "FAILED")\(detail.isEmpty ? "" : " – \(detail)")"); if !ok { failures += 1 }
    }

    static func pieces() {
        let p = PieceMap.piece
        var m = PieceMap(size: 10 * p + 5)
        let host = "https://app.drime.cloud/"
        check("addresses of previews", DrimeAPI.thumbnailURL("/api/a b.jpg")?.absoluteString == host + "api/a%20b.jpg" && DrimeAPI.thumbnailURL(host + "x?y=1")?.query == "y=1"
              && DrimeAPI.thumbnailURL("https://a.r2.cloudflarestorage.com/x") != nil)
        check("none that is broken, not encrypted or somebody else's", ["http://app.drime.cloud/x", "https://example.com/x", "http://[", "http://a.r2.cloudflarestorage.com/x"].allSatisfy { DrimeAPI.thumbnailURL($0) == nil })
        check("last piece is short", m.missing == 11 && m.range(10).count == 5)
        m.add(0); m.add(1); m.add(10); m.add(1)
        check("counted once", m.missing == 8 && m.ready(from: 7) == 2 * p - 7 && m.ready(from: 2 * p) == 0 && m.ready(from: 10 * p) == 5)
        check("stored and read", PieceMap(m.data) == m && PieceMap(m.data.dropLast()) == nil && PieceMap(Data()) == nil)
        check("the readers first, then ahead", m.wanted([5 * p, 0], ahead: 2 * p, all: false, limit: 9) == [5, 2, 6, 7])
        check("everything only when asked", m.wanted([5 * p], ahead: 0, all: true, limit: 4) == [5, 2, 3, 4] && m.wanted([], ahead: 9, all: false, limit: 4) == [])
        check("waiting or not", m.starving([5 * p]) && !m.starving([0, p]))
        check("past the end", m.ready(from: m.size) == 0 && m.wanted([m.size], ahead: p, all: false, limit: 4) == [])
    }

    /// A film that is hard to compress; the writer puts its index at the end, as the iPhone's camera does.
    static func film(_ u: URL, seconds: Int) async throws {
        let w = try AVAssetWriter(outputURL: u, fileType: .mov)
        let i = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 1280, AVVideoHeightKey: 720,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 16_000_000, AVVideoMaxKeyFrameIntervalKey: 30]])
        let a = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 1280, kCVPixelBufferHeightKey as String: 720])
        w.add(i); w.startWriting(); w.startSession(atSourceTime: .zero)
        var noise = [UInt8](repeating: 0, count: 1280 * 4 * 720 * 2)
        arc4random_buf(&noise, noise.count)
        for n in 0..<seconds * 30 {
            while !i.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var b: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, a.pixelBufferPool!, &b)
            CVPixelBufferLockBaseAddress(b!, [])
            let row = CVPixelBufferGetBytesPerRow(b!)
            for y in 0..<720 { memcpy(CVPixelBufferGetBaseAddress(b!)! + y * row, Array(noise[(y * 5120 + n * 4096) % (noise.count / 2)..<(y * 5120 + n * 4096) % (noise.count / 2) + 5120]), 5120) }
            CVPixelBufferUnlockBaseAddress(b!, [])
            a.append(b!, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: 30))
        }
        i.markAsFinished()
        await w.finishWriting()
    }

    @MainActor static func play(_ item: AVPlayerItem, to end: Double, limit: Double, at: (Double) -> Void = { _ in }) async -> (reached: Double, first: Double, waits: Int, waited: Double, error: String) {
        let p = AVPlayer(playerItem: item)
        p.isMuted = true; p.play()
        let t0 = Date()
        var first = -1.0, waits = 0, waited = 0.0, was = false, last = Date()
        while Date().timeIntervalSince(t0) < limit {
            try? await Task.sleep(for: .milliseconds(50))
            let t = p.currentTime().seconds, waiting = p.timeControlStatus != .playing
            if first < 0, t > 0.05 { first = Date().timeIntervalSince(t0) }
            if first >= 0 { if waiting { waited += Date().timeIntervalSince(last); if !was { waits += 1 } }; was = waiting }
            last = Date()
            at(t)
            if t >= end || item.status == .failed { break }
        }
        let t = p.currentTime().seconds
        p.pause()
        return (t, first, waits, waited, (item.error as NSError?).map { "\($0.domain) \($0.code)" } ?? "none")
    }
    static func text(_ r: (reached: Double, first: Double, waits: Int, waited: Double, error: String)) -> String {
        String(format: "at %.1f s, first picture after %.1f s, stopped %d times for %.1f s, error %@", r.reached, r.first, r.waits, r.waited, r.error)
    }

    @MainActor static func main() async throws {
        pieces()
        let t0 = Date()
        if CommandLine.arguments.contains("-log") { RemoteFile.log = { print(String(format: "%.2f ", Date().timeIntervalSince(t0)) + $0) } }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("check-stream-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let movie = dir.appendingPathComponent("film.mov"), script = dir.appendingPathComponent("server.py")
        try await film(movie, seconds: 30)
        try server.write(to: script, atomically: true, encoding: .utf8)
        let whole = try Data(contentsOf: movie), rate = Double(whole.count) / 30
        // each connection brings 70 % of what the film needs: one is never enough, several are
        let py = Process(), out = Pipe()
        py.executableURL = URL(fileURLWithPath: "/usr/bin/python3"); py.arguments = [script.path, movie.path, "\(rate * 0.7)"]; py.standardOutput = out
        try py.run()
        defer { py.terminate(); try? FileManager.default.removeItem(at: dir) }
        let port = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let base = "http://127.0.0.1:\(port)"
        @Sendable func tell(_ p: String) async throws -> Data { try await URLSession.shared.data(from: URL(string: "\(base)/\(p)")!).0 }
        func served() async throws -> Served { try JSONDecoder().decode(Served.self, from: try await tell("state")) }
        let source: RemoteFile.Source = { URLRequest(url: URL(string: "\(base)/file/\(String(decoding: try await tell("address"), as: UTF8.self))")!) }
        print("INFO film: \(whole.count / 1_000_000) MB, needs \(Int(rate / 1000)) KB/s, each connection gives \(Int(rate * 0.7 / 1000)) KB/s")
        let parts = dir.appendingPathComponent("parts")
        func open(_ key: String) -> RemoteFile? { RemoteFile.file(key, target: dir.appendingPathComponent(key + ".mov"), folder: parts, source: source) }

        // what the app did until now
        let old = AVURLAsset(url: URL(string: "\(base)/file/0")!, options: [AVURLAssetOverrideMIMETypeKey: "video/quicktime"])
        print("INFO one connection, straight: " + text(await play(AVPlayerItem(asset: old), to: 8, limit: 20)))

        weak var gone: RemoteFile?
        do {
            var f = open("a"); gone = f
            check("one file for one entry", open("a") === f)
            let asset = f!.asset(filename: "film.mov"); f = nil
            check("playable", (try? await asset.load(.isPlayable)) == true)
            let r = await play(AVPlayerItem(asset: asset), to: 8, limit: 25)
            check("plays without stopping on a slow connection", r.reached >= 8 && r.waits <= 1, text(r))
        }
        for _ in 0..<40 where gone != nil { try await Task.sleep(for: .milliseconds(50)) }
        check("let go with its asset", gone == nil)
        let first = try await served()

        // the connection breaks for four seconds while the address runs out: it goes on by itself
        do {
            let asset = open("c")!.asset(filename: "film.mov")     // nothing of this one is here yet
            let item = AVPlayerItem(asset: asset)
            await item.seek(to: CMTime(seconds: 20, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            // in the middle of loading, however fast this Mac is: the picture needs 6 s of film, a third of that has come
            let outage = Task {
                while try await served().bytes - first.bytes < Int(rate * 2) { try await Task.sleep(for: .milliseconds(30)) }
                _ = try await tell("expire"); _ = try await tell("break/4")
            }
            let r = await play(item, to: 26, limit: 35)
            outage.cancel()
            let seen = try await served()
            check("the old address was refused", seen.refused > 0)
            check("goes on after a broken connection and a new address", r.reached >= 26, text(r))
        }
        try await Task.sleep(for: .milliseconds(300))

        // the rest as a whole file, given up once in between
        let target = try await { () async throws -> URL in
            let t = Task { try await open("c")!.complete() }
            try await Task.sleep(for: .milliseconds(400)); t.cancel()
            let given = await t.result
            if case .failure(let e) = given { check("can be given up", e is CancellationError) } else { print("INFO it was already complete") }
            return try await open("c")!.complete()
        }()
        check("the file is whole", try Data(contentsOf: target) == whole)
        let now = try await served()
        check("what was loaded is not loaded again", Double(now.bytes - first.bytes) < Double(whole.count) * 1.25, "\(first.bytes / 1_000_000) MB for the first part, \((now.bytes - first.bytes) / 1_000_000) MB after, \(now.refused) refused")
        _ = try await open("a")!.complete()
        check("nothing left over", ((try? FileManager.default.contentsOfDirectory(atPath: parts.path)) ?? []).isEmpty)

        // slow motion plays a composition made of the same asset
        do {
            let asset = open("b")!.asset(filename: "film.mov")
            let comp = AVMutableComposition(), t = try await asset.loadTracks(withMediaType: .video)[0]
            let track = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
            let d = CMTime(seconds: 4, preferredTimescale: 600)
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: d), of: t, at: .zero)
            track.scaleTimeRange(CMTimeRange(start: .zero, duration: d), toDuration: CMTime(seconds: 8, preferredTimescale: 600))
            let r = await play(AVPlayerItem(asset: comp), to: 3, limit: 15)
            check("slow motion", r.reached >= 3, text(r))
        }
        print(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")
        // exit runs no defer: the server and the films must not stay behind
        py.terminate(); try? FileManager.default.removeItem(at: dir)
        exit(failures == 0 ? 0 : 1)
    }
}

/// Same as Shared/AppGroup.swift (the app's version), kept here so the check builds without the app group code.
func safeFilename(_ raw: String, fallback: String = "file") -> String { raw }
