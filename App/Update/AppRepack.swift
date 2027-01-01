#if !APPSTORE
import CryptoKit
import Foundation

/// The profile an app was signed with: for which app ID, devices and certificates, and until when.
struct SigningProfile {
    let data: Data
    let name: String
    let team: String?
    let until: Date
    let rights: [String: Any]
    let certificates: [Data]

    /// A signed message around a property list
    init?(_ d: Data) {
        guard let a = d.range(of: Data("<?xml".utf8)), let b = d.range(of: Data("</plist>".utf8), in: a.lowerBound..<d.endIndex),
              let p = (try? PropertyListSerialization.propertyList(from: Data(d[a.lowerBound..<b.upperBound]), format: nil)) as? [String: Any],
              let rights = p["Entitlements"] as? [String: Any], let until = p["ExpirationDate"] as? Date else { return nil }
        data = d; self.rights = rights; self.until = until
        name = p["Name"] as? String ?? ""; team = (p["TeamIdentifier"] as? [String])?.first
        certificates = p["DeveloperCertificates"] as? [Data] ?? []
    }

    /// Everything in `wanted` may be had with this profile. It names app ID, groups and the like with a * at the end for "anything".
    func allows(_ wanted: [String: Any]) -> Bool {
        func fits(_ s: String, _ rule: String) -> Bool { rule.hasSuffix("*") ? s.hasPrefix(rule.dropLast()) : s == rule }
        return wanted.allSatisfy { key, v in
            if let b = v as? Bool, !b { return true }
            switch (v, rights[key]) {
            case let (s as String, rule as String): return fits(s, rule)
            case let (s as String, rules as [String]): return rules.contains { fits(s, $0) }
            case let (all as [String], rule as String): return all.allSatisfy { fits($0, rule) }
            case let (all as [String], rules as [String]): return all.allSatisfy { s in rules.contains { fits(s, $0) } }
            case let (a as NSObject, b as NSObject): return a == b
            default: return false
            }
        }
    }
}

/// How the app on this iPhone is installed. It decides everything about an update: the same ID, the same rights and the same app group, or iOS
/// would refuse it, and what the app keeps could get lost.
struct InstalledApp {
    struct Part {
        let id: String
        let rights: CodeSign.Rights
        /// It has a copy of the profile of its own
        let hasProfile: Bool
        var wanted: [String: Any] { (try? PropertyListSerialization.propertyList(from: rights.xml, format: nil)) as? [String: Any] ?? [:] }
    }
    /// "" is the app, the others "PlugIns/….appex". A signer app may have left some out.
    let parts: [String: Part]
    /// `FotosID`: the ID it was built with, whatever the signer app made of it
    let appID: String
    let name: String
    let build: Int
    let profile: SigningProfile?
    /// Apple's certificates and the signer's, out of its own signature
    let certificates: [Data]
    /// Put there by AltStore or SideStore, which sign with an Apple Account and renew it themselves
    let fromStore: Bool

    var main: Part? { parts[""] }

    init?(_ app: URL) {
        func read(_ folder: URL) -> (info: [String: Any], part: Part, certificates: [Data])? {
            guard let info = (try? Data(contentsOf: folder.appendingPathComponent("Info.plist")))
                    .flatMap({ (try? PropertyListSerialization.propertyList(from: $0, format: nil)) as? [String: Any] }),
                  let id = info["CFBundleIdentifier"] as? String, let name = info["CFBundleExecutable"] as? String,
                  let d = try? Data(contentsOf: folder.appendingPathComponent(name), options: .alwaysMapped),
                  let p = try? CodeSign.Program(d), let rights = p.rights else { return nil }
            let own = FileManager.default.fileExists(atPath: folder.appendingPathComponent("embedded.mobileprovision").path)
            return (info, Part(id: id, rights: rights, hasProfile: own), p.certificates)
        }
        guard let m = read(app) else { return nil }
        var all = ["": m.part]
        let plugins = app.appendingPathComponent("PlugIns")
        for n in (try? FileManager.default.contentsOfDirectory(atPath: plugins.path)) ?? [] where n.hasSuffix(".appex") {
            guard let p = read(plugins.appendingPathComponent(n)) else { return nil }
            all["PlugIns/" + n] = p.part
        }
        // (trial only) nor may the 1.3 that replaces it: each part keeps to itself in the Keychain
        parts = all.mapValues { p in
            var w = p.wanted
            if let id = w["application-identifier"] as? String, w["keychain-access-groups"] != nil { w["keychain-access-groups"] = [id] }
            guard let xml = try? PropertyListSerialization.data(fromPropertyList: w, format: .xml, options: 0) else { return p }
            return Part(id: p.id, rights: .init(xml: xml, der: nil), hasProfile: p.hasProfile)
        }
        appID = m.info["FotosID"] as? String ?? "org.homeroll.drime"
        name = m.info["CFBundleDisplayName"] as? String ?? ""
        build = Int((m.info["CFBundleVersion"] as? String ?? "").split(separator: ".").first ?? "") ?? 0
        profile = (try? Data(contentsOf: app.appendingPathComponent("embedded.mobileprovision"))).flatMap(SigningProfile.init)
        certificates = m.certificates
        fromStore = m.info.keys.contains { $0.hasPrefix("ALT") }
    }
}

/// Makes the file iOS installs out of a release's own one: every file stays as it is, still compressed; only the Info.plists, the signatures and
/// the profile are new. Foundation only – scripts/check-update.swift compares the result with what Apple's `codesign` makes.
enum AppRepack {
    enum Problem: LocalizedError, Equatable {
        case notFotos, otherVersion, notNewer, newerSystem(String)
        case otherAccount, otherCertificate, certificateEnded, profileEnded, notAllowed, chain, unknown
        var errorDescription: String? {
            switch self {
            case .notFotos, .otherVersion: "The downloaded file isn’t the version it should be. Nothing was changed."
            case .notNewer: "This version is installed already."
            case .newerSystem(let v): "This version needs iOS \(v) or later."
            case .otherAccount: "This certificate belongs to another developer account than the one Fotos is installed with. iOS only takes updates from the same one."
            case .otherCertificate: "The certificate and the profile don’t belong together."
            case .certificateEnded: "This certificate has expired."
            case .profileEnded: "The profile Fotos is installed with has expired. Add the new one you got with your certificate."
            case .notAllowed: "This profile doesn’t allow everything Fotos is installed with, so an update could lose data."
            case .chain: "Apple’s part of the certificate could not be loaded. Check your connection and try again."
            case .unknown: "How Fotos is installed here can’t be read. Update it with your signer app."
            }
        }
    }

    /// May this certificate and profile update the installed app? Checked when they are added and again before every update.
    static func check(_ app: InstalledApp, _ certificate: Certificate, _ profile: SigningProfile?, now: Date = Date()) -> Problem? {
        guard app.main != nil else { return .unknown }
        guard certificate.until > now else { return .certificateEnded }
        guard let profile else { return .profileEnded }
        if let team = profile.team, let mine = Self.team(of: app), team != mine { return .otherAccount }
        guard profile.certificates.contains(certificate.data) else {
            // the profile in the app is the old one's: the account tells whether a new one helps
            if let u = certificate.unit, let mine = Self.team(of: app), u != mine { return .otherAccount }
            return .otherCertificate
        }
        guard profile.until > now else { return .profileEnded }
        return app.parts.values.allSatisfy { profile.allows($0.wanted) } ? nil : .notAllowed
    }
    /// From the rights, or from the profile for a signature that doesn't name it
    static func team(of app: InstalledApp) -> String? {
        app.main?.wanted["com.apple.developer.team-identifier"] as? String ?? app.profile?.team
    }

    /// `version`, `releaseID`: what the file must say about itself. `system`: this iPhone's
    static func make(from file: URL, for app: InstalledApp, profile: SigningProfile, signer: CodeSign.Signer, version: String,
                     releaseID: String = "org.homeroll.drime", system: OperatingSystemVersion, to target: URL, now: Date = Date(),
                     progress: (Double) -> Void = { _ in }) throws {
        let zip = try ZipFile(file)
        guard let any = zip.entries.first(where: { $0.name.hasPrefix("Payload/") && $0.name.hasSuffix(".app/Info.plist") && $0.name.split(separator: "/").count == 3 })
        else { throw Problem.notFotos }
        let root = String(any.name.dropLast("Info.plist".count))
        guard let main = app.main, let about = plist(try zip.read(any)) else { throw Problem.notFotos }

        // Is it what was asked for?
        guard about["CFBundleIdentifier"] as? String == releaseID, about["FotosID"] as? String ?? releaseID == releaseID else { throw Problem.notFotos }
        let beta = about["FotosBeta"] as? String ?? ""
        guard let said = AppVersion((about["CFBundleShortVersionString"] as? String ?? "") + (beta.isEmpty ? "" : "-beta." + beta)), said == AppVersion(version) else { throw Problem.otherVersion }
        guard let build = Int(about["CFBundleVersion"] as? String ?? ""), build > app.build else { throw Problem.notNewer }
        let least = about["MinimumOSVersion"] as? String ?? "", n = least.split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]
        guard [system.majorVersion, system.minorVersion, system.patchVersion].lexicographicallyPrecedes(Array(n.prefix(3))) == false else { throw Problem.newerSystem(least) }

        // The app and what stands in it, each signed for itself, the app last
        var folders: [String] = []
        for e in zip.entries where e.name.hasPrefix(root + "PlugIns/") && e.name.hasSuffix(".appex/Info.plist") {
            folders.append(String(e.name.dropFirst(root.count).dropLast("/Info.plist".count)))
        }
        var parts = app.parts, left = Set<String>()
        for f in folders where parts[f] == nil {
            // Left out by the signer app, or new in this version? One that left some out leaves out all.
            if let p = try added(f, zip, root, releaseID, app, main, profile) { parts[f] = p } else { left.insert(f) }
        }
        func stays(_ path: String) -> Bool { !left.contains { path.hasPrefix($0 + "/") } }

        let programs = try Set(([""] + folders).map { f -> String in
            let at = f.isEmpty ? "" : f + "/"
            guard let e = zip.entry(root + at + "Info.plist"), let n = plist(try zip.read(e))?["CFBundleExecutable"] as? String else { throw Problem.notFotos }
            return at + n
        })
        let files = zip.entries.filter { $0.name.hasPrefix(root) && !$0.isFolder && stays(String($0.name.dropFirst(root.count))) }
        let total = Double(max(1, files.reduce(0) { $0 + $1.size }))
        var sums: [String: CodeSign.Sums] = [:], read = 0
        for e in files {
            try Task.checkCancellation()
            var one = Insecure.SHA1(), two = SHA256(), start = Data()
            try autoreleasepool {
                try zip.read(e) { one.update(bufferPointer: $0); two.update(bufferPointer: $0); if start.count < 4 { start.append(contentsOf: $0.prefix(4 - start.count)) } }
            }
            let path = String(e.name.dropFirst(root.count))
            // a program this doesn't know how to sign: iOS would refuse the whole app
            if CodeSign.Program.isOne(start), !programs.contains(path) { throw CodeSign.Problem.program }
            sums[path] = .init(sha1: Data(one.finalize()), sha256: Data(two.finalize()))
            read += e.size
            progress(0.7 * Double(read) / total)
        }

        var changed: [String: Data] = [:]
        func put(_ path: String, _ d: Data) {
            changed[path] = d
            sums[path] = .init(sha1: Data(Insecure.SHA1.hash(data: d)), sha256: Data(SHA256.hash(data: d)))
        }
        for f in folders.filter(stays).sorted() + [""] {
            let at = f.isEmpty ? "" : f + "/"
            func old(_ name: String) throws -> Data {
                guard let e = zip.entry(root + at + name) else { throw Problem.notFotos }
                return try zip.read(e)
            }
            guard let part = parts[f], var info = plist(try old("Info.plist")), let program = info["CFBundleExecutable"] as? String else { throw Problem.notFotos }
            info = Self.info(info, id: part.id, from: releaseID, to: app.appID)
            if f.isEmpty, !app.name.isEmpty { info["CFBundleDisplayName"] = app.name }
            let d = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            put(at + "Info.plist", d)
            if part.hasProfile || f.isEmpty { put(at + "embedded.mobileprovision", profile.data) }
            let mine = sums.filter { $0.key.hasPrefix(at) }
            let list = try CodeSign.resources(Dictionary(uniqueKeysWithValues: mine.map { (String($0.key.dropFirst(at.count)), $0.value) }), program: program,
                                              before: old("_CodeSignature/CodeResources"))
            put(at + "_CodeSignature/CodeResources", list)
            put(at + program, try CodeSign.sign(CodeSign.Program(old(program)), identifier: part.id, info: d, resources: list, rights: part.rights, by: signer, at: now))
            progress(f.isEmpty ? 0.85 : 0.75)
        }

        let out = try ZipFile.Writer(target)
        do {
            for e in zip.entries where e.name.hasPrefix("Payload/") {
                try Task.checkCancellation()
                let path = e.name.hasPrefix(root) ? String(e.name.dropFirst(root.count)) : ""
                guard stays(path), !left.contains(where: { path == $0 + "/" }) else { continue }
                if let d = changed.removeValue(forKey: path) { try out.add(e.name, d, mode: e.attributes >> 16, time: e.time) } else { try autoreleasepool { try out.copy(e, from: zip) } }
            }
            for (path, d) in changed.sorted(by: { $0.key < $1.key }) { try out.add(root + path, d) }
            try out.finish()
        } catch { out.cancel(); try? FileManager.default.removeItem(at: target); throw error }
        progress(1)
    }

    /// An extension that the installed version doesn't have yet: signed like one that it has, under an ID of its own
    private static func added(_ folder: String, _ zip: ZipFile, _ root: String, _ releaseID: String, _ app: InstalledApp, _ main: InstalledApp.Part,
                              _ profile: SigningProfile) throws -> InstalledApp.Part? {
        guard let like = app.parts.filter({ !$0.key.isEmpty }).sorted(by: { $0.key < $1.key }).first?.value,
              let e = zip.entry(root + folder + "/Info.plist"), let id = plist(try zip.read(e))?["CFBundleIdentifier"] as? String, id.hasPrefix(releaseID + ".") else { return nil }
        let mine = main.id + id.dropFirst(releaseID.count)
        var rights = like.wanted
        if let s = rights["application-identifier"] as? String, s.hasSuffix("." + like.id) { rights["application-identifier"] = s.dropLast(like.id.count) + mine }
        guard profile.allows(rights) else { return nil }
        let xml = try PropertyListSerialization.data(fromPropertyList: rights, format: .xml, options: 0)
        return .init(id: mine, rights: .init(xml: xml, der: nil), hasProfile: like.hasProfile)
    }

    /// The Info.plist of the same code built for another of the two app IDs (`FOTOS_ID` in project.yml stands only there), under the ID it is installed with
    static func info(_ release: [String: Any], id: String, from: String, to: String) -> [String: Any] {
        var d = release
        if from != to {
            func turned(_ v: Any) -> Any {
                switch v {
                case let s as String: return s == from ? to : s.hasPrefix(from + ".") ? to + s.dropFirst(from.count) : s
                case let a as [Any]: return a.map(turned)
                case let m as [String: Any]: return m.mapValues(turned)
                default: return v
                }
            }
            // some names of tasks are the old ID for both, so these get the new ones beside them; the two apps look for each other by both
            for (k, v) in release where k != "LSApplicationQueriesSchemes" && k != "UTExportedTypeDeclarations" && k != "CFBundleURLTypes" {
                if k == "BGTaskSchedulerPermittedIdentifiers", let a = v as? [String], let b = turned(v) as? [String] { d[k] = a + b.filter { !a.contains($0) } } else { d[k] = turned(v) }
            }
            if let types = release["CFBundleURLTypes"] as? [[String: Any]] {
                d["CFBundleURLTypes"] = types.map { t in var t = t; if let s = t["CFBundleURLSchemes"] { t["CFBundleURLSchemes"] = turned(s) }; return t }
            }
        }
        d["CFBundleIdentifier"] = id
        return d
    }
    private static func plist(_ d: Data) -> [String: Any]? { (try? PropertyListSerialization.propertyList(from: d, format: nil)) as? [String: Any] }
}
#endif
