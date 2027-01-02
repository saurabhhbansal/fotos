import LocalAuthentication
import Photos
import UIKit

func say(_ s: String) { print("PROBE " + s); fflush(stdout) }

func picture(_ n: Int) -> Data {
    UIGraphicsImageRenderer(size: .init(width: 300, height: 200)).jpegData(withCompressionQuality: 0.8) { c in
        UIColor(hue: CGFloat(n % 10) / 10, saturation: 1, brightness: 1, alpha: 1).setFill(); c.fill(.init(x: 0, y: 0, width: 300, height: 200))
        ("\(n)" as NSString).draw(at: .init(x: 50, y: 50))
    }
}
final class Box: @unchecked Sendable { var lid = "" }

func make(_ n: Int) async throws -> String {
    let b = Box()
    try await PHPhotoLibrary.shared().performChanges {
        let r = PHAssetCreationRequest.forAsset()
        r.addResource(with: .photo, data: picture(n), options: nil)
        b.lid = r.placeholderForCreatedAsset!.localIdentifier
    }
    return b.lid
}
func options(_ hidden: Bool) -> PHFetchOptions { let o = PHFetchOptions(); o.includeHiddenAssets = hidden; o.includeAllBurstAssets = true; return o }
func find(_ lid: String) -> PHAsset? { PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: options(true)).firstObject }

func history(_ token: PHPersistentChangeToken, _ lid: String) -> String {
    do {
        var out: [String] = []
        for c in try PHPhotoLibrary.shared().fetchPersistentChanges(since: token) {
            do {
                let d = try c.changeDetails(for: .asset)
                if d.insertedLocalIdentifiers.contains(lid) { out.append("inserted") }
                if d.updatedLocalIdentifiers.contains(lid) { out.append("updated") }
                if d.deletedLocalIdentifiers.contains(lid) { out.append("DELETED") }
            } catch { out.append("details error \((error as NSError).code)") }
        }
        return out.isEmpty ? "nothing" : out.joined(separator: ", ")
    } catch { return "error \(error)" }
}
func setHidden(_ a: PHAsset, _ on: Bool) async throws { try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).isHidden = on } }

func dump(_ name: String) {
    guard let c: AnyClass = NSClassFromString(name) else { say("no class \(name)"); return }
    for (kind, cls) in [("-", c), ("+", object_getClass(c)!)] {
        var n: UInt32 = 0
        guard let l = class_copyMethodList(cls, &n) else { continue }
        for i in 0..<Int(n) {
            let s = NSStringFromSelector(method_getName(l[i])), low = s.lowercased()
            if low.contains("privacy") || low.contains("hidden") || low.contains("locked") || low.contains("authenticat") { say("  \(kind)[\(name) \(s)]") }
        }
    }
}

func run() async {
    do {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        say("access \(status.rawValue), iOS \(UIDevice.current.systemVersion), lock: \(LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)), biometric: \(LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil))")
        let d = UserDefaults.standard
        // what an earlier launch left: seen with the state the phone is in now
        if let lid = d.string(forKey: "lid"), let t = d.data(forKey: "token"), let token = try NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: t) {
            say("earlier photo, hidden: visible \(find(lid) != nil), history since before hiding: \(history(token, lid))")
        }
        let lid = try await make(Int.random(in: 1...9999))
        guard let a = find(lid) else { say("not made"); return }
        let before = PHPhotoLibrary.shared().currentChangeToken
        try await setHidden(a, true)
        try await Task.sleep(for: .seconds(3))
        say("just hidden: visible \(find(lid) != nil), in the plain list \(PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: options(false)).count), history: \(history(before, lid))")
        d.set(lid, forKey: "lid"); d.set(try NSKeyedArchiver.archivedData(withRootObject: before, requiringSecureCoding: true), forKey: "token")
        let lid2 = try await make(5), b = find(lid2)!, t2 = PHPhotoLibrary.shared().currentChangeToken
        try await setHidden(b, true); try await Task.sleep(for: .seconds(1))
        if let c = find(lid2) { try await setHidden(c, false); try await Task.sleep(for: .seconds(1)) }
        say("hidden and shown again: visible \(find(lid2) != nil), history: \(history(t2, lid2))")
        for n in ["PHPhotoLibrary", "PHFetchOptions", "PHPersistentChange", "PHPersistentObjectChangeDetails", "PHQuery", "PLPhotoLibrary", "PLPrivacy", "PHContentPrivacy", "PLContentPrivacy"] { dump(n) }
        var n: UInt32 = 0
        if let l = objc_copyClassNamesForImage(class_getImageName(PHPhotoLibrary.self)!, &n) {
            for i in 0..<Int(n) { let s = String(cString: l[i]), low = s.lowercased(); if low.contains("privacy") || low.contains("hidden") { say("  class \(s)"); dump(s) } }
        }
    } catch { say("error \(error)") }
    say("END"); exit(0)
}

final class App: UIResponder, UIApplicationDelegate {
    func application(_ a: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool { Task { await run() }; return true }
}
UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(App.self))
