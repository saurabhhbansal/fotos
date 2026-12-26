#if DEBUG && targetEnvironment(simulator)
import Photos
import UIKit

/// Pictures of the app for the website: the real app with stock photos and the small Drime of the tests.
/// `SiteShotTests` asks for a step with a file; the app's own functions do it.
enum SiteShots {
    nonisolated static let active = ProcessInfo.processInfo.environment["HR_SITE_SHOTS"] == "1"
    nonisolated(unsafe) static var slow = true
    nonisolated(unsafe) static var guests: [String] = []
    static let dir = "/tmp/hr-site"
    static let family = "Family Weekend"
    static var users: [[String: Any]] {
        [["id": 1, "email": "me@example.com", "display_name": "Me", "owns_entry": true, "entry_permissions": ["edit": true]]]
            + guests.enumerated().map { ["id": 10 + $0.offset, "email": $0.element, "display_name": $0.element.prefix(while: { $0 != "@" }).capitalized,
                                         "owns_entry": false, "entry_permissions": ["edit": true, "view": true]] }
    }

    static func begin() {
        guard active else { return }
        let d = UserDefaults.standard
        d.set(true, forKey: "backup.consented"); d.set(false, forKey: "backup.enabled"); d.set(false, forKey: "backup.wifiOnly")
        do { try HiddenSelfTest.drime.start() } catch { say("drime: \(error)") }
        DrimeAPI.shared.useToken("test")
        Task { @MainActor in await listen(); }
        Task { @MainActor in _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite); PhotoIndex.shared.rebuild() }
        if ProcessInfo.processInfo.environment["HR_SHOW_TOUCHES"] == "1" { Task { @MainActor in TouchDots.on() } }
    }

    static func say(_ s: String) {
        let u = URL(fileURLWithPath: dir + "/log.txt")
        let old = (try? String(contentsOf: u, encoding: .utf8)) ?? ""
        try? (old + String(format: "%.2f ", Date().timeIntervalSince1970) + s + "\n").write(to: u, atomically: true, encoding: .utf8)
    }

    @MainActor private static func ids(_ names: [String]) -> [String] {
        names.compactMap { n in PhotoIndex.shared.items.values.first { ($0.filename ?? "").hasPrefix(n + ".") }?.asset.id }
    }

    /// The names of the files come a little after the photos
    @MainActor static func named() async {
        for _ in 0..<60 {
            let all = PhotoIndex.shared.items.values
            if all.count > 20, all.allSatisfy({ $0.filename != nil }) { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        say("names known: \(PhotoIndex.shared.items.values.filter { $0.filename != nil }.count) of \(PhotoIndex.shared.items.count)")
    }

    @MainActor static func listen() async {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        while true {
            for f in (try? FileManager.default.contentsOfDirectory(atPath: dir))?.filter({ $0.hasSuffix(".go") }) ?? [] {
                let name = String(f.dropLast(3)), args = ((try? String(contentsOfFile: "\(dir)/\(f)", encoding: .utf8)) ?? "").split(separator: " ").map(String.init)
                try? FileManager.default.removeItem(atPath: "\(dir)/\(f)")
                Task { @MainActor in
                    say("\(name) begins")
                    do { try await step(name, args) } catch { say("\(name): \(error)") }
                    say("\(name) ends")
                    FileManager.default.createFile(atPath: "\(dir)/\(name).done", contents: nil)
                }
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    /// What the photos on this iPhone take, as the files are
    static func usage() async -> Int64 {
        await Task.detached {
            var n: Int64 = 0
            PHAsset.fetchAssets(with: nil).enumerateObjects { a, _, _ in
                for r in PHAssetResource.assetResources(for: a) { n += (r.value(forKey: "fileSize") as? Int64) ?? 0 }
            }
            return n
        }.value
    }
    nonisolated(unsafe) static var agentIDs: [String] = []
    /// As an AI assistant does it: over the app's own MCP server
    @MainActor static func tool(_ name: String, _ arguments: [String: Any]) async throws -> String {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(AgentConfig.port)/mcp")!)
        r.httpMethod = "POST"; r.setValue("Bearer " + AgentCenter.shared.serverKey, forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type"); r.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]])
        var got: Data?
        for i in 0..<6 where got == nil {
            do { got = try await URLSession.shared.data(for: r).0 } catch { say("server \(AgentCenter.shared.server)"); if i == 5 { throw error }; try await Task.sleep(for: .seconds(1)) }
        }
        let d = got ?? Data()
        let j = try JSONSerialization.jsonObject(with: d) as? [String: Any], c = (j?["result"] as? [String: Any])?["content"] as? [[String: Any]]
        return c?.first?["text"] as? String ?? String(decoding: d, as: UTF8.self)
    }

    @MainActor static func step(_ name: String, _ args: [String]) async throws {
        switch name {
        case "backup":
            slow = true
            BackupEngine.shared.consent(true)
            Task { @MainActor in          // how many are left, for the counter beside the film
                var last = -1
                while slow { if let n = BackupEngine.shared.pending, n != last { last = n; say("left \(n)") }; try? await Task.sleep(for: .milliseconds(200)) }
            }
        case "backedup":
            slow = false
            for _ in 0..<240 {
                if !BackupEngine.shared.running, BackupEngine.shared.pending == 0 { break }
                try await Task.sleep(for: .milliseconds(500))
            }
            say("pending \(BackupEngine.shared.pending ?? -1), files \(HiddenSelfTest.drime.files.count), items \(PhotoIndex.shared.items.count)")
        case "storageopen": StorageFilm.on = true; StorageFilm.shared.open()
        case "storageapp": await StorageFilm.shared.change(toApp: true)
        case "storagesettings":
            await StorageFilm.shared.change(toApp: false)
            try await Task.sleep(for: .milliseconds(700)); say("drop"); StorageFilm.shared.drop(); try await Task.sleep(for: .seconds(2))
        case "family":
            await named()
            let lids = ids(args).compactMap { PhotoIndex.shared.item($0)?.localID }
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: family).addAssets(PHAsset.fetchAssets(withLocalIdentifiers: lids, options: nil))
            }
            PhotoIndex.shared.rebuild(); await PhotoIndex.shared.settled(); say("family \(lids.count)")
        case "fast": slow = false
        case "usage": say("usage \(await usage())")
        case "agentready":
            AgentCenter.shared.allowChanges = true
            AgentCenter.shared.setServer(true)
            try await Task.sleep(for: .seconds(2))
            for n in args {
                let t = try await tool("search_photos", ["text": n])
                if let r = t.range(of: #""id"\s*:\s*"[^"]+""#, options: .regularExpression) { agentIDs.append(String(t[r].split(separator: "\"").last ?? "")) }
            }
            say("agent has \(agentIDs.count) ids, server \(AgentCenter.shared.server)")
        case "agent":
            say("agent: " + (try await tool("create_album", ["name": "Dogs", "ids": agentIDs, "note": "All photos of your dogs"])).prefix(120))
        case "sharemore":
            guard let a = SharedAlbums.shared.albums.first(where: { $0.name == "Norway" }) else { say("no Norway"); return }
            for n in args { _ = await SharedAlbums.shared.add(ids([n]), to: a.id) { _ in }; say("added one") }
        case "hide":
            let r = await PrivateHide.hide(ids(args)); say("hide \(r)")
        case "share":
            let a = try await SharedAlbums.shared.create("Norway")
            _ = try await SharedAlbums.shared.invite("anna@example.com", canEdit: true, to: a)
            _ = try await SharedAlbums.shared.invite("milo@example.com", canEdit: true, to: a)
            let r = await SharedAlbums.shared.add(ids(args), to: a) { _ in }
            say("share \(r)")
            let b = try await SharedAlbums.shared.create("Garden")
            _ = await SharedAlbums.shared.add(ids(["IMG_2152", "IMG_2306", "IMG_2106"]), to: b) { _ in }
        case "favorites":
            await named()
            try await PHPhotoLibrary.shared().performChanges {
                let all = PHAsset.fetchAssets(with: .image, options: nil)
                var n = 0
                all.enumerateObjects { a, i, _ in if i % 5 == 0, n < 9 { PHAssetChangeRequest(for: a).isFavorite = true; n += 1 } }
            }
        case "albums":
            await named()
            for (title, names) in [("Iceland", ["IMG_2022", "IMG_2039", "IMG_2050"]), ("City", ["IMG_2067", "IMG_2249", "IMG_2057"])] {
                let lids = ids(names).compactMap { PhotoIndex.shared.item($0)?.localID }
                try await PHPhotoLibrary.shared().performChanges {
                    let r = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                    r.addAssets(PHAsset.fetchAssets(withLocalIdentifiers: lids, options: nil))
                }
            }
        default: say("unknown \(name)")
        }
    }
}

/// For films: every touch shows as a soft round dot
@MainActor enum TouchDots {
    private static var dots: [ObjectIdentifier: UIView] = [:]

    static func on() {
        guard let a = class_getInstanceMethod(UIWindow.self, #selector(UIWindow.sendEvent(_:))), let b = class_getInstanceMethod(UIWindow.self, #selector(UIWindow.siteSendEvent(_:))) else { return }
        method_exchangeImplementations(a, b)
    }
    static func show(_ e: UIEvent) {
        for t in e.allTouches ?? [] {
            // on the touched window itself: a window of its own would bring the clock back where the app hides it
            guard let base = t.window else { continue }
            let id = ObjectIdentifier(t), p = t.location(in: base)
            switch t.phase {
            case .began:
                let d = UIView(frame: CGRect(x: 0, y: 0, width: 46, height: 46))
                d.backgroundColor = UIColor(white: 0.55, alpha: 0.42); d.layer.cornerRadius = 23; d.layer.borderWidth = 1.5; d.layer.borderColor = UIColor(white: 1, alpha: 0.75).cgColor
                d.isUserInteractionEnabled = false; d.layer.zPosition = 100_000; d.center = p; d.alpha = 0; d.transform = CGAffineTransform(scaleX: 1.5, y: 1.5); base.addSubview(d); dots[id] = d
                UIView.animate(withDuration: 0.12) { d.alpha = 1; d.transform = .identity }
            case .moved, .stationary: dots[id]?.center = p
            default:
                guard let d = dots.removeValue(forKey: id) else { continue }
                UIView.animate(withDuration: 0.28, delay: 0.1) { d.alpha = 0; d.transform = CGAffineTransform(scaleX: 1.35, y: 1.35) } completion: { _ in d.removeFromSuperview() }
            }
        }
    }
}
extension UIWindow {
    @objc func siteSendEvent(_ e: UIEvent) { siteSendEvent(e); if e.type == .touches { TouchDots.show(e) } }
}
#endif
