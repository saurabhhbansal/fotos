#if !APPSTORE
import CryptoKit
import Foundation

/// Apple's signature of an app, made on the iPhone: what `codesign` writes, from Apple's published format (cs_blobs.h, TN3125, TN3126) and
/// compared with `codesign` byte for byte by scripts/check-update.swift. Only what Fotos needs: one processor (arm64), flat bundles.
/// Foundation and CryptoKit only.
enum CodeSign {
    enum Problem: LocalizedError, Equatable {
        case program, certificate
        var errorDescription: String? {
            switch self {
            case .program: "The update isn’t built as expected, so it can’t be signed here."
            case .certificate: "This certificate can’t be read."
            }
        }
    }

    /// Who signs. `chain`: the certificate itself first, then Apple's that stand above it
    struct Signer {
        let chain: [Data]
        /// PKCS #1 v1.5 (or ECDSA) with SHA-256 over the message
        let sign: (Data) throws -> Data
        var elliptic = false
        /// Not in the signature for certificates that are not Apple's (tests)
        var team: String?
    }

    struct Rights { var xml: Data; var der: Data? }

    // MARK: The program

    struct Program {
        fileprivate let data: Data
        fileprivate let text: (offset: UInt64, size: UInt64)
        /// Places of the load commands, and where the signature lies
        fileprivate let linkedit: Int, command: Int
        fileprivate let start: Int, length: Int

        static func isOne(_ d: Data) -> Bool { [0xfeed_facf, 0xfeed_face, 0xbeba_feca, 0xbfba_feca].contains(d.le32(0)) }

        init(_ d: Data) throws {
            guard d.count > 32, d.le32(0) == 0xfeed_facf, d.le32(4) == 0x0100_000c else { throw Problem.program }
            var at = 32, text: (UInt64, UInt64)?, edit: Int?, sign: Int?
            for _ in 0..<Int(d.le32(16)) {
                let kind = d.le32(at), size = Int(d.le32(at + 4))
                guard size >= 8, at + size <= d.count else { throw Problem.program }
                if kind == 0x19 {
                    let name = String(decoding: d.part(at + 8, 16).prefix { $0 != 0 }, as: UTF8.self)
                    if name == "__TEXT" { text = (d.le64(at + 40), d.le64(at + 48)) }
                    if name == "__LINKEDIT" { edit = at }
                }
                if kind == 0x1d { sign = at }
                if kind == 0x2c, d.le32(at + 16) != 0 { throw Problem.program }     // encrypted by the App Store
                at += size
            }
            guard let text, let edit, let sign else { throw Problem.program }
            data = d; self.text = text; linkedit = edit; command = sign
            start = Int(d.le32(sign + 8)); length = Int(d.le32(sign + 12))
            guard start > at, start % 16 == 0, start + length <= d.count, d.le64(edit + 40) < UInt64(start) else { throw Problem.program }
        }

        /// The parts of the signature it has: 0 the list of checksums, 5 the rights, 7 the same as DER, 0x10000 Apple's word for the certificate
        var signature: [UInt32: Data] {
            let s = data.part(start, length)
            guard s.be32(0) == 0xfade_0cc0 else { return [:] }
            var out: [UInt32: Data] = [:]
            for i in 0..<min(Int(s.be32(8)), 32) {
                let at = Int(s.be32(16 + 8 * i)), size = Int(s.be32(at + 4))
                if size >= 8, at + size <= s.count { out[s.be32(12 + 8 * i)] = Data(s.part(at, size)) }
            }
            return out
        }
        var rights: Rights? { signature[5].map { Rights(xml: Data($0.dropFirst(8)), der: signature[7].map { Data($0.dropFirst(8)) }) } }
        /// The certificates in the signature
        var certificates: [Data] { signature[0x10000].map { Certificate.all(inMessage: Data($0.dropFirst(8))) } ?? [] }
    }

    /// The program with a new signature. `info`, `resources`: its Info.plist and CodeResources as they will be
    static func sign(_ p: Program, identifier: String, info: Data, resources: Data, rights: Rights, by signer: Signer, at now: Date = Date()) throws -> Data {
        guard let own = signer.chain.first.flatMap(Certificate.init) else { throw Problem.certificate }
        let wanted = (try? PropertyListSerialization.propertyList(from: rights.xml, format: nil)) as? [String: Any] ?? [:]
        let requirements = Self.requirements(identifier, own.name)
        let xml = blob(0xfade_7171, rights.xml), der = blob(0xfade_7172, rights.der ?? Self.der(wanted))

        // Its length is known before its content: the program names the length of its signature, and the signature covers the program.
        let special = 7, pages = (p.start + 16_383) / 16_384
        let team = signer.team.map { Data($0.utf8) + [0] } ?? Data(), name = Data(identifier.utf8) + [0]
        let list = 88 + name.count + team.count + (special + pages) * 32
        let word = try message(for: Data(count: 32), by: signer, own, now).count + 8
        let length = (12 + 5 * 8 + list + requirements.count + xml.count + der.count + word + (signer.elliptic ? 16 : 0) + 15) / 16 * 16

        var code = Data(p.data.part(0, p.start))
        func set<T: FixedWidthInteger>(_ v: T, at i: Int) { code.replaceSubrange(i..<i + MemoryLayout<T>.size, with: withUnsafeBytes(of: v.littleEndian) { Data($0) }) }
        set(UInt32(length), at: p.command + 12)
        let size = UInt64(p.start + length) - p.data.le64(p.linkedit + 40)
        set(size, at: p.linkedit + 48)
        set((size + 16_383) / 16_384 * 16_384, at: p.linkedit + 32)

        var cd = Data(capacity: list)
        cd.be(UInt32(0xfade_0c02)); cd.be(UInt32(list)); cd.be(UInt32(0x20400)); cd.be(UInt32(0))
        cd.be(UInt32(list - pages * 32)); cd.be(UInt32(88)); cd.be(UInt32(special)); cd.be(UInt32(pages)); cd.be(UInt32(p.start))
        cd.append(contentsOf: [32, 2, 0, 14]); cd.be(UInt32(0)); cd.be(UInt32(0))
        cd.be(UInt32(team.isEmpty ? 0 : 88 + name.count)); cd.be(UInt32(0)); cd.be(UInt64(0))
        // the main program of a bundle (1); one that may be debugged may also map unsigned pages (16)
        cd.be(p.text.offset); cd.be(p.text.size); cd.be(UInt64(1 | (wanted["get-task-allow"] as? Bool == true ? 16 : 0)))
        cd.append(name); cd.append(team)
        func sum(_ d: Data) -> Data { Data(SHA256.hash(data: d)) }
        for d in [sum(der), Data(count: 32), sum(xml), Data(count: 32), sum(resources), sum(requirements), sum(info)] { cd.append(d) }
        for i in 0..<pages { cd.append(sum(code.part(i * 16_384, min(16_384, p.start - i * 16_384)))) }
        guard cd.count == list else { throw Problem.program }

        let parts: [(UInt32, Data)] = [(0, cd), (2, requirements), (5, xml), (7, der), (0x10000, blob(0xfade_0b01, try message(for: cd, by: signer, own, now)))]
        var all = Data(), at = 12 + 8 * parts.count
        all.be(UInt32(0xfade_0cc0)); all.be(UInt32(at + parts.reduce(0) { $0 + $1.1.count })); all.be(UInt32(parts.count))
        for (slot, d) in parts { all.be(slot); all.be(UInt32(at)); at += d.count }
        for (_, d) in parts { all.append(d) }
        // (an ECDSA signature is now and then a byte or two longer or shorter than the one before)
        guard all.count <= length else { throw Problem.program }
        all.append(Data(count: length - all.count))
        return code + all
    }

    private static func blob(_ magic: UInt32, _ d: Data) -> Data { var b = Data(); b.be(magic); b.be(UInt32(d.count + 8)); b.append(d); return b }

    /// identifier "…" and anchor apple generic and certificate leaf[subject.CN] = "…" and certificate 1[field.1.2.840.113635.100.6.2.1]
    static func requirements(_ identifier: String, _ name: String) -> Data {
        var e = Data()
        func text(_ d: Data) { e.be(UInt32(d.count)); e.append(d); e.append(Data(count: (4 - d.count % 4) % 4)) }
        func op(_ n: UInt32) { e.be(n) }
        // ((identifier and anchor) and leaf) and the one above it
        op(1); op(6); op(6); op(6); op(2); text(Data(identifier.utf8)); op(15)
        op(11); op(0); text(Data("subject.CN".utf8)); op(1); text(Data(name.utf8))
        op(14); op(1); text(DER.oid("1.2.840.113635.100.6.2.1").dropFirst(2)); op(0)
        let one = blob(0xfade_0c00, e)
        var all = Data(); all.be(UInt32(0xfade_0c01)); all.be(UInt32(20 + one.count)); all.be(UInt32(1)); all.be(UInt32(3)); all.be(UInt32(20))
        return all + one
    }

    /// The rights once more as DER, as iOS 15 and later read them
    static func der(_ rights: [String: Any]) -> Data {
        func value(_ v: Any) -> Data {
            switch v {
            case let s as String: return DER.tlv(0x0c, Data(s.utf8))
            case let n as NSNumber where String(cString: n.objCType) == "c": return DER.tlv(0x01, Data([n.boolValue ? 0xff : 0]))
            case let n as NSNumber: return DER.int(n.intValue)
            case let a as [Any]: return DER.tlv(0x30, a.reduce(Data()) { $0 + value($1) })
            case let d as [String: Any]: return pairs(d)
            default: return DER.tlv(0x0c, Data())
            }
        }
        func pairs(_ d: [String: Any]) -> Data {
            DER.tlv(0xb0, d.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
                .reduce(Data()) { $0 + DER.tlv(0x30, DER.tlv(0x0c, Data($1.key.utf8)) + value($1.value)) })
        }
        return DER.tlv(0x70, DER.int(1) + pairs(rights))
    }

    /// The signature itself (CMS, RFC 5652) over the list of checksums, which is not in it
    private static func message(for list: Data, by signer: Signer, _ own: Certificate, _ now: Date) throws -> Data {
        let hash = Data(SHA256.hash(data: list)), none = DER.tlv(0x05, Data())
        let sha = DER.tlv(0x30, DER.oid("2.16.840.1.101.3.4.2.1") + none)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["cdhashes": [hash.prefix(20)]], format: .xml, options: 0)
        func says(_ id: String, _ v: Data) -> Data { DER.tlv(0x30, DER.oid(id) + DER.tlv(0x31, v)) }
        // a SET in DER is sorted
        let about = [says("1.2.840.113549.1.9.3", DER.oid("1.2.840.113549.1.7.1")), says("1.2.840.113549.1.9.5", DER.time(now)),
                     says("1.2.840.113549.1.9.4", DER.tlv(0x04, hash)), says("1.2.840.113635.100.9.1", DER.tlv(0x04, plist)),
                     says("1.2.840.113635.100.9.2", DER.tlv(0x30, DER.oid("2.16.840.1.101.3.4.2.1") + DER.tlv(0x04, hash)))]
            .sorted { $0.lexicographicallyPrecedes($1) }.reduce(Data(), +)
        let signature = try signer.sign(DER.tlv(0x31, about))
        let how = signer.elliptic ? DER.tlv(0x30, DER.oid("1.2.840.10045.4.3.2")) : DER.tlv(0x30, DER.oid("1.2.840.113549.1.1.1") + none)
        let one = DER.tlv(0x30, DER.int(1) + DER.tlv(0x30, own.issuer + own.serial) + sha + DER.tlv(0xa0, about) + how + DER.tlv(0x04, signature))
        let signed = DER.tlv(0x30, DER.int(1) + DER.tlv(0x31, sha) + DER.tlv(0x30, DER.oid("1.2.840.113549.1.7.1"))
                             + DER.tlv(0xa0, signer.chain.reduce(Data(), +)) + DER.tlv(0x31, one))
        return DER.tlv(0x30, DER.oid("1.2.840.113549.1.7.2") + DER.tlv(0xa0, signed))
    }

    // MARK: The other files

    struct Sums: Equatable { let sha1: Data, sha256: Data }

    /// `_CodeSignature/CodeResources`: the checksums of every file beside the program. `files`: paths inside the bundle; `before`: the release's own
    /// list, whose rules stay as Apple's `codesign` wrote them.
    static func resources(_ files: [String: Sums], program: String, before: Data) throws -> Data {
        guard var list = (try? PropertyListSerialization.propertyList(from: before, format: nil)) as? [String: Any],
              list["rules"] != nil, list["rules2"] != nil else { throw Problem.program }
        var one: [String: Any] = [:], two: [String: Any] = [:]
        for (path, s) in files where path != program && !path.hasPrefix("_CodeSignature/") {
            let folders = path.split(separator: "/").dropLast(), translated = folders.contains { $0.hasSuffix(".lproj") } && folders.first != "Base.lproj"
            if translated, path.hasSuffix("/locversion.plist") { continue }
            one[path] = translated ? ["hash": s.sha1, "optional": true] : s.sha1
            if path == "Info.plist" || path == "PkgInfo" || path == ".DS_Store" || path.hasSuffix("/.DS_Store") { continue }
            two[path] = translated ? ["hash2": s.sha256, "optional": true] : ["hash2": s.sha256]
        }
        list["files"] = one; list["files2"] = two
        return try PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0)
    }
}

/// What is needed from an X.509 certificate
struct Certificate: Equatable {
    let data: Data
    /// As they stand in it
    let issuer: Data, serial: Data, subject: Data
    /// "Apple Development: …"
    let name: String
    /// The team's ID
    let unit: String?
    let until: Date

    init?(_ d: Data) {
        guard let all = DER.read(d)?.first, all.tag == 0x30, let parts = DER.read(all.body), var t = parts.first.flatMap({ DER.read($0.body) }) else { return nil }
        if t.first?.tag == 0xa0 { t.removeFirst() }
        guard t.count >= 6, t[0].tag == 0x02, let times = DER.read(t[3].body), times.count == 2, let end = DER.date(times[1]) else { return nil }
        data = all.whole; serial = t[0].whole; issuer = t[2].whole; subject = t[4].whole; until = end
        var said: [Data: String] = [:]
        for set in DER.read(t[4].body) ?? [] {
            for pair in DER.read(set.body) ?? [] {
                if let p = DER.read(pair.body), p.count == 2 { said[p[0].whole] = String(decoding: p[1].body, as: UTF8.self) }
            }
        }
        name = said[DER.oid("2.5.4.3")] ?? ""; unit = said[DER.oid("2.5.4.11")]
    }

    /// The certificates that came with a CMS message
    static func all(inMessage d: Data) -> [Data] {
        guard let info = DER.read(d)?.first.flatMap({ DER.read($0.body) }), info.count == 2, let signed = DER.read(info[1].body)?.first,
              let parts = DER.read(signed.body), let set = parts.first(where: { $0.tag == 0xa0 }) else { return [] }
        return (DER.read(set.body) ?? []).filter { $0.tag == 0x30 }.map(\.whole)
    }

    /// Itself and those above it, out of `others`. nil: one is missing (the last one signed itself)
    func chain(_ others: [Data]) -> [Data]? {
        let all = others.compactMap(Certificate.init)
        var out = [self]
        while let last = out.last, last.issuer != last.subject {
            guard out.count < 6, let above = all.first(where: { $0.subject == last.issuer }) else { return nil }
            out.append(above)
        }
        return out.map(\.data)
    }
}

enum DER {
    struct Node { let tag: UInt8; let body: Data; let whole: Data }

    static func tlv(_ tag: UInt8, _ body: Data) -> Data {
        var out = Data([tag])
        if body.count < 128 { out.append(UInt8(body.count)) } else {
            let n = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0.drop { $0 == 0 }) }
            out.append(0x80 | UInt8(n.count)); out.append(n)
        }
        out.append(body)
        return out
    }
    static func int(_ v: Int) -> Data {
        var b = withUnsafeBytes(of: Int64(v).bigEndian) { [UInt8]($0) }
        while b.count > 1, b[0] == 0 && b[1] < 128 || b[0] == 255 && b[1] >= 128 { b.removeFirst() }
        return tlv(0x02, Data(b))
    }
    static func oid(_ s: String) -> Data {
        let n = s.split(separator: ".").compactMap { UInt64($0) }
        var out = Data()
        for v in [n[0] * 40 + n[1]] + n.dropFirst(2) {
            var b = [UInt8(v & 127)], r = v >> 7
            while r > 0 { b.insert(UInt8(r & 127) | 128, at: 0); r >>= 7 }
            out.append(contentsOf: b)
        }
        return tlv(0x06, out)
    }
    private static func format(_ s: String) -> DateFormatter {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT: 0); f.dateFormat = s; return f
    }
    static func time(_ d: Date) -> Data { tlv(0x17, Data(format("yyMMddHHmmss'Z'").string(from: d).utf8)) }
    static func date(_ n: Node) -> Date? {
        var s = String(decoding: n.body, as: UTF8.self)
        // two digits: up to 2049
        if n.tag == 0x17 { s = ((Int(s.prefix(2)) ?? 0) < 50 ? "20" : "19") + s }
        return format("yyyyMMddHHmmss'Z'").date(from: s)
    }
    /// What stands one after the other in `d`. nil: not DER. Apple's `codesign` writes some lengths as "until the end mark" (BER): those are read as well.
    static func read(_ d: Data) -> [Node]? { read(d, from: 0, open: false, depth: 0)?.nodes }

    private static func read(_ d: Data, from: Int, open: Bool, depth: Int) -> (nodes: [Node], end: Int)? {
        guard depth < 24 else { return nil }
        var out: [Node] = [], at = from
        while at < d.count {
            guard at + 2 <= d.count else { return nil }
            let tag = d[d.startIndex + at], first = Int(d[d.startIndex + at + 1])
            if open, tag == 0, first == 0 { return (out, at + 2) }
            if first == 0x80 {
                guard let inside = read(d, from: at + 2, open: true, depth: depth + 1) else { return nil }
                out.append(Node(tag: tag, body: Data(d.part(at + 2, inside.end - at - 4)), whole: Data(d.part(at, inside.end - at))))
                at = inside.end
                continue
            }
            var size = first, head = 2
            if first > 128 {
                let n = first & 127
                guard (1...4).contains(n), at + 2 + n <= d.count else { return nil }
                size = d.part(at + 2, n).reduce(0) { $0 << 8 | Int($1) }; head = 2 + n
            }
            guard at + head + size <= d.count else { return nil }
            out.append(Node(tag: tag, body: Data(d.part(at + head, size)), whole: Data(d.part(at, head + size))))
            at += head + size
        }
        return open ? nil : (out, at)
    }
}
#endif
