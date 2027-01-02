#if DEBUG && targetEnvironment(simulator)
import ImageIO
import Photos
import SQLite3
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Hiding, unhiding, freeing and the shared hidden list with the real photo library of a simulator and a Drime of its own
/// (`FakeDrime`). Started by `SyncedHiddenTests`, which also answers the questions of iOS ("Delete", "Don't Allow").
@MainActor
enum HiddenSelfTest {
    nonisolated static let active = ProcessInfo.processInfo.environment["HR_TEST_HIDDEN"] == "1"
    nonisolated static let result = "/tmp/hr-hidden.json"
    nonisolated static let drime = FakeDrime()
    static var passed: [String] = [], failed: [String] = []
    static var step = ""
    /// What the UI test should answer to iOS now
    static var answer = "Delete"

    /// Before anything else of the app runs
    nonisolated static func begin() {
        guard active else { return }
        try? FileManager.default.removeItem(atPath: result)
        // a second try gets another Drime: nothing may be left of what the first one settled with its own
        let d = UserDefaults.standard
        if d.integer(forKey: "test.photos") > 0 {
            let old = ["backup.", "hidden.", "gallery.", "devices."], kept = ["devices.id", "devices.inKeychain"]
            for k in d.dictionaryRepresentation().keys where old.contains(where: k.hasPrefix) && !kept.contains(k) { d.removeObject(forKey: k) }
        }
        do { try drime.start() } catch { Log.note("fake drime: \(error)") }
        DrimeAPI.shared.useToken("test")
        DrimeAPI.shared.isSharedCopy = nil
    }

    struct Page: View {
        var body: some View { Text(verbatim: "Self-test").accessibilityIdentifier("selftest").task { await HiddenSelfTest.run() } }
    }

    static func write(done: Bool = false) {
        let j: [String: Any] = ["done": done, "step": step, "answer": answer, "passed": passed, "failed": failed]
        if let d = try? JSONSerialization.data(withJSONObject: j) { try? d.write(to: URL(fileURLWithPath: result), options: .atomic) }
    }
    static func expect(_ ok: Bool, _ what: String) {
        if ok { passed.append("\(step): \(what)") } else { failed.append("\(step): \(what)"); Log.note("self-test failed: \(step): \(what) – last calls: \(drime.calls.joined(separator: " | "))") }
        write()
    }
    static func begin(_ s: String) { step = s; answer = "Delete"; Log.note("self-test: \(s)"); write() }
    /// Answers the next question of iOS with "Don't Allow"
    static func decline() { answer = "Don’t Allow"; write() }

    // MARK: Helpers

    /// The question of iOS is gone and the app is in front again. Before that, uploads go through iOS' background
    /// transfer, which an unsigned app in a simulator does not have.
    static func active() async {
        for _ in 0..<50 where UIApplication.shared.applicationState != .active { try? await Task.sleep(for: .milliseconds(100)) }
    }
    static func hide(_ ids: [String]) async -> PrivateHide.Report { await active(); return await PrivateHide.hide(ids) }
    static func finishPending() async -> PrivateHide.Report { await active(); return await PrivateHide.finishPending() }

    static var index: PhotoIndex { .shared }
    static var ledger: Ledger { .shared }
    static var count = 0

    static func picture(_ n: Int, _ text: String = "") -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 900)).image { c in
            UIColor(hue: CGFloat(n % 24) / 24, saturation: 0.8, brightness: 0.8, alpha: 1).setFill()
            c.fill(CGRect(x: 0, y: 0, width: 1200, height: 900))
            ("Test \(n) \(text)" as NSString).draw(at: CGPoint(x: 80, y: 80), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 160)])
        }.jpegData(compressionQuality: 0.9)!
    }

    static func asset(_ lid: String) -> PHAsset? {
        PhotoParts.photo(lid)
    }
    static func inPhotos(_ lid: String) -> Bool { asset(lid) != nil }

    /// A new photo in the simulator's library, known to the app. Returns its localIdentifier.
    static func photo(named name: String? = nil) async -> String {
        await active()
        count += 1
        let data = picture(count), n = count
        let box = Box()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let r = PHAssetCreationRequest.forAsset()
                let o = PHAssetResourceCreationOptions()
                o.originalFilename = name ?? "HIDE_\(n).JPG"
                r.addResource(with: .photo, data: data, options: o)
                r.creationDate = Date(timeIntervalSince1970: 1_500_000_000 + Double(n) * 86_400)
                box.lid = r.placeholderForCreatedAsset?.localIdentifier
            }
        } catch { expect(false, "test photo made: \(error.localizedDescription)") }
        let lid = box.lid ?? ""
        for _ in 0..<20 where !inPhotos(lid) { try? await Task.sleep(for: .milliseconds(200)) }
        await index.linkCopies()
        return lid
    }
    /// The bytes Photos holds for the original
    static func bytes(_ lid: String) async -> Data {
        guard let a = asset(lid), let res = PHAssetResource.assetResources(for: a).first(where: { $0.type == .photo }) else { return Data() }
        let box = Received()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            PHAssetResourceManager.default().requestData(for: res, options: nil) { box.data.append($0) } completionHandler: { _ in c.resume() }
        }
        return box.data
    }
    private final class Received: @unchecked Sendable { var data = Data() }
    static func backUp(_ lids: [String]) async {
        await active()
        let done = await BackupEngine.shared.backUpNow(lids)
        expect(done.count == lids.count, "backed up: \(done.count) of \(lids.count)")
    }
    final class Box: @unchecked Sendable { var lid: String? }

    static func id(_ lid: String) -> String { index.id(forLocal: lid) ?? ledger.record(local: lid)?.assetID ?? "?" }
    static func hidden(_ id: String) -> Bool { index.item(id)?.asset.isHidden == true }
    /// In the library, where everybody sees it
    static func shown(_ id: String) -> Bool { index.months.values.contains { $0.contains(id) } }

    static func list() async throws {
        if BackupEngine.shared.deviceFolder.isEmpty { BackupEngine.shared.deviceFolder = "Test iPhone"; Devices.shared.picked() }
        try await look()
    }
    static func look() async throws {
        try await DrimeLayout.shared.prepare()
        try await BackupEngine.shared.reconcileIfDue(force: true)
        await index.linkCopies()
    }
    /// As after a reinstall: the app knows nothing, Photos and Drime are as they were.
    static func reinstall() async {
        ledger.reset()
        for id in ledger.extras.keys { ledger.updateExtra(id) { $0 = ItemExtra() } }
        BackupEngine.shared.invalidateListing()
        DrimeLayout.shared.reset()
        await index.linkCopies()
    }

    static var lists: [FakeDrime.File] { drime.files.filter { HiddenListFile.matches($0.name) && !$0.trashed } }
    static func manifest() -> HiddenManifest? { lists.last.flatMap { HiddenManifest.read($0.data) } }
    static func camera() -> Int64? { drime.files.first { $0.folder && $0.name == BackupEngine.cameraUploads }?.id }
    static func writeList(_ m: HiddenManifest, at: Double = Date().timeIntervalSince1970) {
        drime.add(HiddenListFile.name, (try? JSONEncoder().encode(m)) ?? Data(), mime: "application/json", in: camera(), modified: Int64(at * 1000))
    }
    /// What the other iPhone on the same account does: reads the list, changes one photo, writes a copy of its own.
    static func otherPhone(_ entry: Int64, hidden on: Bool, at: Double = Date().timeIntervalSince1970) {
        var m = manifest() ?? HiddenManifest()
        var marks = (m.marks ?? []).filter { $0.e != entry }
        marks.append(HiddenMark(e: entry, s: drime.file(entry)?.sha, h: on, t: at))
        m.marks = marks
        m.entries = marks.filter(\.h).map(\.e).sorted()
        m.hashes = marks.filter(\.h).compactMap(\.s).sorted()
        writeList(m)
    }

    // MARK: The test

    static func run() async {
        guard passed.isEmpty, failed.isEmpty else { return }
        // a second try finds the photos of the first one still in the simulator: these get other names, days and pictures
        count = UserDefaults.standard.integer(forKey: "test.photos")
        UserDefaults.standard.set(count + 500, forKey: "test.photos")
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        BackupEngine.browses = false
        BackupEngine.shared.consent(false)   // nothing is sent but what the test asks for
        BackupEngine.shared.wifiOnly = false
        OptimizeStorage.shared.auto = false
        Devices.pause = 0
        drime.add(BackupEngine.cameraUploads, Data(), mime: "", in: nil, folder: true)     // the app makes it with the first upload only
        await reinstall()
        do {
            try await list()
            if let n = ProcessInfo.processInfo.environment["HR_TEST_HIDDEN_MANY"].flatMap(Int.init) {
                await crowd(n)
                return write(done: true)
            }
            await browseOnly()
            memories()
            await hideAndBack()
            await declined()
            await many()
            await noAnswer()
            hdr()
            await hdrLive()
            await duplicated()
            await autoThenDone()
            await missingInDrime()
            try await sameNames()
            try await folderInTrash()
            try await deletedInDrime()
            await unreachable()
            await interrupted()
            await unhideWithEdit()
            try await editedAgain()
            await copiesOfHidden()
            await freeUp()
            try await saveToDevice()
            try await otherForms()
            await outOfSight()
            await missingEdit()
            try await backAndForth()
            try await burstsAndRAWThatStay()
            try await deleteAndRecover()
            try await deletionsCutOff()
            await freeUpCutOff()
            try await twoPhones()
            try await afterReinstall()
            try await restoreOriginals()
            try await otherFolder()
            try await severalDevices()
            try await galleryDeletions()
            try await correctedDates()
            await cleanPictures()
            try await androidNotes()
            try await moving()
        } catch { expect(false, "stopped: \(error.localizedDescription)") }
        write(done: true)
    }

    /// A memory that is open while one of its photos leaves the library, and one that is saved
    static func memories() {
        begin("Memories")
        let all = Array(index.items.values.map(\.asset).filter { $0.isImage && !$0.isHidden }.sorted { ($0.date, $0.id) < ($1.date, $1.id) }.prefix(5))
        guard all.count == 5 else { return expect(false, "five photos to begin with: \(all.count)") }
        let m = Memory(id: "album-test", title: "Test", subtitle: "", assets: all, key: all[0], date: Date())
        expect(MemoryCenter.current(m) == m, "nothing changed: the same memory")
        // (put back before anybody else runs)
        ledger.updateExtra(all[0].id) { $0.hidden = true }
        let four = MemoryCenter.current(m)
        ledger.updateExtra(all[1].id) { $0.hidden = true }; ledger.updateExtra(all[2].id) { $0.hidden = true }
        let two = MemoryCenter.current(m)
        for a in all.prefix(3) { ledger.updateExtra(a.id) { $0.hidden = nil } }
        expect(four?.assets == Array(all.dropFirst()) && four?.key.id != all[0].id, "what is no longer shown is out at once, also as the picture")
        expect(two == nil, "too little is left to play")
        let gone = Asset(id: "gone", isImage: true, isFavorite: false, date: all[0].date, ratio: 1, durationMs: nil, livePhotoVideoId: nil, city: nil, country: nil)
        expect(MemoryCenter.current(Memory(id: "album-test", title: "", subtitle: "", assets: [gone] + all, key: gone, date: Date()))?.assets == all, "nor what was deleted")

        // 40 screenshots: none of them is among "the best"
        let shots = (0..<40).map { n in
            Asset(id: "shot-\(n)", isImage: true, isFavorite: false, date: Date(timeIntervalSince1970: 1_600_000_000 + Double(n) * 60), ratio: 0.462, durationMs: nil,
                  livePhotoVideoId: nil, city: nil, country: nil)
        }
        expect(MemoryEngine.curate(shots, max: 30).isEmpty && MemoryEngine.best(shots, max: 30).count == 30, "a memory of screenshots plays them")
        // two photos within a minute: saved both, and both are there after the next start
        let near = (0..<6).map { n in
            Asset(id: "near-\(n)", isImage: true, isFavorite: false, date: Date(timeIntervalSince1970: 1_600_000_000 + Double(n) * 30), ratio: 1.33, durationMs: nil,
                  livePhotoVideoId: nil, city: nil, country: nil)
        }
        for (name, list) in [("screenshots", shots), ("photos close together", near)] {
            var p = MemoryPrefs()
            p.custom = [.init(id: "custom-test", title: "Test", ids: list.map(\.id), created: Date())]
            p.order["custom-test"] = list.map(\.id)
            let built = MemoryEngine.build(all: [], own: list, server: [], prefs: p).first { $0.id == "custom-test" }
            expect(built?.assets.map(\.id) == list.map(\.id), "saved with \(name): all of them come back, \(built?.assets.count ?? 0) of \(list.count)")
        }
    }

    /// Backup off, as on an iPad: the photos of the iPhone show, nothing of this device is sent
    static func browseOnly() async {
        begin("Browse only")
        let a = await photo(), before = drime.files.count
        count += 1
        let e = drime.add("FROM_IPHONE.JPG", picture(count), mime: "image/jpeg", in: camera()).id
        BackupEngine.browses = true
        BackupEngine.shared.browse()
        try? await Task.sleep(for: .seconds(2))
        expect(!shown(PhotoIndex.cloudID(e)), "not asked again a moment later")
        BackupEngine.shared.browse(now: true)
        for _ in 0..<60 where !shown(PhotoIndex.cloudID(e)) { try? await Task.sleep(for: .milliseconds(250)) }
        BackupEngine.browses = false
        expect(shown(PhotoIndex.cloudID(e)), "the other device's photo is in the library")
        expect(shown(id(a)) && inPhotos(a), "next to this device's own")
        expect(drime.files.count == before + 1 && ledger.record(local: a) == nil, "nothing was uploaded")
    }

    static func hideAndBack() async {
        begin("Hide")
        let a = await photo(), i = id(a)
        expect(shown(i), "a new photo is in the library")
        let original = await bytes(a)
        let r = await hide([i])
        expect(r.removed == 1 && r.waiting == 0, "removed from Photos: \(r)")
        expect(!inPhotos(a), "no longer in Photos")
        expect(hidden(i) && !shown(i), "in Hidden, not in the library")
        guard let rec = ledger.record(asset: i) else { expect(false, "still known"); return }
        expect(rec.freed && rec.standIn == nil, "noted, no compressed copy")
        ImageCache.shared.forgetShown()
        expect(OfflineStore.shared.has(.thumbnail, i) && OfflineStore.shared.has(.preview, i), "its pictures are on the iPhone, also after the next start")
        expect(!original.isEmpty && drime.file(rec.entryID)?.data == original, "Drime holds the same bytes")
        await HiddenSync.sync()
        expect(manifest()?.entries.contains(rec.entryID) == true, "in Drime's list")
        expect(lists.count == 1, "one list file: \(lists.count)")
        // and back
        let u = await PrivateHide.unhide([i])
        expect(u.restored == 1, "back in Photos: \(u)")
        expect(shown(i) && !hidden(i), "in the library again")
        let back = index.item(i)?.localID ?? ""
        expect(inPhotos(back), "a photo in Photos")
        await HiddenSync.sync()
        expect(manifest()?.entries.contains(rec.entryID) == false, "off the list")
        expect(manifest()?.marks?.first { $0.e == rec.entryID }?.h == false, "the list says it was shown again")
    }

    static func declined() async {
        begin("Question declined")
        let a = await photo(), i = id(a)
        decline()
        let r = await hide([i])
        expect(r.removed == 0 && r.waiting == 1, "waiting: \(r)")
        expect(inPhotos(a) && hidden(i) && !shown(i), "stays in Photos, hidden here")
        await index.linkCopies()
        expect(ledger.record(local: a)?.freed == false, "not taken for removed: \(String(describing: ledger.record(local: a)?.freed))")
        answer = "Delete"; write()
        let again = await finishPending()
        expect(again.removed == 1 && !inPhotos(a), "removed the next time Hidden opens: \(again)")
        expect(hidden(i), "still in Hidden")
    }

    private static var busy = false
    /// A lot at once leaves in parts; what was not removed goes on by itself, unless iOS was told "Don't Allow"
    static func many() async {
        begin("Many at once")
        let batch = PrivateHide.batch, large = PrivateHide.large
        PrivateHide.batch = 4; PrivateHide.large = 5
        defer { PrivateHide.batch = batch; PrivateHide.large = large }
        var lids: [String] = []
        for _ in 0..<9 { lids.append(await photo()) }
        let ids = lids.map(id)
        await backUp(Array(lids.prefix(6)))
        func there() -> Int { lids.filter(inPhotos).count }
        var flagged = 0
        busy = false
        await active()
        let r = await PrivateHide.hide(ids) { flagged = $0; Task { busy = PrivateHide.Progress.shared.total == 9 } }
        expect(flagged == 9 && busy, "all hidden at once, then shows how far it is: \(flagged) \(busy)")
        expect(r.removed == 9 && r.waiting == 0 && there() == 0, "all left Photos: \(r), \(there()) there")
        expect(ids.allSatisfy { hidden($0) && !shown($0) }, "all in Hidden")
        expect(!PrivateHide.Progress.shared.running && PrivateHide.Progress.shared.waiting == 0, "nothing left to do")

        lids = []
        for _ in 0..<6 { lids.append(await photo()) }
        await backUp(lids)
        drime.refuse = "verify-integrity"
        let w = await hide(lids.map(id))
        expect(w.removed == 0 && w.waiting == 6 && there() == 6, "no proof, nothing removed: \(w)")
        expect(PrivateHide.Progress.shared.waiting == 6, "Hidden says so")
        drime.refuse = nil
        await PrivateHide.resume()
        expect(there() == 6, "not over and over")
        let left = PrivateHide.leftovers()
        expect(left.count == 1 && left.first?.ids.count == 6 && left.first?.reason != HideTrouble.held.text, "and why: \(left.map { "\($0.ids.count) \($0.reason)" })")
        PrivateHide.lastRun = nil
        let asked = drime.asked("verify-integrity")
        await active(); await PrivateHide.resume()
        expect(there() == 6 && drime.asked("verify-integrity") == asked && PrivateHide.Progress.shared.waiting == 6, "nor at the next start, when they just failed")
        let again = PrivateHide.retryAfter
        PrivateHide.retryAfter = 0
        defer { PrivateHide.retryAfter = again }
        PrivateHide.lastRun = nil
        decline()
        await active(); await PrivateHide.resume()
        expect(there() == 6, "asked by itself, declined")
        answer = "Delete"; write()
        PrivateHide.lastRun = nil
        await active(); await PrivateHide.resume()
        expect(there() == 6, "not asked again by itself")
        let s = await finishPending()
        expect(s.removed == 6 && there() == 0, "removed when Hidden opens: \(s)")
    }

    /// The original of an HDR photo is read for the viewer, also a large one
    static func hdr() {
        begin("HDR")
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB), let bright = CIColor(red: 4, green: 4, blue: 4, colorSpace: space),
              let p3 = CGColorSpace(name: CGColorSpace.displayP3) else { expect(false, "colours"); return }
        for width in [600, 5_000] {
            let frame = CGRect(x: 0, y: 0, width: width, height: 400), half = CGRect(x: 0, y: 0, width: width / 2, height: 400)
            let sdr = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: half).composited(over: CIImage(color: .gray).cropped(to: frame))
            let hdr = CIImage(color: bright).cropped(to: half).composited(over: CIImage(color: .gray).cropped(to: frame))
            guard let d = CIContext().jpegRepresentation(of: sdr, colorSpace: p3, options: [.hdrImage: hdr]) else { expect(false, "an HDR photo is made"); continue }
            // the simulator never applies a gain map: that the photo is bright is checked on macOS (scripts/check-hdr.swift)
            let img = OriginalImages.decode(d, hdr: true)?.cgImage
            expect(img?.width == min(width, 4096), "\(width) px: read in the size of the screen (\(img?.width ?? 0))")
            expect(OriginalImages.decode(d, hdr: false)?.isHighDynamicRange == false, "\(width) px: not when it isn't wanted")
        }
    }

    /// An edited Live Photo keeps the brightness of its still picture and its motion. The simulator cannot read a gain map, so the shine is given.
    static func hdrLive() async {
        begin("HDR Live Photo")
        let motion = UUID().uuidString, d = day(), k = count
        let clip = await movie(motion) ?? Data(), data = jpeg(k, maker: ["17": motion])
        guard let lid = await make([[(.photo, data, "HDR_\(k).JPG"), (.pairedVideo, clip, "HDR_\(k).MOV")]], date: d).first, let a = asset(lid),
              let input = await PhotoEdits.input(a), let base = CIImage(data: data, options: [.applyOrientationProperty: true]) else { expect(false, "a Live Photo is made"); return }
        var s = EditState(); s.values[.exposure] = 0.2
        let r = EditRenderer(), look = s, shine = HDRShine(map: HDRShine.picture([1, 0, 1, 0], 2, 2), peak: 3)
        do {
            try await PhotoEdits.commit([try await PhotoEdits.live(a, id: a.localIdentifier, input, state: s, still: { r.liveStill($0, base, look, disparity: nil, original: data, shine: shine) }) { r.apply($0, look) }])
        } catch { expect(false, "saved: \((error as NSError).domain) \((error as NSError).code)"); return }
        guard let now = asset(lid) else { expect(false, "still there"); return }
        let res = PHAssetResource.assetResources(for: now)
        expect(now.mediaSubtypes.contains(.photoLive) && res.contains { $0.type == .fullSizePairedVideo }, "still a Live Photo, with edited motion")
        guard let f = res.first(where: { $0.type == .fullSizePhoto }) else { expect(false, "the edited still picture"); return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hdr-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        try? await PHAssetResourceManager.default().writeData(for: f, toFile: url, options: nil)
        expect(CGImageSourceCreateWithURL(url as CFURL, nil).map(HDRPhoto.hasGainMap) == true, "it is an HDR photo")
        let again = await PhotoEdits.input(now)
        expect(again?.state == s, "opens with its settings")
    }

    /// "Duplicate" gives a second photo with everything the first one shows, and with a file of its own.
    static func duplicated() async {
        begin("Duplicate")
        func drawn(_ type: UTType, frames: Int, _ n: Int) -> Data? {
            let out = NSMutableData()
            guard let d = CGImageDestinationCreateWithData(out, type.identifier as CFString, frames, nil) else { return nil }
            for i in 0..<frames {
                let f = UIGraphicsImageRendererFormat(); f.opaque = false; f.scale = 1
                let img = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 200), format: f).image { c in
                    UIColor(hue: CGFloat((n + i * 7) % 24) / 24, saturation: 1, brightness: 1, alpha: 1).setFill()
                    c.fill(CGRect(x: 20 + i * 40, y: 20, width: 120, height: 120))
                }
                guard let c = img.cgImage else { return nil }
                CGImageDestinationAddImage(d, c, type == .gif ? [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.2]] as CFDictionary : nil)
            }
            return CGImageDestinationFinalize(d) ? out as Data : nil
        }
        func look(_ d: Data) -> String {
            guard let s = CGImageSourceCreateWithData(d as CFData, nil) else { return "no picture" }
            let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] ?? [:]
            return "\(CGImageSourceGetType(s) as String? ?? "?") \(CGImageSourceGetCount(s)) \(p[kCGImagePropertyPixelWidth] ?? 0) alpha \(p[kCGImagePropertyHasAlpha] ?? 0) gain map \(HDRPhoto.hasGainMap(s))"
        }
        /// What Photos shows now: the edit, or the photo as it was taken
        func current(_ lid: String) async -> (data: Data, motion: Bool) {
            guard let a = asset(lid) else { return (Data(), false) }
            let res = PHAssetResource.assetResources(for: a)
            guard let r = res.first(where: { $0.type == .fullSizePhoto }) ?? res.first(where: { $0.type == .photo }) else { return (Data(), false) }
            let u = FileManager.default.temporaryDirectory.appendingPathComponent("look-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: u) }
            try? await PHAssetResourceManager.default().writeData(for: r, toFile: u, options: nil)
            return ((try? Data(contentsOf: u)) ?? Data(), a.mediaSubtypes.contains(.photoLive) && res.contains { $0.type == .pairedVideo })
        }
        var made: [(name: String, lid: String)] = []
        for (name, type, frames) in [("PNG", UTType.png, 1), ("HEIC", .heic, 1), ("animated GIF", .gif, 2)] {
            let d = day(), n = count
            guard let data = drawn(type, frames: frames, n) else { Log.note("Duplicate: no \(name) can be made here"); continue }
            if let l = await make([[(.photo, data, "TWICE_\(n).\(type.preferredFilenameExtension ?? "x")")]], date: d).first { made.append((name, l)) }
        }
        if let p3 = CGColorSpace(name: CGColorSpace.displayP3), let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
           let bright = CIColor(red: 4, green: 4, blue: 4, colorSpace: linear) {
            let d = day(), n = count, all = CGRect(x: 0, y: 0, width: 400, height: 300)
            if let data = CIContext().jpegRepresentation(of: CIImage(color: .white).cropped(to: all), colorSpace: p3, options: [.hdrImage: CIImage(color: bright).cropped(to: all)]),
               let l = await make([[(.photo, data, "TWICE_\(n).JPG")]], date: d).first { made.append(("HDR photo", l)) }
        }
        for name in ["Live Photo", "edited Live Photo"] {
            let d = day(), n = count, motion = UUID().uuidString, clip = await movie(motion) ?? Data()
            guard let l = await make([[(.photo, jpeg(n, maker: ["17": motion]), "TWICE_\(n).JPG"), (.pairedVideo, clip, "TWICE_\(n).MOV")]], date: d).first else { continue }
            if name != "Live Photo", let a = asset(l) { let ok = await editLive(a); expect(ok, "Live Photo edited") }
            made.append((name, l))
        }
        expect(made.count >= 5, "made: \(made.map(\.name))")
        await index.linkCopies()
        for m in made {
            guard let a = index.item(id(m.lid))?.asset else { expect(false, "\(m.name): known"); continue }
            do {
                let new = try await MadeItem.duplicate(a)
                guard let lid = index.item(new)?.localID else { expect(false, "\(m.name): the copy is there"); continue }
                let x = await current(m.lid), y = await current(lid)
                expect(new != a.id && shown(new) && shown(a.id), "\(m.name): two photos")
                expect(!x.data.isEmpty && y.data.starts(with: x.data) && y.data != x.data, "\(m.name): the same picture, in a file of its own")
                expect(look(x.data) == look(y.data), "\(m.name): \(look(y.data)), was \(look(x.data))")
                expect(x.motion == y.motion && x.motion == m.name.hasSuffix("Live Photo"), "\(m.name): motion \(y.motion)")
                expect(asset(lid)?.creationDate == asset(m.lid)?.creationDate, "\(m.name): at the same time")
            } catch { expect(false, "\(m.name): \((error as NSError).domain) \((error as NSError).code)") }
        }
        // one that is only in Drime any more, with its motion
        guard let m = made.first(where: { $0.name == "Live Photo" }), let a = index.item(id(m.lid))?.asset else { return }
        await backUp([m.lid])
        _ = await FreeUp.shared.remove([m.lid].compactMap(asset))
        await active(); await index.linkCopies()
        guard let freed = index.item(a.id)?.asset, let new = try? await MadeItem.duplicate(freed), let lid = index.item(new)?.localID else { expect(false, "freed Live Photo: copied"); return }
        let y = await current(lid)
        expect(y.motion && new != a.id && shown(a.id) && shown(new), "freed Live Photo: two photos, with motion \(y.motion)")
        await backUp([lid])
        let one = ledger.record(asset: a.id), two = ledger.record(asset: new)
        expect(one != nil && two != nil && one?.entryID != two?.entryID, "each has a file of its own in Drime")
    }

    /// Done touched right after Auto: the photo is saved with the correction, which is still being worked out then.
    static func autoThenDone() async {
        begin("Auto, then Done at once")
        let d = day(), k = count
        let dull = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 900)).image { c in
            for i in 0..<12 {
                UIColor(white: 0.16 + 0.02 * CGFloat(i), alpha: 1).setFill()
                c.fill(CGRect(x: i * 100, y: 0, width: 100, height: 900))
            }
        }.jpegData(compressionQuality: 0.95)!
        guard let lid = await make([[(.photo, dull, "AUTO_\(k).JPG")]], date: d).first else { expect(false, "a photo is made"); return }
        await index.linkCopies()
        guard let item = index.item(id(lid)) else { expect(false, "the app knows the photo"); return }
        let session = EditSession(asset: item.asset)
        await session.load(show: false)
        expect(session.error == nil && !session.savesCopy, "opened in the editor")
        session.toggleAuto()
        expect(session.state.auto && session.state.autoValues.isEmpty, "the correction is not there yet")
        do { _ = try await session.save() } catch { expect(false, "saved: \((error as NSError).domain) \((error as NSError).code)"); return }
        guard let now = asset(lid), let again = await PhotoEdits.input(now) else { expect(false, "still there"); return }
        expect(again.state?.auto == true && again.state?.autoValues.isEmpty == false, "saved with the correction")
    }

    /// One check that never ends holds up nobody, and what was proven once is not asked about one by one again
    static func noAnswer() async {
        begin("A check without an answer")
        let large = PrivateHide.large, limit = DrimeAPI.verifyLimit
        PrivateHide.large = 5; DrimeAPI.verifyLimit = 3
        defer { PrivateHide.large = large; DrimeAPI.verifyLimit = limit; drime.silent = nil }
        var lids: [String] = []
        for _ in 0..<7 { lids.append(await photo()) }
        await backUp(lids)
        guard let stuck = ledger.record(local: lids[0]) else { expect(false, "backed up"); return }
        drime.silent = "file-entries/\(stuck.entryID)/verify-integrity"
        decline()
        let r = await hide(lids.map(id))
        expect(r.removed == 0 && r.waiting == 7 && r.declined, "iOS asks although one has no answer: \(r)")
        answer = "Delete"; write()
        let before = drime.asked("verify-integrity")
        let s = await finishPending()
        expect(s.removed == 6 && s.waiting == 1 && lids.filter(inPhotos).count == 1, "the others leave: \(s)")
        expect(drime.asked("verify-integrity") - before <= 3, "proven once: not asked about each again (\(drime.asked("verify-integrity") - before))")
        drime.silent = nil
        let t = await finishPending()
        expect(t.removed == 1 && !inPhotos(lids[0]), "the last one later: \(t)")

        begin("One that takes too long")
        DrimeAPI.verifyLimit = limit
        let quick = PrivateHide.quickLimit, idle = PrivateHide.idleLimit
        PrivateHide.quickLimit = 4; PrivateHide.idleLimit = 8
        defer { PrivateHide.quickLimit = quick; PrivateHide.idleLimit = idle }
        lids = []
        for _ in 0..<7 { lids.append(await photo()) }
        await backUp(lids)
        guard let late = ledger.record(local: lids[3]) else { expect(false, "backed up"); return }
        drime.silent = "file-entries/\(late.entryID)/verify-integrity"
        var whenOthersLeft = 0, last = false
        let watch = Task {
            while !Task.isCancelled {
                if PrivateHide.Progress.shared.last { last = true; if whenOthersLeft == 0 { whenOthersLeft = lids.filter(inPhotos).count } }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        let u = await hide(lids.map(id))
        watch.cancel()
        expect(u.removed == 6 && u.waiting == 1 && !u.declined, "the others leave: \(u)")
        expect(last && whenOthersLeft == 1, "before it is tried again: \(whenOthersLeft) there")
        expect(PrivateHide.leftovers().map(\.reason) == [HideTrouble.drime.text], "it says why: \(PrivateHide.leftovers().map(\.reason))")
        expect(!PrivateHide.Progress.shared.running && PrivateHide.Progress.shared.waiting == 1, "and it ends")
        drime.silent = nil
        let v = await finishPending()
        expect(v.removed == 1 && PrivateHide.leftovers().isEmpty, "left later: \(v)")

        begin("Too large for Drime to check")
        let size = FreeUp.large
        FreeUp.large = 1
        defer { FreeUp.large = size; drime.tooLarge = [] }
        PrivateHide.quickLimit = quick; PrivateHide.idleLimit = idle
        let big = await photo(), other = await photo()
        await backUp([big, other])
        guard let one = ledger.record(local: big), let two = ledger.record(local: other) else { expect(false, "backed up"); return }
        drime.tooLarge = [one.entryID, two.entryID]
        let right = drime.file(two.entryID)?.data ?? Data()
        drime.change(two.entryID) { $0.data = Data(right.reversed()) }   // same size, other content
        drime.refuse = "uploads"
        let x = await hide([id(big), id(other)])
        drime.refuse = nil
        expect(!inPhotos(big), "read back, compared, removed: \(x)")
        expect(inPhotos(other) && x.waiting == 1, "not when Drime holds something else")
        expect(ledger.record(local: big)?.proven?.first?.sha == one.sha256, "the proof is kept")
        expect(one.sent?.first == one.sha256.map { FileProof(entry: one.entryID, sha: $0) }, "what was sent is known without reading it again")
        drime.tooLarge = []
        let y = await finishPending()
        expect(y.removed == 1 && !inPhotos(other), "sent again, then removed: \(y)")

        begin("A large file, compared by the storage's checksum")
        let c1 = await photo(), c2 = await photo()
        await backUp([c1, c2])
        guard let r1 = ledger.record(local: c1), let r2 = ledger.record(local: c2) else { expect(false, "backed up"); return }
        drime.tooLarge = [r1.entryID, r2.entryID]; drime.tagged = 8 << 20
        defer { drime.tagged = nil }
        let bytes2 = drime.file(r2.entryID)?.data ?? Data()
        drime.change(r2.entryID) { $0.data = Data(bytes2.reversed()) }
        drime.refuse = "uploads"
        let z = await hide([id(c1), id(c2)])
        drime.refuse = nil
        expect(!inPhotos(c1), "the same checksum: removed: \(z)")
        expect(inPhotos(c2) && z.waiting == 1, "another one: stays")
        expect(ledger.record(local: c1)?.proven?.first?.sha == r1.sha256, "the proof is the file's SHA-256")
        expect(drime.asked("piece of \(r1.entryHash)") == 0 && drime.asked("piece of \(r2.entryHash)") > 0, "only the other one is read back")

        begin("Try Again shows that it works, and how it ended")
        let p = PrivateHide.Progress.shared
        var seen = false, fraction = 0.0, back = false
        let look = Task {
            while !Task.isCancelled {
                if p.running || p.asked { seen = true }
                if p.running { if p.fraction < fraction { back = true }; fraction = p.fraction } else { fraction = 0 }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        drime.refuse = "uploads"
        let again = await finishPending()
        expect(again.waiting == 1 && seen && !back, "one item, and it can be seen: \(again)")
        expect(!p.running && !p.asked && p.result?.report.waiting == 1, "still there: said, too")
        drime.refuse = nil; drime.tooLarge = []; drime.tagged = nil
        // an automatic run that leaves out what failed a moment ago must not swallow the tap
        PrivateHide.lastRun = nil
        async let auto = PrivateHide.finishPending(auto: true)
        let tapped = await finishPending(); _ = await auto
        look.cancel()
        expect(tapped.removed == 1 && !inPhotos(c2) && p.result?.report.removed == 1, "the tap counts: \(tapped)")
    }

    static func missingInDrime() async {
        begin("Gone from Drime since the backup")
        let a = await photo(), i = id(a), one = await bytes(a)
        await backUp([a])
        guard let first = ledger.record(local: a) else { expect(false, "backed up"); return }
        if let x = asset(a) { let ok = await FreeUp.shared.prepare(x, storePreviews: false); expect(ok, "proven in Drime") }
        drime.purge(first.entryID)
        let r = await hide([i])
        let now = ledger.record(asset: i)
        expect(r.removed == 1, "sent again, then removed: \(r)")
        expect(now.flatMap { drime.file($0.entryID)?.data } == one, "Drime holds the photo again")

        begin("In Drime's trash since the backup")
        let b = await photo(), j = id(b), two = await bytes(b)
        await backUp([b])
        guard let old = ledger.record(local: b) else { expect(false, "backed up"); return }
        drime.change(old.entryID) { $0.trashed = true }
        drime.findsTrashed = true
        let s = await hide([j])
        drime.findsTrashed = false
        let file = ledger.record(asset: j).flatMap { drime.file($0.entryID) }
        expect(s.removed == 1 && hidden(j) && file?.trashed == false && file?.data == two, "sent again although Drime finds the one in the trash, then removed: \(s)")

        begin("Damaged in Drime since the backup")
        let c = await photo(), k = id(c), three = await bytes(c)
        await backUp([c])
        guard let bad = ledger.record(local: c)?.entryID else { expect(false, "backed up"); return }
        drime.damaged = [bad]
        let d = await hide([k])
        let new = ledger.record(asset: k).flatMap { drime.file($0.entryID) }
        expect(d.removed == 1 && new?.id != bad && new?.data == three, "sent again although Drime finds the damaged one, then removed: \(d)")
        expect(drime.file(bad)?.trashed == false && ledger.record(asset: k)?.alternates?.contains(bad) == true, "the damaged one stays, as part of the photo")
        // Drime confirms nothing: one more copy, not one each time
        let e = await photo(), l = id(e), all = await bytes(e)
        await backUp([e])
        func copies() -> Int { drime.files.filter { $0.data == all }.count }
        drime.confirmsNothing = true
        _ = await hide([l])
        for _ in 0..<2 { _ = await finishPending() }
        expect(copies() == 2 && inPhotos(e), "not sent over and over: \(copies()) copies")
        drime.confirmsNothing = false
        let f = await finishPending()
        expect(f.removed == 1 && !inPhotos(e), "removed once Drime confirms it: \(f)")
    }

    /// Drime puts a file in the place of another one of its name
    static func sameNames() async throws {
        begin("Two photos of one name")
        let a = await photo(named: "SAME.JPG"), b = await photo(named: "SAME.JPG"), one = await bytes(a), two = await bytes(b)
        await backUp([a])
        guard let first = ledger.record(local: a)?.entryID else { expect(false, "backed up"); return }
        // after a start, with a listing from before the first one was sent
        ledger.removeCloud([first])
        DrimeLayout.shared.reset()
        try await DrimeLayout.shared.prepare()
        await backUp([b])
        let second = ledger.record(local: b).flatMap { drime.file($0.entryID) }
        expect(drime.file(first)?.data == one, "the first one is still in Drime")
        expect(second?.data == two && second?.name == "SAME (1).JPG", "the second one has a name of its own: \(second?.name ?? "-")")

        // the app knows the folder, and then Drime's own app puts a file there
        DrimeLayout.fresh = 0
        defer { DrimeLayout.fresh = 10 }
        let theirs = drime.add("THIRD.JPG", Data("theirs".utf8), mime: "image/jpeg", in: drime.file(first)?.parent)
        let c = await photo(named: "THIRD.JPG"), three = await bytes(c)
        await backUp([c])
        let third = ledger.record(local: c).flatMap { drime.file($0.entryID) }
        expect(drime.file(theirs.id)?.data == theirs.data && third?.data == three && third?.name == "THIRD (1).JPG", "a name that was taken since is asked for: \(third?.name ?? "-")")
    }

    /// Drime says nothing about the files in a folder that was moved to the trash
    static func folderInTrash() async throws {
        begin("The folder is in Drime's trash")
        let a = await photo(), b = await photo(), i = id(a)
        await backUp([a, b])
        if let x = asset(b) { let ok = await FreeUp.shared.prepare(x, storePreviews: false); expect(ok, "proven in Drime") }
        guard let folder = ledger.record(local: a).flatMap({ drime.file($0.entryID)?.parent }) else { expect(false, "backed up"); return }
        drime.change(folder) { $0.trashed = true }
        if let x = asset(b) { let n = await FreeUp.shared.remove([x]); expect(n == 0 && inPhotos(b), "nothing is freed: \(n)") }
        let r = await hide([i])
        expect(r.removed == 0 && r.waiting == 1 && inPhotos(a), "nothing hidden leaves Photos: \(r)")
        drime.change(folder) { $0.trashed = false }
        let s = await finishPending()
        expect(s.removed == 1 && !inPhotos(a), "it does once the folder is back: \(s)")
    }

    static func deletedInDrime() async throws {
        begin("Deleted in Drime")
        let gone = GoneFromDrime.shared
        func listed() async throws { try await look(); await gone.checking?.value }
        func entry(_ l: String) -> Int64 { ledger.record(local: l)?.entryID ?? 0 }
        let a = await photo(), b = await photo(), c = await photo(), d = await photo(), all = [a, b, c, d]
        await backUp(all)
        try await listed()
        expect(all.allSatisfy { !gone.here.contains($0) }, "nothing is missing")
        let was = all.map(entry)
        drime.purge(was[0])
        drime.change(was[1]) { $0.trashed = true }
        // the third lies there twice, and the one the backup knew is removed
        let twin = drime.file(was[2]).map { drime.add("TWIN.JPG", $0.data, mime: $0.mime, in: $0.parent) }
        drime.purge(was[2])
        // the fourth was moved out of the backup's folders
        let other = drime.add("Somewhere Else", Data(), mime: "", in: nil, folder: true)
        drime.change(was[3]) { $0.parent = other.id }
        let sent = drime.files.count
        try await listed()
        expect(gone.here.contains(a) && gone.here.contains(b), "both are listed")
        expect(!gone.here.contains(c) && entry(c) == twin?.id, "found again by its content")
        expect(!gone.here.contains(d) && entry(d) == was[3], "elsewhere in Drime is not gone")
        expect(drime.files.count == sent, "nothing is sent by itself")
        drime.change(was[1]) { $0.trashed = false }
        try await listed()
        expect(!gone.here.contains(b) && ledger.record(local: b)?.lost == nil, "recovered in Drime: no longer listed")
        await active(); await gone.backUpAgain([a])
        let again = await bytes(a), file = drime.file(entry(a))
        expect(!gone.here.contains(a) && file?.data == again && file?.trashed == false, "sent again when asked to")
    }

    static func unreachable() async {
        begin("Drime can't be reached")
        let a = await photo(), i = id(a)
        drime.refuse = ""
        let r = await hide([i])
        expect(r.removed == 0 && r.waiting == 1 && inPhotos(a), "stays in Photos: \(r)")
        expect(hidden(i) && !shown(i), "hidden here")
        drime.refuse = nil
        let s = await finishPending()
        expect(s.removed == 1 && !inPhotos(a), "removed later: \(s)")
        // backed up before, but the proof can't be asked now
        let b = await photo(), j = id(b)
        await backUp([b])
        drime.refuse = "verify-integrity"
        let w = await hide([j])
        expect(w.removed == 0 && w.waiting == 1 && inPhotos(b), "no proof, no removal: \(w)")
        drime.refuse = nil
        _ = await finishPending()
        expect(!inPhotos(b) && hidden(j), "removed later")
    }

    static func interrupted() async {
        begin("Ended right after the removal")
        let a = await photo(), i = id(a)
        await backUp([a])
        guard let x = asset(a), var r = ledger.record(local: a) else { expect(false, "backed up"); return }
        ledger.setHidden(i, true)
        r.snapshot = FreeUp.snapshot(x, r); ledger.save(r)
        try? await FreeUp.deleteFromLibrary([x])
        await index.linkCopies()
        expect(ledger.record(local: a)?.freed == true, "found out with the next start")
        expect(hidden(i) && !shown(i), "in Hidden")
    }

    static func unhideWithEdit() async {
        begin("Edited photo")
        let a = await photo(), i = id(a)
        guard let x = asset(a) else { return }
        let ok = await edit(x, picture(count, "edited"))
        expect(ok, "edited in Photos")
        await index.linkCopies()
        let r = await hide([i])
        guard let rec = ledger.record(asset: i) else { expect(false, "still known"); return }
        expect(r.removed == 1 && rec.editedEntryID != nil && rec.proven?.count == 2, "original and edit proven: \(r)")
        let u = await PrivateHide.unhide([i])
        expect(u.restored == 1 && u.unedited == 0, "back with its edit: \(u)")
        let back = index.item(i)?.localID.flatMap(asset)
        let types = back.map { PHAssetResource.assetResources(for: $0).map(\.type) } ?? []
        expect(types.contains(.fullSizePhoto) && types.contains(.photo), "Photos has the original and the edit")
        // the edit goes missing in Drime: nothing is removed without it
        guard let lid = back?.localIdentifier, let edited = ledger.record(local: lid)?.editedEntryID else { return }
        drime.purge(edited)
        let again = await hide([i])
        let now = ledger.record(asset: i)
        expect(again.removed == 1 && now?.editedEntryID.flatMap { drime.file($0) } != nil, "the edit is sent again first: \(again)")
    }

    /// One photo in the library, whatever was done to it before: an edit that a newer one or the original has replaced goes to Drime's trash.
    static func editedAgain() async throws {
        begin("Edited, reverted, edited again")
        let a = await photo(), i = id(a)
        await backUp([a])
        guard let original = ledger.record(local: a)?.entryID else { return expect(false, "backed up") }
        // (within a second of the last backup a change does not count as one)
        func pause() async { try? await Task.sleep(for: .seconds(1.6)) }
        func change(_ text: String, ours: Bool = true) async -> Int64? {
            await pause()
            guard let x = asset(a) else { return nil }
            if ours {
                var s = EditState(); s.values[.exposure] = 0.1 + Double(text.count) / 100
                guard let input = await PhotoEdits.input(x) else { return nil }
                do { try await PhotoEdits.commit([try PhotoEdits.photo(x, id: text, input, state: s, jpeg: picture(count, text))]) } catch { return nil }
            } else if !(await edit(x, picture(count, text))) { return nil }
            await backUp([a])
            return ledger.record(local: a)?.editedEntryID
        }
        func revert() async {
            await pause()
            if let x = asset(a) { try? await PhotoEdits.revert(x) }
            await backUp([a])
        }
        func inTrash(_ e: Int64) -> Bool { drime.file(e)?.trashed == true }
        /// The library shows the photo, and none of these files as another one
        func alone(_ files: [Int64], _ what: String) async throws {
            await index.linkCopies()
            expect(shown(i) && !files.contains { shown(HiddenRules.cloudID($0)) }, "\(what): one photo")
            try await list()
            expect(shown(i) && !files.contains { shown(HiddenRules.cloudID($0)) }, "\(what): one photo after a listing")
            expect(!inTrash(original) && ledger.record(local: a)?.entryID == original, "\(what): the original stays")
        }
        guard let one = await change("one") else { return expect(false, "edited") }
        expect(ledger.record(local: a)?.editedHere == true, "known as made here")
        guard let two = await change("two!"), two != one else { return expect(false, "edited again") }
        expect(inTrash(one) && !inTrash(two), "the first edit is gone")
        try await alone([one, two], "edited twice")
        await revert()
        expect(ledger.record(local: a)?.editedEntryID == nil && inTrash(two), "reverted: its edit is gone")
        try await alone([one, two], "reverted")
        guard let three = await change("three") else { return expect(false, "edited after the revert") }
        expect(!inTrash(three), "the new edit is there")
        try await alone([one, two, three], "edited after a revert")

        begin("Reverted while Drime takes nothing away")
        drime.refuse = "file-entries/delete"
        await revert()
        expect(!inTrash(three) && ledger.record(local: a)?.replacedEdits == [three], "still in Drime, and noted")
        try await alone([three], "not taken")
        drime.refuse = nil
        guard let four = await change("four, 4") else { return expect(false, "edited once more") }
        expect(inTrash(three) && ledger.record(local: a)?.replacedEdits == nil && !inTrash(four), "gone with the next backup")

        begin("An edit of another app, reverted")
        await revert()
        guard let other = await change("theirs", ours: false) else { return expect(false, "edited elsewhere") }
        expect(ledger.record(local: a)?.editedHere == false, "known as not made here")
        await revert()
        expect(!inTrash(other) && ledger.record(local: a)?.alternates?.contains(other) == true, "it stays in Drime")
        try await alone([other], "another app's edit")
    }

    static func edit(_ a: PHAsset, _ data: Data) async -> Bool {
        let box = Input()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            a.requestContentEditingInput(with: nil) { i, _ in box.input = i; c.resume() }
        }
        guard let input = box.input else { return false }
        let out = PHContentEditingOutput(contentEditingInput: input)
        out.adjustmentData = PHAdjustmentData(formatIdentifier: "org.homeroll.drime.test", formatVersion: "1", data: Data("test".utf8))
        do {
            try data.write(to: out.renderedContentURL)
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).contentEditingOutput = out }
            return true
        } catch { return false }
    }
    private final class Input: @unchecked Sendable { var input: PHContentEditingInput? }

    static func copiesOfHidden() async {
        begin("Copy made from a hidden photo")
        let a = await photo(), i = id(a)
        _ = await hide([i])
        let b = await photo(), j = id(b)
        await active(); await PrivateHide.inherit(from: i, to: j)
        expect(hidden(j) && !shown(j) && !inPhotos(b), "hidden like its original")
        // as saved by the editor: the catalog does not know it yet
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("copy.jpg")
        try? picture(count, "copy").write(to: file)
        if let new = try? await Actions.add(file: file, video: false, created: Date(), location: nil) {
            await PrivateHide.inherit(from: i, to: new)
            expect(hidden(new) && !shown(new), "one saved a moment ago, too")
        } else { expect(false, "a copy saved") }
        let c = await photo(), k = id(c)
        await active(); await PrivateHide.inherit(from: k, to: k)
        expect(shown(k) && inPhotos(c), "a copy of any other photo is not")
    }

    /// Another device put the library on a cloud this version can't check (`CloudGate`): nothing leaves Photos.
    static func otherCloud(keeps a: String) async {
        guard let root = drime.files.first(where: { $0.folder && $0.name == "Camera uploads" }) else { expect(false, "Camera uploads"); return }
        let e = await photo()
        await backUp([e])
        let library = #"{"version":1,"clouds":[{"cloudId":"p","kind":"pCloud"}]}"#
        let list = drime.add(SharedLibrary.name, Data(library.utf8), mime: "application/json", in: root.id)
        let freed = await FreeUp.shared.remove([a].compactMap(asset))
        expect(freed == 0 && inPhotos(a), "the original stays: \(freed)")
        expect(FreeUp.shared.phase == .failed(CloudGate.reason), "and it says why")
        let held = await hide([id(e)])
        expect(held.removed == 0 && held.waiting == 1 && inPhotos(e) && hidden(id(e)), "hidden in the app, still in Photos: \(held)")
        drime.purge(list.id)
        let after = await finishPending()
        expect(after.removed == 1 && !inPhotos(e), "leaves once the cloud is gone from the list: \(after)")
    }

    static func freeUp() async {
        begin("Free Up Space")
        let a = await photo(), b = await photo(), c = await photo(), d = await photo()
        await backUp([a, b, c, d])
        let i = id(a), h = id(d)
        for lid in [a, b, c, d] { if let x = asset(lid) { let ok = await FreeUp.shared.prepare(x, storePreviews: false); expect(ok, "proven") } }
        await otherCloud(keeps: a)
        if let r = ledger.record(local: b) { drime.purge(r.entryID) }
        if let r = ledger.record(local: c) { drime.change(r.entryID) { $0.trashed = true } }
        ledger.setHidden(h, true)
        // checked by an earlier version of the app, which kept no proof of each file
        if var r = ledger.record(local: a) { r.proven = nil; ledger.save(r) }
        let n = await FreeUp.shared.remove([a, b, c, d].compactMap(asset))
        expect(n == 1, "only what Drime still holds: \(n)")
        expect(!inPhotos(a), "the original left")
        expect(inPhotos(b) && inPhotos(c), "the ones gone from Drime stay")
        expect(inPhotos(d), "a hidden one gets no compressed copy in Photos")
        expect(ledger.record(local: b)?.verified == false, "no longer taken for proven")
        ledger.setHidden(h, false)
        await index.linkCopies()
        guard let copy = ledger.record(asset: i)?.standIn else { expect(false, "compressed copy in Photos"); return }
        expect(shown(i) && inPhotos(copy), "shown once, with its copy")
        let r = await hide([i])
        expect(r.removed == 1 && !inPhotos(copy) && hidden(i), "hidden later: its copy leaves Photos, too: \(r)")

        // more than one part: iOS asks for each, and every one of them is freed
        let many = [await photo(), await photo(), await photo()], part = FreeUp.part
        await backUp(many)
        for lid in many { if let x = asset(lid) { _ = await FreeUp.shared.prepare(x, storePreviews: false) } }
        FreeUp.part = 2
        let all = await FreeUp.shared.remove(many.compactMap(asset))
        FreeUp.part = part
        expect(all == 3 && FreeUp.shared.left.isEmpty && many.allSatisfy { !inPhotos($0) }, "in two parts: \(all)")
        expect(many.allSatisfy { ledger.record(local: $0)?.standIn != nil }, "each with its compressed copy")
        await freedBefore()
    }

    /// Originals of freed photos back in Photos, to work with them there: every kind, nothing twice, nothing lost
    static func saveToDevice() async throws {
        begin("Save to Device")
        guard let album = try? await Albums.create("Saved test", assets: []).collection.localIdentifier else { expect(false, "album"); return }
        let m = [UUID().uuidString, UUID().uuidString, UUID().uuidString]
        var kinds: [(name: String, lid: String, edited: Bool)] = []
        func add(_ name: String, _ lid: String?, edited: Bool = false) {
            if let lid, inPhotos(lid) { kinds.append((name, lid, edited)) } else { expect(false, "\(name) made") }
        }
        do { let d = day(), n = count; add("photo", await make([[(.photo, jpeg(n), "SAVE_\(n).JPG")]], date: d, album: album).first) }
        do {
            let d = day(), n = count, lid = await make([[(.photo, jpeg(n), "SAVE_\(n).JPG")]], date: d, album: album).first
            if let a = lid.flatMap(asset) { let ok = await edit(a, picture(n, "edited")); expect(ok, "photo edited") }
            add("edited photo", lid, edited: true)
        }
        do {
            let clip = await movie(m[0]) ?? Data(), d = day(), lid = await make([[(.video, clip, "SAVE_\(count).MOV")]], date: d, album: album).first
            if let a = lid.flatMap(asset) { let ok = await editVideo(a); expect(ok, "video edited") }
            add("edited video", lid, edited: true)
        }
        for changed in [false, true] {
            let id = m[changed ? 2 : 1], clip = await movie(id) ?? Data(), d = day(), k = count
            let lid = await make([[(.photo, jpeg(k, maker: ["17": id]), "SAVE_\(k).JPG"), (.pairedVideo, clip, "SAVE_\(k).MOV")]], date: d, album: album).first
            if changed, let a = lid.flatMap(asset) { let ok = await editLive(a); expect(ok, "Live Photo edited") }
            add(changed ? "edited Live Photo" : "Live Photo", lid, edited: changed)
        }
        await index.linkCopies()
        let lids = kinds.map(\.lid), ids = lids.map(id)
        await backUp(lids)
        expect(SaveToDevice.offer(ids) == nil, "nothing to offer while the originals are here")
        var before: [Data] = []
        for l in lids { before.append(await original(l)) }
        for x in lids.compactMap(asset) { _ = await FreeUp.shared.prepare(x, storePreviews: false) }
        let n = await FreeUp.shared.remove(lids.compactMap(asset))
        await active(); await index.linkCopies()
        let copies = ids.compactMap { ledger.record(asset: $0)?.standIn }
        expect(n == lids.count && copies.count == n, "freed first: \(n), \(copies.count) copies")
        expect(SaveToDevice.offer(ids) == .save, "offered")
        let files = kept
        var steps = 0
        let r = await SaveToDevice.save(ids) { _ in steps += 1 }
        await active(); await index.linkCopies()
        expect(r.saved == n && r.failed == 0 && r.copies == 0 && r.unedited == 0 && steps == n, "saved: \(r), \(steps) steps")
        expect(!copies.contains(where: inPhotos), "the compressed copies left Photos")
        for (k, i) in ids.enumerated() {
            let name = kinds[k].name
            guard let lid = index.item(i)?.localID, let a = asset(lid) else { expect(false, "\(name): in Photos under the same ID"); continue }
            expect(shown(i), "\(name): shown in the library")
            let same = await original(lid) == before[k]
            expect(same && !before[k].isEmpty, "\(name): the very same original")
            let res = PHAssetResource.assetResources(for: a)
            expect(res.contains { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo } == kinds[k].edited, "\(name): edit \(kinds[k].edited): \(res.map(\.type.rawValue))")
            if name.hasSuffix("Live Photo") { expect(res.contains { $0.type == .pairedVideo }, "\(name): with its motion") }
            var there = false
            PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).enumerateObjects { c, _, _ in there = there || c.localIdentifier == album }
            expect(there, "\(name): in its album")
            expect(BackupEngine.shared.currentVersionBackedUp(a) && ledger.record(local: lid)?.kept != nil, "\(name): backed up, and stays")
        }
        try await list()
        expect(kept == files, "nothing was uploaded again: \(files.count) before, \(kept.count) now")
        let mine = Set(ids.compactMap { index.item($0)?.localID })
        let plan = await FreeUp.shared.plan(olderThan: 0, keepFavorites: false)
        expect(plan?.assets.contains { mine.contains($0.localIdentifier) } == false, "Free Up Space leaves them alone for a while")
        let rest = SaveToDevice.rest
        SaveToDevice.rest = 0
        let later = await FreeUp.shared.plan(olderThan: 0, keepFavorites: false)
        let due = Set((later?.assets ?? []).map(\.localIdentifier))
        expect(mine.isSubset(of: due), "later it offers them again: \(mine.intersection(due).count) of \(mine.count)")
        SaveToDevice.rest = rest
        expect(SaveToDevice.offer(ids) == .remove, "can be removed again")

        begin("Save to Device, edited in Photos, then removed")
        if let a = index.item(ids[0])?.localID.flatMap(asset) { let ok = await edit(a, picture(count, "in Photos")); expect(ok, "edited in Photos") }
        await active(); await index.linkCopies()
        SaveToDevice.rest = 0
        let early = await FreeUp.shared.plan(olderThan: 0, keepFavorites: false)
        SaveToDevice.rest = rest
        let first = index.item(ids[0])?.localID
        expect(first != nil && early?.assets.contains { $0.localIdentifier == first } == false, "not offered before the edit is in Drime")
        let out = await SaveToDevice.remove([ids[0]])
        await active(); await index.linkCopies()
        let rec = ledger.record(asset: ids[0])
        expect(out.removed == 1 && out.stayed == 0 && rec?.freed == true && rec?.kept == nil, "removed: \(out)")
        expect(rec?.editedEntryID.flatMap(drime.file) != nil, "the edit went to Drime first")
        expect(rec?.standIn.map(inPhotos) == true && shown(ids[0]), "a compressed copy in its place")

        begin("Save to Device, question declined")
        decline()
        let d = await SaveToDevice.save([ids[0]])
        answer = "Delete"; write()
        await active(); await index.linkCopies()
        expect(d.saved == 1 && d.copies == 1, "saved, the copy stays: \(d)")
        expect(index.months.values.flatMap { $0 }.filter { $0 == ids[0] }.count == 1 && index.item(ids[0])?.copies.count == 1, "still one photo in the library")

        begin("Save to Device, Drime out of reach")
        _ = await SaveToDevice.remove([ids[1]])
        await active(); await index.linkCopies()
        let copy = ledger.record(asset: ids[1])?.standIn
        if let e = ledger.record(asset: ids[1])?.entryID { drime.change(e) { $0.data = Data("something else".utf8) } }
        let f = await SaveToDevice.save([ids[1]])
        expect(f.saved == 0 && f.failed == 1 && copy.map(inPhotos) == true && shown(ids[1]), "other bytes are not taken, everything stays: \(f)")

        begin("Save to Device, only in Drime")
        count += 1
        let data = jpeg(count), e = drime.add("ELSEWHERE_\(count).JPG", data, mime: "image/jpeg", in: camera()).id, c = PhotoIndex.cloudID(e)
        try await list()
        expect(shown(c) && SaveToDevice.offer([c]) == .save, "offered for a photo from another device")
        let all = kept
        let s = await SaveToDevice.save([c])
        await active(); try await list()
        guard let lid = index.item(c)?.localID else { expect(false, "in Photos under the same ID: \(s)"); return }
        let bytes = await original(lid)
        expect(s.saved == 1 && bytes == data && shown(c), "in Photos: \(s)")
        expect(kept == all && index.months.values.flatMap { $0 }.filter { $0 == c }.count == 1, "once, not uploaded again")
        let h = await hide([c])
        expect(h.removed == 1 && SaveToDevice.offer([c]) == nil, "not offered for a hidden photo")
    }
    /// The untouched original of a photo or video
    private static func original(_ lid: String) async -> Data {
        guard let a = asset(lid), let res = PHAssetResource.assetResources(for: a).first(where: { $0.type == (a.mediaType == .video ? .video : .photo) }) else { return Data() }
        let box = Received()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            PHAssetResourceManager.default().requestData(for: res, options: nil) { box.data.append($0) } completionHandler: { _ in c.resume() }
        }
        return box.data
    }

    /// Everything back into Photos: freed and hidden photos of this iPhone, other devices only when chosen, and nothing twice
    static func restoreOriginals() async throws {
        begin("Restore Originals")
        let restore = RestoreOriginals.shared
        restore.wifiOnly = false; restore.chargingOnly = false; restore.keepGB = RestoreRules.keepChoices[0]
        let old = drime.add("Old iPhone", Data(), mime: "", in: camera(), folder: true).id
        count += 1
        let other = PhotoIndex.cloudID(drime.add("OLD_1.JPG", picture(count), mime: "image/jpeg", in: old).id)
        let a = await photo(), b = await photo(), h = await photo()
        try await list()
        let ids = [a, b].map(id), hid = id(h)
        await backUp([a, b])
        var before: [Data] = []
        for l in [a, b] { before.append(await original(l)); if let x = asset(l) { _ = await FreeUp.shared.prepare(x, storePreviews: false) } }
        let freed = await FreeUp.shared.remove([a, b].compactMap(asset))
        _ = await hide([hid])
        await active(); await index.linkCopies()
        let copies = ids.compactMap { ledger.record(asset: $0)?.standIn }
        expect(freed == 2 && copies.count == 2 && !inPhotos(h), "two freed, one hidden")
        let page = await restore.overview()
        expect(page.count >= 3 && page.count == restore.missing && page.hidden >= 1, "what comes back: \(page.count), \(page.hidden) hidden")
        expect(page.devices.contains { $0.name == "Old iPhone" && $0.count == 1 }, "the other device can be chosen: \(page.devices.count)")
        let files = kept
        /// Until it has come to an end, one way or another
        func wait(_ seconds: Int = 90) async {
            for _ in 0..<(seconds * 4) where restore.running || (restore.active && !restore.state.paused && restore.tooLarge == 0) { try? await Task.sleep(for: .milliseconds(250)) }
            await active(); await index.linkCopies()
        }

        restore.start(devices: [], albums: [])
        expect(restore.active && !OptimizeStorage.shared.auto, "started: \(restore.waitsFor ?? "runs")")
        restore.pause()
        for _ in 0..<80 where restore.running { try? await Task.sleep(for: .milliseconds(250)) }
        expect(restore.active && !restore.running, "paused")
        let more = await photo()
        let none = await PrivateHide.finishPending()
        expect(none.removed == 0 && inPhotos(more), "nothing leaves Photos while it is paused")
        restore.resume()
        await wait()
        expect(restore.state.finished != nil && !restore.active, "came to its end: \(restore.state.done) back, \(restore.state.problems.count) problems, \(restore.tooLarge) too large, \(restore.waitsFor ?? "-")")
        for (k, i) in ids.enumerated() {
            let lid = index.item(i)?.localID ?? ""
            let same = await original(lid) == before[k]
            expect(inPhotos(lid) && shown(i) && same && !before[k].isEmpty, "the very same original")
        }
        expect(copies.allSatisfy { inPhotos($0) && restore.state.copies.contains($0) } && (restore.state.copyBytes ?? 0) > 0, "the small copies are collected, nobody was asked")
        decline()
        await restore.removeCopies()
        await active()
        expect(copies.allSatisfy(restore.state.copies.contains), "not allowed: they stay on the list")
        answer = "Delete"; write()
        await restore.removeCopies()
        await active(); await index.linkCopies()
        expect(!copies.contains(where: inPhotos) && restore.state.copies.isEmpty && restore.state.copyBytes == 0, "removed with the button")
        expect(ids.allSatisfy { shown($0) && index.item($0)?.localID.map(inPhotos) == true }, "the originals stay")
        // While Apple's Hidden album is locked no app can see into it: the photo is not in this app either then
        expect(!shown(hid) && index.item(hid)?.asset.isHidden != false, "the hidden one is not in the library")
        expect(ledger.extra(hid).hidden == true && ledger.record(asset: hid)?.freed == false, "known as hidden, and as back")
        // (steps above put text in place of a photo in Drime: Photos rightly refuses that)
        let broken = restore.state.problems.filter { i in
            guard let e = index.item(i)?.entryID ?? ledger.record(asset: i)?.entryID, let f = drime.file(e), !f.trashed else { return true }
            return f.mime.hasPrefix("image/") && UIImage(data: f.data) == nil
        }
        expect(broken.count == restore.state.problems.count, "only what Drime has no photo of is missing: \(broken.count) of \(restore.state.problems.count)")
        expect(files == kept, "nothing was deleted or uploaded in Drime")
        let again = await finishPending()
        expect(again.removed == 0, "Hide does not take it out again: \(again)")
        let rest = await restore.overview()
        expect(rest.count == restore.state.problems.count, "nothing comes twice: \(rest.count) left, \(restore.state.problems.count) problems")

        begin("Restore Originals, another device")
        restore.start(devices: ["Old iPhone"], albums: [])
        await wait()
        expect(index.item(other)?.isLocal == true, "its photo is in Photos")
        expect(files == kept, "nothing was deleted or uploaded in Drime")
    }

    /// The owner's case: photos freed long ago, hidden, and the app started again before they had left Photos. More than
    /// ten, because so many failures in a row are treated differently.
    static func freedBefore() async {
        begin("Freed before, hidden after a restart")
        var lids: [String] = []
        for _ in 0..<12 { lids.append(await photo()) }
        await backUp(lids)
        for x in lids.compactMap(asset) { _ = await FreeUp.shared.prepare(x, storePreviews: false) }
        let ids = lids.map(id)
        let n = await FreeUp.shared.remove(lids.compactMap(asset))
        await active(); await index.linkCopies()
        let copies = ids.compactMap { ledger.record(asset: $0)?.standIn }
        expect(n == 12 && copies.count == 12 && copies.allSatisfy(inPhotos), "freed, with compressed copies in Photos: \(n), \(copies.count)")
        ledger.together { for i in ids { ledger.setHidden(i, true) } }
        index.rebuild(); await index.settled()
        ImageCache.shared.forgetShown()
        expect(ids.allSatisfy { ImageCache.shared.hash($0) == nil }, "no picture was shown since the start")
        await active()
        let r = await PrivateHide.finishPending()
        let left = copies.filter(inPhotos).count
        expect(r.removed >= 12 && left == 0, "all copies left Photos: \(r), \(left) there – \(HideWatch.shared.reasons(ids))")
        expect(ids.allSatisfy(hidden), "all in Hidden")
        ImageCache.shared.forgetShown()
        let store = OfflineStore.shared
        expect(ids.allSatisfy { store.has(.thumbnail, $0) && store.has(.preview, $0) }, "their pictures are on the iPhone, also after the next start")
    }

    /// Stress: hundreds freed long ago and hidden at once, the app started again in between, and Drime away for a while.
    /// How many of these are in Photos, asked off the main thread: the stress test measures the app, not its questions
    static func there(_ lids: [String]) async -> Int { await PhotoIndex.assets(lids).count }

    static func crowd(_ n: Int) async {
        begin("Making \(n) photos")
        PrivateHide.batch = 100
        var lids: [String] = []
        for i in 0..<n { lids.append(await photo()); if i % 25 == 24 { begin("Making \(n) photos, \(i + 1)") } }
        begin("Backing up \(n)")
        await backUp(lids)
        begin("Freeing \(n)")
        let ids = lids.map(id)
        let made = await PhotoIndex.assets(lids)
        for x in made { _ = await FreeUp.shared.prepare(x, storePreviews: false) }
        let freed = await FreeUp.shared.remove(made)
        await active(); await index.linkCopies()
        let copies = ids.compactMap { ledger.record(asset: $0)?.standIn }
        let all = await there(copies)
        expect(freed == n && all == n, "freed: \(freed), copies \(copies.count)")
        begin("Hiding \(n)")
        ledger.together { for i in ids { ledger.setHidden(i, true) } }
        index.rebuild(); await index.settled()
        ImageCache.shared.forgetShown()
        // Drime stops answering once the first hundred are gone, and comes back later
        let away = Task {
            while !Task.isCancelled, await there(copies) == n { try? await Task.sleep(for: .milliseconds(300)) }
            drime.refuse = "verify-integrity"
        }
        await active()
        let start = Date()
        let first = await PrivateHide.finishPending()
        away.cancel(); await away.value
        let between = await there(copies)
        expect(between < n && first.removed + between >= n, "the first ones left: \(first), \(between) there")
        drime.refuse = nil
        ImageCache.shared.forgetShown()      // the app was started again
        var rounds = 0
        while rounds < 6, await there(copies) > 0 {
            rounds += 1
            PrivateHide.lastRun = nil
            await active(); _ = await PrivateHide.finishPending()
        }
        let left = await there(copies)
        expect(left == 0, "all left Photos after \(rounds) more rounds, \(Int(Date().timeIntervalSince(start))) s: \(left) there – \(HideWatch.shared.reasons(ids))")
        expect(ids.allSatisfy(hidden) && !ids.contains(where: shown), "all in Hidden, none in the library")
        let store = OfflineStore.shared
        expect(ids.allSatisfy { store.has(.thumbnail, $0) && store.has(.preview, $0) }, "every picture is still on the iPhone")
        expect(ids.allSatisfy { ledger.record(asset: $0).flatMap { drime.file($0.entryID) } != nil }, "every original is still in Drime")
        expect(PrivateHide.Progress.shared.waiting == 0 && !PrivateHide.Progress.shared.running, "nothing left to do")
    }

    static func otherForms() async throws {
        begin("Other forms of the photo in Drime")
        guard let folder = drime.files.first(where: { $0.folder && $0.name == "Test iPhone" })?.id else { expect(false, "folder"); return }
        let a = await photo(), i = id(a)
        await backUp([a])
        let form = drime.add("HIDE_\(count).HEIC", picture(count, "converted"), mime: "image/heic", in: folder)
        if var r = ledger.record(local: a) { r.alternates = [form.id]; ledger.save(r) }
        await index.linkCopies()
        let r = await hide([i])
        expect(r.removed == 1, "removed: \(r)")
        await HiddenSync.sync()
        expect(manifest()?.entries.contains(form.id) == true, "the other form is on the list, too")
        await active(); try await Actions.delete([i])
        expect(drime.file(form.id)?.trashed == true, "deleted with the photo")
        try await list()
        let left = HiddenRules.cloudID(form.id)
        expect(!shown(left) && (index.item(left) == nil || hidden(left)), "and not a photo of its own")

        // Drime holds the photo in another form only
        let b = await photo(), j = id(b), original = await bytes(b)
        await backUp([b])
        guard var only = ledger.record(local: b) else { return }
        drime.change(only.entryID) { $0.data = Data("another form".utf8) }
        only.alternateOnly = true; only.verified = false; only.proven = nil; only.sha256 = nil
        ledger.save(only)
        let s = await hide([j])
        expect(s.removed == 1 && ledger.record(asset: j).flatMap { drime.file($0.entryID)?.data } == original, "the original is sent, then removed: \(s)")

        // reading the library took a while: what was noted meanwhile stays
        let d = await photo()
        await backUp([d])
        if var x = ledger.record(local: d) { x.verified = true; x.kept = 1; ledger.save(x) }
        let was = ledger.record(local: d)
        try await list()
        expect(was != nil && ledger.record(local: d)?.kept == was?.kept && ledger.record(local: d)?.entryID == was?.entryID, "a listing leaves newer records alone")

        // deleted in Drime, still in Photos: its file in the trash is no backup
        if let r = ledger.record(local: d) {
            drime.change(r.entryID) { $0.trashed = true }
            drime.findsTrashed = true
            DrimeNow.last = nil      // some time ago, on another device
            ledger.remove(local: d); ledger.removeCloud([r.entryID])
            await backUp([d])
            let now = ledger.record(local: d).flatMap { drime.file($0.entryID) }
            expect(now != nil && now?.trashed == false, "sent again, not found in the trash")
            drime.findsTrashed = false
        }

        // two compressed copies in Photos
        let c = await photo(), k = id(c)
        await backUp([c])
        if let x = asset(c) { _ = await FreeUp.shared.prepare(x, storePreviews: false); _ = await FreeUp.shared.remove([x]) }
        await active(); await index.linkCopies()
        guard let first = ledger.record(asset: k)?.standIn, let copy = asset(first) else { expect(false, "compressed copy"); return }
        if let p = await StandIn.prepare(copy, name: "HIDE_\(count).JPG", albums: []) { _ = await StandIn.add([p]) }
        await index.linkCopies(); await index.linkCopies()
        let more = index.item(k)?.copies ?? []
        expect(more.count == 1, "a second copy: \(more.count)")
        _ = await hide([k])
        expect(!inPhotos(first) && !more.contains(where: inPhotos) && hidden(k), "both copies leave Photos")
    }

    static func outOfSight() async {
        begin("First picture and widget")
        let a = await photo(), b = await photo(), i = id(a), j = id(b)
        guard let x = index.item(i)?.asset, let y = index.item(j)?.asset else { return }
        func tile(_ a: Asset) -> LaunchSnapshot.Tile { .init(asset: a, month: "2017-07-01", token: nil, local: nil, picture: nil) }
        LaunchSnapshot(user: "test", months: [.init(key: "2017-07-01", count: 2)], tiles: [tile(x), tile(y)]).save(pictures: [:], edge: 100)
        for _ in 0..<50 where LaunchSnapshot.load(user: "test") == nil { try? await Task.sleep(for: .milliseconds(100)) }
        expect(LaunchSnapshot.load(user: "test")?.tiles.count == 2, "both in the first picture")
        var old: WidgetSnapshot?
        if let dir = WidgetSnapshot.folder {
            old = WidgetSnapshot.load()
            var w = WidgetSnapshot()
            for id in [i, j] {
                w.photos.append(.init(id: id, title: "", subtitle: "", file: "\(id)-t.jpg", memory: false))
                w.memories.append(.init(id: "m\(id)", title: "", subtitle: "", file: "\(id)-m.jpg", memory: true))
            }
            w.save()
            for f in w.photos + w.memories { try? Data("x".utf8).write(to: dir.appendingPathComponent(f.file)) }
        }
        // declined: hidden all the same, and at once
        decline()
        _ = await hide([i])
        answer = "Delete"; write()
        for _ in 0..<30 where LaunchSnapshot.load(user: "test")?.tiles.count == 2 { try? await Task.sleep(for: .milliseconds(100)) }
        expect(LaunchSnapshot.load(user: "test")?.tiles.map(\.asset.id) == [j], "off the first picture")
        LaunchSnapshot.remove()
        if let dir = WidgetSnapshot.folder {
            let w = WidgetSnapshot.load()
            expect(w?.photos.map(\.id) == [j] && w?.memories.map(\.id) == ["m\(j)"], "off the widget, also as the cover of a memory")
            expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(i)-t.jpg").path), "its picture is gone")
            (old ?? WidgetSnapshot()).save()
        } else { passed.append("\(step): (no app group here: the widget's file is not checked)") }

        begin("Review of Free Up Space, reinstall with the photo still in Photos")
        await HiddenSync.sync()
        do {
            await reinstall()
            expect(shown(id(a)), "after a reinstall the app knows nothing at first")
            try await list()
            expect(hidden(id(a)) && !shown(id(a)) && inPhotos(a), "hidden again under its iPhone photo")
        } catch { expect(false, "listed: \(error)") }
        _ = await finishPending()
        expect(!inPhotos(a), "and removed when Hidden opens")
    }

    static func missingEdit() async {
        begin("Edit that iOS did not take")
        let a = await photo()
        guard let folder = drime.files.first(where: { $0.folder && $0.name == "Test iPhone" })?.id else { return }
        let edited = drime.add("HIDE_E\(count).JPG", picture(count, "edited"), mime: "image/jpeg", in: folder)
        UserDefaults.standard.set([a: edited.key], forKey: "hidden.missingEdits")
        await active(); await PrivateHide.retryEdits()
        let types = asset(a).map { PHAssetResource.assetResources(for: $0).map(\.type) } ?? []
        expect(types.contains(.fullSizePhoto) && types.contains(.photo), "added later, the original is kept")
        expect(UserDefaults.standard.dictionary(forKey: "hidden.missingEdits") == nil, "done once")
    }

    static func deleteAndRecover() async throws {
        begin("Deleted and recovered")
        let a = await photo(), i = id(a)
        _ = await hide([i])
        guard let e = ledger.record(asset: i)?.entryID else { expect(false, "still known"); return }
        try await Actions.delete([i])
        expect(drime.file(e)?.trashed == true, "in Drime's trash")
        drime.change(e) { $0.trashed = false }
        try await list()
        let cloud = HiddenRules.cloudID(e)
        expect(index.item(cloud) != nil && hidden(cloud) && !shown(cloud), "recovered in Drime: still hidden")
    }

    /// The photo leaves Photos, its files in Drime have to follow: offline, out of reach in between, and ended by iOS
    static func deletionsCutOff() async throws {
        begin("Deletions that are cut off")
        func trashed(_ e: Int64?) -> Bool { e.flatMap { drime.file($0) }?.trashed == true }
        func entry(_ l: String) -> Int64? { ledger.record(local: l)?.entryID }
        let a = await photo(), i = id(a)
        await backUp([a])
        let e = entry(a)
        drime.refuse = ""
        do { try await Actions.delete([i]); expect(false, "offline: refused") }
        catch { expect(error as? Actions.DeleteFailure == .unreachable, "offline: said so: \(error)") }
        expect(inPhotos(a) && !trashed(e) && ledger.departures.isEmpty, "and nothing was deleted")
        // Drime answers, and is out of reach by the time iOS has asked
        drime.refuse = "file-entries/delete"
        await active()
        do { try await Actions.delete([i]); expect(false, "not finished") }
        catch { expect(error as? Actions.DeleteFailure == .later, "said that it follows: \(error)") }
        await index.linkCopies()
        expect(!inPhotos(a) && !shown(i) && index.item(HiddenRules.cloudID(e ?? 0)) == nil && !trashed(e), "gone from Photos and from the library, not yet in Drime")
        drime.refuse = nil
        await Departures.finish()
        expect(trashed(e) && ledger.departures.isEmpty && ledger.record(local: a) == nil, "finished later")

        // the app ended right after the removal, or while iOS was asking
        let b = await photo(), c = await photo()
        await backUp([b, c])
        let eb = entry(b), ec = entry(c)
        // (written down only now: the app that runs here takes what iOS isn't asking about for never removed)
        let notes = [(b, eb), (c, ec)].map { l, e in Departure(id: l, at: 1, items: [.init(photos: [l], records: [l], files: [e ?? 0], hidden: [])]) }
        if let x = asset(b) { await active(); try await FreeUp.deleteFromLibrary([x]) }
        for n in notes { ledger.save(n) }
        await index.linkCopies()
        await Departures.finish()
        expect(trashed(eb) && ledger.record(local: b) == nil, "removed, not noted: its file follows")
        expect(!trashed(ec) && inPhotos(c) && ledger.record(local: c) != nil, "never removed: it keeps its file")
        expect(ledger.departures.isEmpty, "nothing is left open")
        // one of its files is gone from Drime for good: the others go all the same
        let other = drime.add("FORM_\(count).JPG", picture(count, "form"), mime: "image/jpeg", in: ec.flatMap { drime.file($0) }?.parent)
        if var r = ledger.record(local: c) { r.alternates = [999_999, other.id]; ledger.save(r) }
        await index.linkCopies()
        await active(); try await Actions.delete([id(c)])
        expect(trashed(ec) && trashed(other.id), "all that is there goes")
    }

    static func freeUpCutOff() async {
        begin("Free Up Space that is cut off")
        let a = await photo(), b = await photo(), i = id(a)
        await backUp([a, b])
        var noted: [(lid: String, snapshot: ItemSnapshot)] = []
        for l in [a, b] {
            guard let x = asset(l), let r = ledger.record(local: l) else { expect(false, "backed up"); return }
            noted.append((l, FreeUp.snapshot(x, r)))
        }
        if let x = asset(a) { await active(); try? await FreeUp.deleteFromLibrary([x]) }
        // (only now: the app that runs here takes what iOS isn't asking about for never removed)
        for n in noted { if var r = ledger.record(local: n.lid) { r.snapshot = n.snapshot; r.leaving = 1; ledger.save(r) } }
        await index.linkCopies()
        FreeUp.settle()
        let r = ledger.record(local: a), s = ledger.record(local: b)
        expect(r?.freed == true && r?.leaving == nil && shown(i), "removed, not noted: still in the library")
        expect(s?.freed == false && s?.leaving == nil && s?.snapshot == nil && inPhotos(b), "never removed: as before")
    }

    static func twoPhones() async throws {
        begin("Two iPhones")
        guard let folder = drime.files.first(where: { $0.folder && $0.name == "Test iPhone" })?.id else { expect(false, "folder"); return }
        let x = drime.add("OTHER_1.JPG", picture(201), mime: "image/jpeg", in: folder), y = drime.add("OTHER_2.JPG", picture(202), mime: "image/jpeg", in: folder)
        try await list()
        let xi = HiddenRules.cloudID(x.id), yi = HiddenRules.cloudID(y.id)
        expect(shown(xi) && shown(yi), "two photos of the other iPhone")
        await HiddenSync.sync()
        let before = Set(manifest()?.entries ?? [])
        expect(!before.isEmpty, "this iPhone's hidden photos are on the list")
        otherPhone(x.id, hidden: true)
        await HiddenSync.sync(); await index.settled()
        expect(hidden(xi) && !shown(xi), "hidden there: hidden here")
        expect(shown(yi), "the other one is not")
        expect(Set(manifest()?.entries ?? []) == before.union([x.id]), "no photo of this iPhone fell off the list")
        // both at once: neither saw the other's change
        otherPhone(x.id, hidden: false)
        ledger.setHidden(yi, true)
        await HiddenSync.sync(); await index.settled()
        expect(shown(xi) && !hidden(xi), "shown again there: shown here")
        expect(hidden(yi) && manifest()?.entries.contains(y.id) == true, "hidden here at the same time: kept")
        expect(lists.count == 1, "one list file again: \(lists.count)")
        // a list that was written before this iPhone's last change does not undo it
        _ = await PrivateHide.unhide([yi])
        otherPhone(y.id, hidden: true, at: Date().timeIntervalSince1970 - 3600)
        await HiddenSync.sync(); await index.settled()
        expect(shown(yi), "an older change of the other iPhone does not count")
    }

    /// The backup goes to another folder, sorted by month: old and new files are in the library, also after a reinstall
    static func otherFolder() async throws {
        begin("Another backup folder")
        let place = BackupPlace.shared
        let a = await photo()
        await backUp([a])
        guard let old = ledger.record(local: a)?.entryID else { expect(false, "backed up"); return }
        let top = drime.add("My Photos", Data(), mime: "", in: nil, folder: true), mine = drime.add("Phone", Data(), mime: "", in: top.id, folder: true)
        let month = drime.add("07", Data(), mime: "", in: drime.add("2016", Data(), mime: "", in: mine.id, folder: true).id, folder: true)
        let there = drime.add("ELSEWHERE.JPG", picture(301), mime: "image/jpeg", in: month.id)
        place.choose(.folder(BackupLocation(id: mine.id, path: "My Photos/Phone")), sorted: true)
        try await list()
        expect(ledger.cloud[there.id]?.folder == "My Photos/Phone/2016/07", "photos in it belong to the library: \(ledger.cloud[there.id]?.folder ?? "-")")
        expect(ledger.cloud[old] != nil, "those in the old folder still do")
        let b = await photo()
        await backUp([b])
        let e = ledger.record(local: b).flatMap { drime.file($0.entryID) }
        let m = e?.parent.flatMap { drime.file($0) }, y = m?.parent.flatMap { drime.file($0) }
        expect(y?.parent == mine.id && [y?.name ?? "", m?.name ?? ""] == LocationRules.month(asset(b)?.creationDate ?? .distantPast), "a new one goes to its month")
        expect(drime.files.filter { LocationFile.matches($0.name) && !$0.trashed }.count == 1, "one list of folders in Drime")

        drime.change(mine.id) { $0.name = "Renamed" }
        DrimeLayout.shared.placeChanged()
        try await list()
        expect(place.chosen?.path == "My Photos/Renamed", "renamed in Drime: the same folder")

        place.forget()
        await reinstall()
        try await list()
        expect(place.chosen == nil && [old, there.id, e?.id ?? 0].allSatisfy { ledger.cloud[$0] != nil }, "after a reinstall all of them are found")

        place.choose(.folder(BackupLocation(id: mine.id, path: "My Photos/Renamed")))
        drime.change(top.id) { $0.trashed = true }
        DrimeLayout.shared.placeChanged()
        try await list()
        expect(DrimeLayout.shared.missing && ledger.cloud[old] != nil, "deleted in Drime: noticed, the rest stays")
        let c = await photo(), n = drime.files.filter { $0.type == "image" }.count
        _ = await BackupEngine.shared.backUpNow([c])
        expect(ledger.record(local: c) == nil && drime.files.filter { $0.type == "image" }.count == n, "and nothing goes anywhere else")

        begin("Backup folder in another workspace")
        let team = drime.add("Team Photos", Data(), mime: "", in: nil, folder: true, workspace: 7)
        let theirs = drime.add("THEIRS.JPG", picture(302), mime: "image/jpeg", in: team.id, workspace: 7)
        place.sort(.month)
        place.choose(.folder(BackupLocation(id: team.id, path: "Team Photos", workspace: 7, workspaceName: "Family")))
        try await list()
        expect(ledger.cloud[theirs.id]?.folder == "Family/Team Photos" && ledger.cloud[old] != nil, "both workspaces are in the library")
        await backUp([c])
        let f = ledger.record(local: c).flatMap { drime.file($0.entryID) }, dir = f?.parent.flatMap { drime.file($0) }
        expect(f?.workspace == 7 && dir?.workspace == 7 && dir?.name.count == 2, "file and month folders are made in it")
        if let f {
            expect(try await DrimeAPI.shared.existing(sha256: f.sha)?.id == f.id, "found there by its content")
            drime.change(f.id) { $0.trashed = true }
            expect(try await DrimeAPI.shared.trashedMedia().contains { $0.id == f.id }, "and in its trash, so nothing is freed")
            drime.change(f.id) { $0.trashed = false }
        }
        place.choose(.device("Test iPhone")); place.sort(.album)
        try await list()
        expect(f.map { ledger.cloud[$0.id] != nil } == true, "back to the first folder: still in the library")
    }

    /// Every device its own folder, and one workspace is one library
    static func severalDevices() async throws {
        begin("Several devices")
        let engine = BackupEngine.shared, devices = Devices.shared, place = BackupPlace.shared
        func lists(_ space: Int64 = 0) -> [FakeDrime.File] { drime.files.filter { DeviceList.matches($0.name) && !$0.trashed && $0.workspace == space } }
        func said(_ space: Int64 = 0) -> DeviceList? { lists(space).last.flatMap { DeviceList.read($0.data) } }
        func top(_ lid: String) -> FakeDrime.File? {
            var f = ledger.record(local: lid).flatMap { drime.file($0.entryID) }
            while let x = f, let p = x.parent, drime.file(p)?.name != BackupEngine.cameraUploads { f = drime.file(p) }
            return f
        }
        place.forget()
        await reinstall()
        try await list()
        let a = await photo()
        await backUp([a])
        guard let mine = devices.id, let first = top(a), var l = said() else { return expect(false, "one list of devices in Drime: \(lists().count)") }
        expect(first.name == "Test iPhone" && l[mine]?.folderID == first.id && lists().count == 1, "this device says which folder is its own")

        // another device took the same folder before this one (both had done so before they knew of each other)
        var o = DeviceEntry(id: "0-other", platform: "ios", name: "Other iPhone", model: "", now: 5)
        o.take(folder: first.id, path: "Camera uploads/Test iPhone", workspace: nil, now: 1)
        l.add(o)
        for f in lists() { drime.purge(f.id) }
        drime.add(DeviceList.name, (try? l.data()) ?? Data(), mime: "application/json", in: camera())
        try await look()
        expect(!devices.claimed && engine.deviceFolder.isEmpty && ledger.record(local: a) != nil, "the folder is the other one's, what is backed up stays so")
        let folders = drime.files.filter(\.folder).count
        try await look()
        expect(drime.files.filter(\.folder).count == folders, "no folder is made before there is something to put in it")
        let b = await photo()
        drime.numbersTakenNames = true
        await backUp([b])
        drime.numbersTakenNames = false
        let second = top(b)
        expect(second != nil && second?.id != first.id && said()?[mine]?.folderID == second?.id, "a folder of its own with the next photo")
        expect(said()?["0-other"]?.folderID == first.id && lists().count == 1, "the other device's entry is untouched, in one list")

        // the same name and size in the other device's folder
        let c = await photo(), size = await bytes(c), n = asset(c).flatMap { PHAssetResource.assetResources(for: $0).first?.originalFilename } ?? ""
        let taken = Int64((asset(c)?.creationDate?.timeIntervalSince1970 ?? 0) * 1000)
        let twin = drime.add(n, Data(size.reversed()), mime: "image/jpeg", in: first.id, modified: taken - 40 * 86_400_000)
        try await look()
        expect(ledger.record(local: c) == nil && !size.isEmpty, "of another day: another photo")
        drime.change(twin.id) { $0.modified = taken }
        try await look()
        expect(ledger.record(local: c)?.entryID == twin.id, "of the same moment: the same photo")

        begin("Library in a workspace")
        place.choose(library: 8, name: "Team")
        await reinstall()
        try await look()
        expect(ledger.cloud.isEmpty && !drime.files.contains { $0.workspace == 8 && $0.folder }, "empty, and nothing is made by looking")
        await backUp([a])
        let e = ledger.record(local: a).flatMap { drime.file($0.entryID) }
        expect(e?.workspace == 8 && top(a)?.workspace == 8 && said(8)?[mine]?.folderID == top(a)?.id, "photo, folder and list of devices are in it")
        expect(!DrimeAPI.shared.workspaces.contains(0), "nothing is looked for in the personal space")
        place.choose(library: 0, name: nil)
        await reinstall()
        try await look()
        expect(!ledger.cloud.isEmpty && !ledger.cloud.values.contains { $0.workspace == 8 }, "and the other way round")
        place.forget(); devices.forget()
    }

    /// Deleted in Apple's Photos: to Drime's trash as well, unless another device still needs it or can't say so
    static func galleryDeletions() async throws {
        begin("Deleted in Photos")
        let gallery = GalleryDeletions.shared, other = "0-other"
        func trashed(_ e: Int64?) -> Bool { e.flatMap { drime.file($0) }?.trashed == true }
        func entry(_ l: String) -> Int64? { ledger.record(local: l)?.entryID }
        func lists() -> [FakeDrime.File] { drime.files.filter { RelianceList.matches($0.name) && !$0.trashed } }
        func own() -> RelianceList? { lists().compactMap { RelianceList.read($0.data) }.last { $0.device == Devices.shared.id } }
        func says(freed: Set<Int64> = [], uses: Set<Int64> = []) {
            for f in lists() where f.name == RelianceList.name(other) { drime.purge(f.id) }
            var l = RelianceList(device: other)
            l.freed = freed; l.uses = uses; l.at = Date().timeIntervalSince1970
            drime.add(RelianceList.name(other), (try? l.data()) ?? Data(), mime: "application/json", in: camera())
        }
        /// (the app looks by itself at the same time: then this one returns at once)
        func until(_ done: () -> Bool) async {
            for _ in 0..<30 { await gallery.look(); if done() { return }; try? await Task.sleep(for: .milliseconds(200)) }
        }
        /// The way Photos does it, not the app
        func deleteInPhotos(_ lids: [String]) async throws {
            await active()
            let list = lids.compactMap(asset) as NSArray
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(list) }
            for _ in 0..<20 where lids.contains(where: inPhotos) { try? await Task.sleep(for: .milliseconds(200)) }
            await index.linkCopies()
        }
        await reinstall()
        try await list()
        await gallery.read()
        let byItself = GalleryDeletions.byItself
        defer { GalleryDeletions.pause = GalleryRules.pause; GalleryDeletions.byItself = byItself }
        GalleryDeletions.byItself = { true }

        // another device of this library says nothing yet
        let a = await photo(), i = id(a)
        await backUp([a])
        let e = entry(a)
        expect(e != nil && Devices.shared.others.contains { $0.id == other }, "two devices in this library")
        try await deleteInPhotos([a])
        expect(ledger.vanished[a] != nil && !shown(i) && !shown(HiddenRules.cloudID(e ?? 0)), "noticed, and out of the library")
        await until { true }
        expect(!trashed(e) && gallery.asking.isEmpty, "nothing happens in the first hour")
        GalleryDeletions.pause = 0
        await until { !gallery.asking.isEmpty }
        expect(gallery.asking == [a] && !gallery.many && gallery.silent.map(\.id) == [other] && !trashed(e), "an older version on the other device: asked")
        says()
        await until { trashed(e) }
        expect(trashed(e) && ledger.record(local: a) == nil && gallery.asking.isEmpty, "the other one doesn't need it: into the trash")

        // recovered (a new photo stands for the one that came back: a test can't recover in Photos)
        let back = await photo()
        if var v = ledger.vanished[a] { v.photos = [back]; ledger.save(v) } else { expect(false, "noted for a recovery") }
        await until { ledger.vanished[a] == nil }
        expect(!trashed(e) && entry(a) == e, "its file is back")
        // that record has no photo, and nobody knows why
        await index.linkCopies(); await until { !gallery.missing.isEmpty }
        expect(gallery.missing.contains(a) && !trashed(e), "gone without a proof: only offered")
        gallery.keep([a])
        try await look()
        expect(ledger.record(local: a) == nil && !trashed(e) && shown(HiddenRules.cloudID(e ?? 0)), "kept: shown as only in Drime")

        // removed by the app
        let b = await photo()
        await backUp([b])
        let eb = entry(b)
        if let x = asset(b) { await active(); try await FreeUp.deleteFromLibrary([x]) }
        await index.linkCopies(); await until { gallery.missing.contains(b) }
        expect(ledger.vanished[b] == nil && !trashed(eb), "the app's own removal is no deletion")
        await gallery.delete([b]); await until { trashed(eb) }
        expect(trashed(eb), "with the owner's word it goes")

        // freed on the other device; needed there
        let c = await photo(), d = await photo()
        await backUp([c, d])
        let ec = entry(c), ed = entry(d)
        says(freed: [ec ?? 0], uses: [ed ?? 0])
        try await deleteInPhotos([c, d])
        await until { ledger.record(local: c) == nil }
        await index.linkCopies()
        expect(!trashed(ec) && ledger.vanished[c] == nil && shown(HiddenRules.cloudID(ec ?? 0)), "freed there: stays, as only in Drime")
        expect(!trashed(ed) && ledger.vanished[d] != nil, "needed there: waits")
        says()
        await until { trashed(ed) }
        expect(trashed(ed), "no longer needed: goes")

        // one of its files lies in the other device's folder
        let f = await photo()
        await backUp([f])
        let ef = entry(f), place = Devices.shared.others.first { $0.id == other }?.folderID
        let theirs = drime.add("THEIRS_\(count).JPG", picture(count, "theirs"), mime: "image/jpeg", in: place)
        try await look()
        if var r = ledger.record(local: f) { r.alternates = (r.alternates ?? []) + [theirs.id]; ledger.save(r) }
        try await deleteInPhotos([f])
        await until { trashed(ef) }
        expect(place != nil && trashed(ef) && !trashed(theirs.id), "the file in the other device's folder stays")

        // the small copy of a freed photo
        let g = await photo(), small = await photo()
        await backUp([g])
        let eg = entry(g)
        if let x = asset(g), var r = ledger.record(local: g) {
            r.snapshot = FreeUp.snapshot(x, r); r.freed = true; r.standIn = small; ledger.save(r)
            await active(); try await FreeUp.deleteFromLibrary([x])
        } else { expect(false, "backed up") }
        await until { own()?.freed.contains(eg ?? 0) == true }
        expect(own()?.freed.contains(eg ?? 0) == true, "the other devices know that it is freed")
        try await deleteInPhotos([small])
        expect(ledger.vanished[g]?.smallCopy == true, "its small copy counts like the photo")
        await until { trashed(eg) }
        expect(trashed(eg) && ledger.record(local: g) == nil, "and its original goes")

        // with the backup off nothing goes by itself
        says()
        GalleryDeletions.byItself = { false }
        let o = await photo()
        await backUp([o])
        let eo = entry(o)
        try await deleteInPhotos([o])
        await until { !gallery.asking.isEmpty }
        expect(gallery.asking == [o] && !gallery.many && !trashed(eo), "backup off: asked")
        GalleryDeletions.byItself = { true }
        await until { trashed(eo) }
        expect(trashed(eo), "on again: it goes")

        // deleted in the app, and brought back from Drime's trash: never taken for a deletion in Photos
        let p = await photo()
        await backUp([p])
        let ep = entry(p)
        await active(); try await Actions.delete([id(p)])
        await index.linkCopies()
        expect(trashed(ep), "deleted in the app")
        drime.change(ep ?? 0) { $0.trashed = false }
        try await look()
        await until { false }
        // (it stays noted for a while: recovered in Photos, it would get its file back)
        expect(!trashed(ep) && ledger.vanished[p].map { $0.trashed != nil } ?? true && !gallery.open.contains(p), "brought back: stays")

        // what this device freed before it was installed again stays said
        for x in lists() where x.name != RelianceList.name(other) { drime.purge(x.id) }
        var was = RelianceList(device: Devices.shared.id ?? ""); was.freed = [987_654]; was.uses = [987_655]; was.at = 1
        drime.add(RelianceList.name(was.device), (try? was.data()) ?? Data(), mime: "application/json", in: camera())
        // with access to some photos only, a photo is hidden: what can't be seen stays in use
        let seesAll = GalleryDeletions.seesAll
        defer { GalleryDeletions.seesAll = seesAll }
        GalleryDeletions.seesAll = { false }
        for first in [true, false] {
            if first { gallery.forget() }
            try await gallery.announce([])
            expect(own()?.uses.contains(987_655) == true && (own()?.at ?? 0) > 1, "some photos only, \(first ? "the first list" : "a later one"): nothing is taken out")
        }
        GalleryDeletions.seesAll = seesAll
        // (again as it was before)
        for x in lists() where x.name != RelianceList.name(other) { drime.purge(x.id) }
        drime.add(RelianceList.name(was.device), (try? was.data()) ?? Data(), mime: "application/json", in: camera())
        gallery.forget(); await gallery.read()
        await until { (own()?.at ?? 0) > 1 }
        expect(own()?.freed.contains(987_654) == true && (own()?.at ?? 0) > 1, "what an earlier installation freed stays in the list")
        expect(own()?.uses.contains(987_655) == false, "with every photo in sight, what is no longer used goes out of it")

        // the owner says that the other device is not used any more
        for x in lists() where x.name == RelianceList.name(other) { drime.purge(x.id) }
        let h = await photo()
        await backUp([h])
        let eh = entry(h)
        try await deleteInPhotos([h])
        await until { !gallery.asking.isEmpty }
        expect(gallery.asking == [h] && !trashed(eh), "asked again")
        try await gallery.unused(other)
        await until { trashed(eh) }
        expect(trashed(eh) && own()?.unused[other] != nil, "no longer used: it has no say")

        // Two photos share one file, and iOS doesn't give one of them: as in Apple's locked Hidden album. (Here the app took it away.)
        let q = await photo(), twin = await photo()
        await backUp([q])
        let eq = entry(q)
        if var r = ledger.record(local: q), let x = asset(twin) {
            r.localID = twin; r.assetID = id(twin); ledger.save(r)
            await active(); try await FreeUp.deleteFromLibrary([x])
        } else { expect(false, "backed up") }
        try await deleteInPhotos([q])
        await until { ledger.record(local: q) == nil }
        expect(ledger.record(local: q) == nil && !trashed(eq) && ledger.record(local: twin) != nil, "a photo that isn't given keeps the file it shares")
        if var r = ledger.record(local: twin) { r.alternates = [theirs.id]; ledger.save(r) }
        try await gallery.announce([])
        expect(own()?.uses.contains(theirs.id) == true, "and stays in use for the other devices")
        await until { gallery.missing.contains(twin) }
        expect(gallery.missing.contains(twin) && !gallery.asking.contains(twin), "listed as not found, apart from the deleted ones")
        gallery.keep([twin])

        // the other Fotos app on this iPhone hid it, and this one is used again
        let s = await photo()
        await backUp([s])
        let es = entry(s) ?? 0
        for x in lists() where x.name != RelianceList.name(other) { drime.purge(x.id) }
        var theOther = RelianceList(device: Devices.shared.id ?? ""); theOther.freed = [es]; theOther.at = Date().timeIntervalSince1970
        gallery.startAfresh(); await gallery.read()
        drime.add(RelianceList.name(theOther.device), (try? theOther.data()) ?? Data(), mime: "application/json", in: camera())
        try await deleteInPhotos([s])
        await until { ledger.record(local: s) == nil }
        await index.linkCopies()
        expect(ledger.record(local: s) == nil && !trashed(es) && shown(HiddenRules.cloudID(es)), "freed by the other app on this iPhone: stays, as only in Drime")
        try await gallery.announce([])
        expect(own()?.freed.contains(es) == true, "and stays said")

        // hidden in Fotos, deleted in Photos, kept in Drime: still hidden
        GalleryDeletions.byItself = { false }
        let u = await photo(), iu = id(u)
        await backUp([u])
        let eu = entry(u) ?? 0
        let listed = index.item(iu)?.asset
        expect(listed.map { index.current([$0]).count } == 1 && index.shows(iu), "a list of a page has it")
        ledger.setHidden(iu, true)
        await index.linkCopies()
        expect(listed.map { index.current([$0]).isEmpty } == true && !index.shows(iu), "hidden: gone from the lists of all pages, and from the map")
        try await deleteInPhotos([u])
        await until { gallery.asking.contains(u) }
        gallery.keep([u])
        await index.linkCopies()
        expect(ledger.record(local: u) == nil && ledger.extra(HiddenRules.cloudID(eu)).hidden == true && !shown(HiddenRules.cloudID(eu)), "kept in Drime: a hidden one stays hidden")
        GalleryDeletions.byItself = { true }

        // Drime's answer is lost, and the photo is recovered before Drime could be asked again
        let w = await photo()
        await backUp([w])
        let ew = entry(w)
        drime.loses = "file-entries/delete"
        try await deleteInPhotos([w])
        await until { trashed(ew) }
        expect(trashed(ew) && ledger.record(local: w) != nil && gallery.waiting > 0, "moved to the trash, but the app doesn't know")
        drime.refuse = ""       // not reached again until the photo is back
        drime.loses = nil
        let again = await photo()
        if var v = ledger.vanished[w] { v.photos = [again]; ledger.save(v) } else { expect(false, "noted before Drime was asked") }
        for d in ledger.departures.values { var d = d; for i in d.items.indices where d.items[i].records == [w] { d.items[i].photos = [again] }; ledger.save(d) }
        drime.refuse = nil
        await Departures.finish()
        await until { ledger.vanished[w] == nil }
        expect(!trashed(ew) && entry(w) == ew && ledger.departures.isEmpty, "its file is out of the trash again")
        ledger.remove(local: w)

        for x in lists() { drime.purge(x.id) }
        gallery.forget()
    }

    /// Date and place of a freed photo and of one that is only in Drime (#297)
    static func correctedDates() async throws {
        begin("Date and place in Drime")
        let a = await photo(), i = id(a), small = await photo()
        await backUp([a])
        guard let x = asset(a), var r = ledger.record(local: a), let was = x.creationDate else { return expect(false, "backed up") }
        r.snapshot = FreeUp.snapshot(x, r); r.freed = true; r.standIn = small; ledger.save(r)
        await active(); try await FreeUp.deleteFromLibrary([x])
        let c = drime.add("ONLY_\(count).JPG", picture(count, "only"), mime: "image/jpeg", in: drime.file(r.entryID)?.parent, modified: 1_400_000_000_000)
        try await look()
        let ci = HiddenRules.cloudID(c.id)
        guard let before = index.item(ci)?.taken, index.item(i)?.isLocal == false else { return expect(false, "both are in the library") }
        try await Actions.update([i, ci], ["dateTimeRelative": 60])
        await index.linkCopies()
        expect(index.item(i).map { abs($0.taken.timeIntervalSince(was) - 3600) < 1 } == true && index.item(ci).map { abs($0.taken.timeIntervalSince(before) - 3600) < 1 } == true, "an hour later, both")
        expect(asset(small)?.creationDate.map { abs($0.timeIntervalSince(was) - 3600) < 1 } == true, "the small copy in Photos, too")
        try await Actions.update([i, ci], ["latitude": 48.1, "longitude": 11.5])
        try await look()
        expect([i, ci].allSatisfy { index.item($0)?.latitude == 48.1 && index.item($0)?.longitude == 11.5 }, "a place for both")
        expect(index.item(ci).map { abs($0.taken.timeIntervalSince(before) - 3600) < 1 } == true, "Drime lists the new date")
        try await Actions.update([i, ci], ["latitude": 0.0, "longitude": 0.0])
        await index.linkCopies()
        expect([i, ci].allSatisfy { index.item($0)?.latitude == nil }, "and none again")
        drime.refuse = ""
        do { try await Actions.update([i, ci], ["dateTimeRelative": 60]); expect(false, "offline: refused") } catch { expect((error as? Actions.NotAdjusted)?.count == 2, "offline: said so: \(error)") }
        drime.refuse = nil
        await index.linkCopies()
        expect(index.item(i).map { abs($0.taken.timeIntervalSince(was) - 3600) < 1 } == true, "and nothing changed")
        ledger.remove(local: a); drime.purge(r.entryID); drime.purge(c.id)
    }

    /// Shared without the place and the caption (#300)
    static func cleanPictures() async {
        begin("Shared without the place")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clean-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func make(_ name: String, _ type: UTType, frames: Int = 1) -> URL {
            let f = dir.appendingPathComponent(name)
            guard let d = CGImageDestinationCreateWithURL(f as CFURL, type.identifier as CFString, frames, nil) else { return f }
            for n in 0..<frames {
                guard let i = UIImage(data: picture(900 + n))?.cgImage else { continue }
                CGImageDestinationAddImage(d, i, [kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 48.1, kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitude: 11.5, kCGImagePropertyGPSLongitudeRef: "E"],
                                                  kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCaptionAbstract: "At the lake", kCGImagePropertyIPTCCity: "Munich"],
                                                  kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Camera"],
                                                  kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.2]] as CFDictionary)
            }
            CGImageDestinationFinalize(d)
            return f
        }
        func frames(_ u: URL?) -> Int { u.flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }.map(CGImageSourceGetCount) ?? 0 }
        func model(_ u: URL?) -> String? {
            let p = u.flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
            return (p?[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel] as? String
        }
        /// Which blocks and tags of a file say it
        func captions(_ u: URL?) -> [String] {
            guard let s = u.flatMap({ CGImageSourceCreateWithURL($0 as CFURL, nil) }) else { return ["no file"] }
            var out: [String] = []
            for (block, v) in CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [String: Any] ?? [:] {
                for (field, x) in v as? [String: Any] ?? [:] where "\(x)".contains("At the lake") { out.append("\(block) \(field)") }
            }
            if let m = CGImageSourceCopyMetadataAtIndex(s, 0, nil) {
                CGImageMetadataEnumerateTagsUsingBlock(m, nil, nil) { path, tag in
                    if let x = CGImageMetadataTagCopyValue(tag), "\(x)".contains("At the lake") { out.append(path as String) }
                    return true
                }
            }
            return out.sorted()
        }
        for (name, type) in [("a.jpg", UTType.jpeg), ("b.heic", .heic), ("c.png", .png)] {
            let f = make(name, type)
            expect(CleanPicture.says(f, place: true, caption: false) && CleanPicture.says(f, place: false, caption: true), "\(name): says both")
            var o = ShareOptions(); o.location = false
            let g = await ShareService.prepare(f, o)
            expect(g.map { !CleanPicture.says($0, place: true, caption: false) && CleanPicture.says($0, place: false, caption: true) } == true, "\(name): only the place is gone")
            if name != "c.png" { expect(model(g) == "Camera", "\(name): the camera is still said") }
            o.captions = false
            var h: URL?
            if let g { h = await ShareService.prepare(g, o) }
            expect(h.map { !CleanPicture.says($0, place: true, caption: true) } == true, "\(name): now the caption, too – it stands in \(captions(g)) and \(captions(h))")
        }
        let gif = make("d.gif", .gif, frames: 3)
        var o = ShareOptions(); o.location = false; o.captions = false; o.compatible = true
        let out = await ShareService.prepare(gif, o)
        expect(frames(out) == 3 && out?.pathExtension == "gif", "a GIF still moves: \(frames(out)) frames")
        let odd = dir.appendingPathComponent("e.dng")
        try? Data("no picture".utf8).write(to: odd)
        o.compatible = false
        let none = await ShareService.prepare(odd, o)
        expect(none == nil, "what can't be read does not go out")
    }

    /// What Fotos for Android keeps in "fotos-android.json", and what this iPhone says there
    static func androidNotes() async throws {
        begin("Favorites, captions and albums of Android")
        let notes = AndroidNotes.shared, api = ImmichClient.shared
        func files() -> [FakeDrime.File] { drime.files.filter { LibraryNotes.matches($0.name) && !$0.trashed } }
        func said() -> LibraryNotes { files().compactMap { LibraryNotes.read($0.data) }.last ?? LibraryNotes() }
        func about(_ field: String, _ e: Int64) -> DeviceValue? { said().said(field, .init(main: e), [:])?.value }
        func trips() -> LibraryNotes.Album? { said().albums.first { $0.id == "11" } }
        func give(_ d: Data) -> FakeDrime.File { drime.add(LibraryNotes.name, d, mime: "application/json", in: camera()) }
        func seen(_ item: String) -> Bool { index.item(item)?.asset.isFavorite == true }
        notes.forget()
        await reinstall()
        try await list()
        let a = await photo(), b = await photo()
        await backUp([a, b])
        let far = drime.add("PXL_20260101.jpg", picture(601), mime: "image/jpeg", in: camera(), modified: 1_300_000_000_000)
        try await look()
        let ia = id(a), ib = id(b), cloud = PhotoIndex.cloudID(far.id)
        guard let ea = ledger.record(local: a)?.entryID, let eb = ledger.record(local: b)?.entryID, index.item(cloud) != nil else { return expect(false, "three photos") }
        try await Actions.update([ib], ["isFavorite": true, "description": "Written here"])
        await index.linkCopies()
        await notes.sync()
        expect(files().isEmpty, "no Android phone: nothing is made in Drime")

        _ = give(Data("""
            {"version": 1, "later": {"x": [1, 2]}, "photos": {
              "\(ea)": {"favorite": [true, 100.5], "description": ["Goa", 100.5], "rating": [4, 100.5]}, "\(far.id)": {"favorite": [true, 100.5]}},
             "albums": {"11": {"name": ["Trip", 100.5], "created": [1700000000000, 100.5], "photos": {"\(ea)": [true, 100.5], "\(far.id)": [true, 100.5], "999999": [true, 100.5]}}}}
            """.utf8))
        await notes.sync()
        expect(asset(a)?.isFavorite == true && seen(ia) && ledger.extra(ia).caption == "Goa", "a favorite and a caption of the other phone, the first also in Photos")
        expect(seen(cloud), "also for a photo that is only in Drime")
        expect(seen(ib) && about("favorite", eb) == .bool(true) && about("description", eb) == .string("Written here"), "and the ones from here for it")
        expect(about("rating", ea) == .int(4) && files().count == 1 && files().first.map { String(decoding: $0.data, as: UTF8.self).contains("\"later\"") } == true, "what this app doesn't know stays")
        guard let trip = try await api.albums().first(where: { $0.albumName == "Trip" }) else { return expect(false, "its album") }
        let inside = try await api.albumAssets(trip.id).map(\.id)
        expect(trip.assetCount == 2 && Set(inside) == [ia, cloud], "its album, with the photo that is not on this iPhone: \(inside.count)")

        let before = files().map(\.id)
        await notes.sync()
        expect(files().map(\.id) == before, "nothing new: nothing is sent")
        try await Actions.update([ia], ["isFavorite": false])
        await index.linkCopies()
        await notes.sync()
        expect(about("favorite", ea) == .bool(false) && asset(a)?.isFavorite == false, "taken away here, also there")

        // the other phone writes at the same time, and one copy is damaged
        // (Drime holds one file of a name: the damaged one has the real one, the other phone's got a number)
        var n = said()
        for f in files() { drime.purge(f.id) }
        let later = Date().timeIntervalSince1970 + 50
        n.say("favorite", .bool(true), .init(main: ea), [:], now: later); n.say("description", .null, .init(main: ea), [:], now: later)
        drime.add("fotos-android (1).json", try n.data(), mime: "application/json", in: camera())
        let bad = give(Data("{\"version\": 1, \"pho".utf8))
        await notes.sync()
        expect(asset(a)?.isFavorite == true && ledger.extra(ia).caption == nil, "changed there again")
        expect(files().count == 2 && drime.file(bad.id)?.trashed == false, "one file, and the damaged one where it was: \(files().map(\.name))")
        drime.purge(bad.id)

        begin("Album of Android, changed here")
        let c = await photo(), ic = id(c)
        try await api.updateAlbum(trip.id, ["albumName": "Journey"])
        try await api.addToAlbum(trip.id, [ib, ic])
        try await api.removeFromAlbum(trip.id, [cloud])
        await notes.sync()
        expect(trips()?.name == "Journey" && trips()?.photos == [ea, eb, 999_999], "name and photos: \(trips()?.photos.count ?? -1)")
        expect(Set(try await api.albumAssets(trip.id).map(\.id)) == [ia, ib, ic], "a photo that is not in Drime yet is in it here")
        await backUp([c])
        try await look()
        await notes.sync()
        expect(ledger.record(local: c).map { trips()?.photos.contains($0.entryID) == true } == true, "and there after its backup")
        ExcludedAlbums.shared.set(trip.id, true)
        await notes.sync()
        await index.linkCopies()
        expect(trips()?.excluded == true && index.leftOut.ids.contains(ia), "out of All Photos, for all devices")
        try await api.deleteAlbum(trip.id)
        await notes.sync()
        expect(trips() == nil && !ExcludedAlbums.shared.ids.contains(trip.id) && shown(ia) && shown(ic), "the album is gone, its photos stay")

        begin("Albums of Apple's Photos on Android")
        let old = Set(try await api.albums().map(\.id))      // (of a first try)
        guard let ec = ledger.record(local: c)?.entryID, let made = try? await Albums.create("Berlin", assets: [ia, ib]) else { return expect(false, "an album in Photos") }
        func berlin() -> [LibraryNotes.Album] { said().albums.filter { $0.name.hasPrefix("Berlin") } }
        func inIt() -> Set<String> {
            var s = Set<String>()
            PHAsset.fetchAssets(in: made.collection, options: nil).enumerateObjects { x, _, _ in s.insert(x.localIdentifier) }
            return s
        }
        await notes.sync()
        expect(berlin().count == 1 && berlin()[0].photos == [ea, eb] && berlin()[0].apple, "Android has it: \(berlin().first?.photos.count ?? -1)")
        guard let key = berlin().first?.id else { return }
        n = said()
        let then = Date().timeIntervalSince1970 + 100
        n.set(album: key, [eb], inside: false, now: then); n.set(album: key, [ec, far.id], inside: true, now: then); n.set(album: key, "name", .string("Berlin 2026"), now: then)
        _ = give(try n.data())
        await notes.sync()
        await index.linkCopies()
        await notes.sync()
        expect(inIt() == [a, c], "taken out and put in there, so in Photos: \(inIt().count)")
        let named = try await api.albums().filter { $0.albumName.hasPrefix("Berlin") && !old.contains($0.id) }
        expect(named.count == 1 && named.first?.albumName == "Berlin 2026" && named.first?.id == made.id, "renamed, and not there twice")
        expect(Set(try await api.albumAssets(made.id).map(\.id)) == [ia, ic, cloud], "with the photo that is only in Drime")
        try await api.removeFromAlbum(made.id, [cloud])
        await notes.sync()
        expect(berlin().first?.photos == [ea, ec], "taken out here")
        try await api.addToAlbum(made.id, [cloud, ib])
        await index.linkCopies()
        await notes.sync()
        expect(berlin().first?.photos == [ea, eb, ec, far.id] && inIt() == [a, b, c], "put in here")
        notes.forget()
        await notes.sync()
        expect(berlin().map(\.id) == [key] && berlin().first?.photos == [ea, eb, ec, far.id], "after a reinstall: the same entry")
        for f in files() { drime.purge(f.id) }
        notes.forget()
    }

    /// For the app with the new ID: what the open databases hold is in the file. (Two real apps: scripts/check-move-apps.sh)
    static func moving() async throws {
        begin("Move to the new app")
        try await list()
        let a = await photo()
        await backUp([a])
        ledger.updateExtra(id(a)) { $0.caption = "At the lake" }
        // this test's Drime has no account of its own: what a sign-in notes
        let d = UserDefaults.standard, account = d.data(forKey: "drime.account"), sample = Data("sample".utf8)
        d.set(sample, forKey: "drime.account")
        DrimeAPI.resting = true
        defer { DrimeAPI.resting = false; d.set(account, forKey: "drime.account") }
        expect(!DrimeAPI.shared.isConnected, "nothing is sent meanwhile")
        let file = try await MoveArchive.export(previews: true) { _ in }
        DrimeAPI.resting = false
        expect(DrimeAPI.shared.isConnected, "goes on afterwards")
        do { try await MoveArchive.take(file) { _ in }; expect(false, "an app in use takes nothing over") } catch { expect(!MoveArchive.ready, "an app in use stays as it is") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("move-test"), build = Int(AppInfo.build.split(separator: ".").first ?? "") ?? 0
        let info = try MoveBox.unpack(file, into: dir, build: build) { _, d in
            let s = try PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any]
            expect(s?["devices.id"] as? String == Devices.shared.id, "the device")
            expect(s?["drime.account"] as? Data == sample, "whose library it is")
        }
        expect(info.photos.contains { inPhotos($0) }, "photos to know the iPhone by")
        var db: OpaquePointer?, st: OpaquePointer?
        sqlite3_open(dir.appendingPathComponent("support/Drime/library.sqlite").path, &db)
        sqlite3_prepare_v2(db, "SELECT count(*) FROM backup", -1, &st, nil)
        expect(sqlite3_step(st) == SQLITE_ROW && Int(sqlite3_column_int(st, 0)) == ledger.records.count && !ledger.records.isEmpty, "every backup record")
        sqlite3_finalize(st); sqlite3_close(db)
        MoveBox.clear(dir); MoveArchive.discard()
    }

    static func afterReinstall() async throws {
        begin("Reinstall")
        await HiddenSync.sync()
        let all = manifest()?.entries ?? []
        expect(all.count >= 8, "hidden photos so far: \(all.count)")
        func check(_ what: String) {
            let seen = all.filter { e in index.items.values.contains { !$0.asset.isHidden && ($0.entryID == e || $0.asset.id == HiddenRules.cloudID(e)) } }
            expect(seen.isEmpty, "\(what): \(seen.count) of \(all.count) shown")
            expect(index.hiddenIDs.count > 0, "\(what): in Hidden")
        }
        await reinstall()
        drime.refuse = "download"   // the library can be listed, but not the hidden list
        do { try await list(); expect(false, "the listing has to wait for the hidden list") } catch { expect(ledger.cloud.isEmpty, "nothing shown before the hidden list was read") }
        drime.refuse = nil
        try await list()
        check("first listing")

        begin("List of version 2.0.11")
        var v1 = HiddenManifest(); v1.version = 1; v1.entries = all; v1.marks = nil
        for f in lists { drime.purge(f.id) }
        var older = v1; older.entries = Array(all.prefix(1))
        writeList(older, at: Date().timeIntervalSince1970 - 100)   // every change left another copy
        writeList(v1, at: Date().timeIntervalSince1970 - 50)
        await reinstall()
        try await list()
        check("first listing")
        expect(lists.count == 1 && manifest()?.marks?.count == manifest()?.entries.count, "one list, with the time of each change")
        expect(Set(manifest()?.entries ?? []).isSuperset(of: all), "nothing fell off")

        begin("List that can't be read")
        for f in lists { drime.purge(f.id) }
        let bad = drime.add(HiddenListFile.name, Data("{\"version\":2,\"ent".utf8), mime: "application/json", in: camera())
        await HiddenSync.sync()
        expect(drime.file(bad.id)?.trashed == false, "left where it is")
        expect(Set(lists.compactMap { HiddenManifest.read($0.data) }.last?.entries ?? []).isSuperset(of: all), "a new one beside it")
        // the same after a reinstall: said, and what is hidden from now on is kept in a list of its own
        for f in lists where f.id != bad.id { drime.purge(f.id) }
        await reinstall()
        try await list()
        expect(HiddenSync.unreadable, "said in Hidden")
        guard let e = all.first(where: { index.item(HiddenRules.cloudID($0)) != nil }) else { expect(false, "a photo in Drime"); return }
        _ = await hide([HiddenRules.cloudID(e)])
        await HiddenSync.sync()
        expect(drime.file(bad.id)?.trashed == false && manifest()?.entries == [e], "a list of its own beside it")
        expect(!HiddenSync.unreadable, "and no longer said")
    }
}
#endif
