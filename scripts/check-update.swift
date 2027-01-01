import CryptoKit
import Foundation
import Security

// An update that the app signs itself (App/Update), run by check-update.sh
nonisolated(unsafe) var failed = 0
func check(_ ok: Bool, _ what: String) { if !ok { failed += 1; print("FAILED:", what) } }

@main enum Check {
    static func main() throws {
        setbuf(stdout, nil)
        let a = CommandLine.arguments
        switch a.dropFirst().first {
        case "make": try make(a[2], a[3], a[4], a[5])
        case "same": try same(a[2], a[3])
        case "split": try split(a[2])
        default: try rules()
        }
        print(failed == 0 ? "Update (\(a.dropFirst().first ?? "")): ok" : "Update: \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }

    static func data(_ n: String) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: n)) }

    static func rules() throws {
        // A file in a file
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("check-\(UUID()).zip"), v = u.appendingPathExtension("2")
        defer { try? FileManager.default.removeItem(at: u); try? FileManager.default.removeItem(at: v) }
        let big = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 7) })
        let w = try ZipFile.Writer(u)
        try w.add("Payload/ä.bin", big); try w.add("Payload/none", Data()); try w.add("Payload/run", Data("x".utf8), mode: 0o100755); try w.finish()
        let z = try ZipFile(u)
        check(z.entries.map(\.name) == ["Payload/ä.bin", "Payload/none", "Payload/run"], "names")
        check(try z.read(z.entries[0]) == big && z.read(z.entries[1]).isEmpty, "contents")
        check(z.entries[2].attributes >> 16 == 0o100755, "a program stays one")
        let w2 = try ZipFile.Writer(v); for e in z.entries { try w2.copy(e, from: z) }; try w2.finish()
        check(try ZipFile(v).read(ZipFile(v).entries[0]) == big, "passed on")
        var bad = try Data(contentsOf: u); bad[100] ^= 1
        let broken = try ZipFile(data: bad)
        check((try? broken.read(broken.entries[0])) == nil, "a changed byte is noticed")
        check((try? ZipFile(data: big)) == nil && (try? ZipFile(data: Data())) == nil, "no ZIP")
        for name in ["../x", "a/../../x", "/x", "a\\b"] {
            let w = try ZipFile.Writer(v); try w.add(name, Data("x".utf8)); try w.finish()
            check((try? ZipFile(v)) == nil, "a way out: \(name)")
        }
        let w3 = try ZipFile.Writer(v); try w3.add("link", Data("/etc".utf8), mode: 0o120777); try w3.finish()
        check((try? ZipFile(v)) == nil, "a link")

        // DER
        check(DER.int(128) == Data([2, 2, 0, 128]) && DER.int(1) == Data([2, 1, 1]) && DER.int(-1) == Data([2, 1, 255]), "numbers")
        check(DER.oid("1.2.840.113635.100.6.2.1") == Data([6, 10, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x63, 0x64, 6, 2, 1]), "object IDs")
        check(DER.read(Data([0x30, 5, 1])) == nil && DER.read(Data([0x30, 0x85, 1, 1, 1, 1, 1])) == nil, "cut off")
        let open = DER.read(Data([0x30, 0x80, 2, 1, 7, 0x30, 0x80, 4, 1, 9, 0, 0, 0, 0, 2, 1, 1]))
        check(open?.count == 2 && open?[0].body == Data([2, 1, 7, 0x30, 0x80, 4, 1, 9, 0, 0]) && open?[1].whole == Data([2, 1, 1]), "lengths left open")
        check(DER.read(Data([0x30, 0x80, 2, 1, 7])) == nil, "never closed")
        // what codesign made of the rights of Fotos 1.2
        let apple = "704a020101b04530430c25636f6d2e6170706c652e73656375726974792e6170706c69636174696f6e2d67726f757073301a0c1867726f75702e6f72672e686f6d65726f6c6c2e6472696d65"
        check(CodeSign.der(["com.apple.security.application-groups": ["group.org.homeroll.drime"]]).map { String(format: "%02x", $0) }.joined() == apple, "rights as DER")

        // The other app ID: what project.yml makes of it
        func info(_ id: String) -> [String: Any] {
            ["CFBundleIdentifier": id, "FotosID": id, "CFBundleName": "Fotos", "BGTaskSchedulerPermittedIdentifiers": ["org.homeroll.drime.backup", id + ".work", id + ".*"],
             "LSApplicationQueriesSchemes": ["org.homeroll.drime", "dev.saurabhbansal.fotos"], "CFBundleURLTypes": [["CFBundleURLName": "org.homeroll.drime", "CFBundleURLSchemes": ["fotos", id]]],
             "CFBundleDocumentTypes": [["LSItemContentTypes": [id + ".move"]]], "UTExportedTypeDeclarations": [["UTTypeIdentifier": "dev.saurabhbansal.fotos.move"]]]
        }
        let old = "org.homeroll.drime", new = "dev.saurabhbansal.fotos"
        var turned = AppRepack.info(info(old), id: new, from: old, to: new), want = info(new)
        let tasks = turned.removeValue(forKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? [], wanted = want.removeValue(forKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        check(NSDictionary(dictionary: turned).isEqual(to: want), "the Info.plist for the other app ID")
        check(Set(wanted).isSubset(of: tasks), "its background tasks")
        check(NSDictionary(dictionary: AppRepack.info(info(old), id: old, from: old, to: old)).isEqual(to: info(old)), "nothing to turn")

        // What iOS asks the app for
        func ask(_ s: String) -> InstallReply { InstallReply(s, path: "/k/Fotos.ipa", size: 1000) }
        check(ask("GET /k/Fotos.ipa HTTP/1.1\r\nHost: x").range == 0..<1000 && ask("GET /k/Fotos.ipa HTTP/1.1").status == 200, "all of it")
        check(ask("GET /k/Fotos.ipa HTTP/1.1\r\nRange: bytes=10-19").range == 10..<20 && ask("GET /k/Fotos.ipa HTTP/1.1\r\nrange: bytes=10-").range == 10..<1000, "a part")
        check(ask("GET /k/Fotos.ipa HTTP/1.1\r\nRange: bytes=-5").range == 995..<1000 && ask("GET /k/Fotos.ipa HTTP/1.1\r\nRange: bytes=1000-").status == 416, "the end")
        check(ask("GET /x/Fotos.ipa HTTP/1.1").status == 404 && ask("POST /k/Fotos.ipa HTTP/1.1").status == 405 && ask("").status == 405, "nothing else")
        check(InstallReply.whole([500..<1000, 0..<500], 1000) && !InstallReply.whole([0..<400, 500..<1000], 1000) && !InstallReply.whole([], 1000), "everything was fetched")
    }

    static func signer(team: String?) throws -> CodeSign.Signer {
        let k = SecKeyCreateWithData(try data("leaf-key.der") as CFData, [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary, nil)!
        let chain = Certificate(try data("leaf.der"))!.chain([try data("root.der"), try data("mid.der")])!
        return .init(chain: chain, sign: { SecKeyCreateSignature(k, .rsaSignatureMessagePKCS1v15SHA256, $0 as CFData, nil)! as Data }, team: team)
    }

    static func make(_ ipa: String, _ installed: String, _ version: String, _ to: String) throws {
        guard let app = InstalledApp(URL(fileURLWithPath: installed)) else { check(false, "the installed app can't be read"); return }
        guard app.profile != nil else { check(false, "its profile can't be read"); return }
        let leaf = Certificate(try data("leaf.der"))!
        check(app.main?.id == "com.example.signed" && app.build == 1 && app.name == "My Fotos" && !app.fromStore && app.parts.count > 1, "how it is installed")
        check(leaf.name.hasPrefix("Apple Development: Fotos Check") && leaf.unit == "TESTTEAM01" && leaf.until > Date(), "the certificate")
        check(app.certificates.contains(leaf.data), "the certificates in the app's signature")
        check(leaf.chain([]) == nil, "one is missing")
        let profile = app.profile!
        check(AppRepack.check(app, leaf, profile) == nil, "fits: \(String(describing: AppRepack.check(app, leaf, profile)))")
        check(AppRepack.check(app, Certificate(try data("mid.der"))!, profile) == .otherCertificate, "a certificate the profile doesn't know")
        check(AppRepack.check(app, leaf, profile, now: Date().addingTimeInterval(15 * 86_400)) == .profileEnded, "the profile ran out")
        check(AppRepack.check(app, leaf, profile, now: Date().addingTimeInterval(40 * 86_400)) == .certificateEnded, "the certificate ran out")
        check(AppRepack.check(app, leaf, nil) == .profileEnded, "no profile")
        func other(_ change: (inout [String: Any]) -> Void) throws -> SigningProfile {
            let d = profile.data, a = d.range(of: Data("<?xml".utf8))!, b = d.range(of: Data("</plist>".utf8))!
            var p = try PropertyListSerialization.propertyList(from: Data(d[a.lowerBound..<b.upperBound]), format: nil) as! [String: Any]
            change(&p)
            return SigningProfile(try PropertyListSerialization.data(fromPropertyList: p, format: .xml, options: 0))!
        }
        check(AppRepack.check(app, leaf, try other { $0["TeamIdentifier"] = ["OTHERTEAM1"] }) == .otherAccount, "another account")
        func rights(_ p: inout [String: Any], _ k: String, _ v: Any) { var e = p["Entitlements"] as! [String: Any]; e[k] = v; p["Entitlements"] = e }
        check(AppRepack.check(app, leaf, try other { rights(&$0, "application-identifier", "TESTTEAM01.com.example.signed") }) == .notAllowed, "a profile without the extension")
        check(AppRepack.check(app, leaf, try other { rights(&$0, "com.apple.security.application-groups", ["group.other"]) }) == .notAllowed, "a profile without the group")

        let here = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0), file = URL(fileURLWithPath: ipa), target = URL(fileURLWithPath: to)
        func problem(_ version: String, _ system: OperatingSystemVersion = here, release: String = "org.homeroll.drime") -> String {
            do { try AppRepack.make(from: file, for: app, profile: profile, signer: try signer(team: nil), version: version, releaseID: release, system: system, to: target); return "none" } catch { return "\(error)" }
        }
        check(problem("9.9") == "otherVersion", "another version than the one that was asked for")
        check(problem(version, .init(majorVersion: 18, minorVersion: 7, patchVersion: 0)).hasPrefix("newerSystem"), "an iPhone that is too old")
        check(problem(version, release: "com.example.other") == "notFotos", "another app")
        check(!FileManager.default.fileExists(atPath: to), "nothing is left of it")
        let began = Date()
        try AppRepack.make(from: file, for: app, profile: profile, signer: try signer(team: nil), version: version, system: here, to: target)
        print("signed in \(String(format: "%.1f", Date().timeIntervalSince(began))) s")
        // the real one names the account as well
        let d = try CodeSign.sign(CodeSign.Program(try data(installed + "/Fotos")), identifier: "a.b", info: Data(), resources: Data(), rights: app.main!.rights, by: try signer(team: "TESTTEAM01"))
        check(try CodeSign.Program(d).signature[0]!.range(of: Data("a.b\0TESTTEAM01\0".utf8)) != nil, "the account in the signature")
    }

    static func parts(_ app: String) throws -> [(String, String)] {
        try [""].map { ($0, "Fotos") } + FileManager.default.contentsOfDirectory(atPath: app + "/PlugIns").sorted().map { ("PlugIns/\($0)/", String($0.dropLast(6))) }
    }
    /// Ours beside Apple's, part by part
    static func same(_ ours: String, _ apples: String) throws {
        for (folder, program) in try parts(ours) {
            let a = try CodeSign.Program(try data("\(ours)/\(folder)\(program)")).signature, b = try CodeSign.Program(try data("\(apples)/\(folder)\(program)")).signature
            for slot in [UInt32(2), 5, 7] { check(a[slot] == b[slot], "\(program), part \(slot): \(a[slot]?.base64EncodedString() ?? "-") | \(b[slot]?.base64EncodedString() ?? "-")") }
            func list(_ p: String) throws -> NSDictionary { NSDictionary(dictionary: try PropertyListSerialization.propertyList(from: try data("\(p)/\(folder)_CodeSignature/CodeResources"), format: nil) as! [String: Any]) }
            let one = try list(ours), two = try list(apples)
            // (an app's list holds the programs of its parts, whose signatures differ in the time)
            func own(_ v: Any?) -> NSDictionary { NSDictionary(dictionary: (v as! [String: Any]).filter { !$0.key.hasPrefix("PlugIns/") }) }
            for k in ["files", "files2", "rules", "rules2"] { check(own(one[k]).isEqual(own(two[k])), "\(program), \(k) in CodeResources") }
            // The list of checksums. The first page names the length of the signature, for which codesign leaves more room than is needed, and the
            // lines of CodeResources may be set differently: what is in both was compared above, and check-update.sh has codesign look at ours.
            check(heads(a[0]!) == heads(b[0]!), "\(program), head of the list: \(hex(heads(a[0]!))) | \(hex(heads(b[0]!)))")
            check(a[0]!.count == b[0]!.count, "\(program), number of checksums")
            let first = Int(a[0]!.be32(16)) - 7 * 32, other = (0..<(a[0]!.count - first) / 32).filter { a[0]!.part(first + $0 * 32, 32) != b[0]!.part(first + $0 * 32, 32) }
            check(Set(other).isSubset(of: [4, 7]), "\(program), checksums that differ: \(other)")
        }
    }
    static func heads(_ cd: Data) -> Data { Data(cd.prefix(Int(cd.be32(16)) - 7 * 32)) }
    static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    static func split(_ bundle: String) throws {
        let info = try PropertyListSerialization.propertyList(from: try data(bundle + "/Info.plist"), format: nil) as! [String: Any]
        let p = try CodeSign.Program(try data(bundle + "/" + (info["CFBundleExecutable"] as! String))), s = p.signature
        try Data(s[0x10000]!.dropFirst(8)).write(to: URL(fileURLWithPath: "part.cms")); try s[0]!.write(to: URL(fileURLWithPath: "part.list"))
        check(p.certificates.count == 3, "the certificates are in it")
    }
}
