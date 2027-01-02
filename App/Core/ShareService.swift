import SwiftUI
import UIKit
import ImageIO
import AVFoundation
import UniformTypeIdentifiers

/// Teilen wie in Fotos: lädt die Originale (inkl. Bearbeitung) als Dateien und öffnet das System-Teilen-Fenster.
/// Ein reiner Link ginge nicht – der Server verlangt Anmeldung.
///
/// Many items at once must not hang the phone: every item is prepared as a file in its own share folder (never
/// held in memory as `Data`), two at a time, rewriting (options) one at a time off the main thread. A progress
/// sheet with Cancel shows while it runs; the folder is removed once the share sheet has closed, and the Drime
/// originals cache is trimmed afterwards.
@MainActor
enum ShareService {
    /// Items prepared at the same time (downloads from Drime / copies out of Photos)
    private static let parallel = 2
    /// The share being prepared (one at a time)
    private typealias Prepared = (id: String, url: URL)
    private static var current: Task<[Prepared], Never>?

    /// Folder of the share folders (one per share, removed when its share sheet closes)
    nonisolated static var root: URL {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["HR_VIEWER_SAMPLE"] == "cloud" {
            return URL(fileURLWithPath: "/tmp/hr-share", isDirectory: true)
        }
        #endif
        return FileManager.default.temporaryDirectory.appendingPathComponent("teilen", isDirectory: true)
    }

    private nonisolated static let lock = NSLock()
    /// The folder in use, however old it gets
    nonisolated(unsafe) private static var kept: String?

    static var freeSpace: Int64 {
        (try? FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? .max
    }

    /// Leftovers of earlier shares (folders not changed for `age` seconds).
    nonisolated static func removeStaleFiles(olderThan age: TimeInterval) {
        let fm = FileManager.default
        guard let list = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let now = Date(), inUse: String? = lock.withLock { Self.kept }
        for u in list where u.lastPathComponent != inUse {
            let d = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(d) > age { try? fm.removeItem(at: u) }
        }
    }

    static func share(_ ids: [String], app: AppModel) async {
        guard !ids.isEmpty else { return }
        guard current == nil else { return }   // the progress sheet of the running share is on screen
        // every copy lies on this iPhone until it is handed over
        let need = AlbumShare.bytes(ids), free = Self.freeSpace
        guard need + 500_000_000 < free else {
            Haptics.error()
            app.toast(String(localized: "The copies need \(need.formatted(.byteCount(style: .file))), and only \(free.formatted(.byteCount(style: .file))) are free on this iPhone. Share a link instead, or fewer photos."))
            return
        }
        let o = ShareOptions.saved
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        lock.withLock { kept = dir.lastPathComponent }
        // the iPhone must not fall asleep over a big album
        ScreenAwake.set(.share, true)
        defer { ScreenAwake.set(.share, false) }
        let progress = ShareProgress(total: ids.count)
        let work = Task { await Self.prepareAll(ids, o, dir, progress) }
        current = work
        progress.cancel = { work.cancel() }
        // a single photo on this iPhone is ready at once: the sheet only shows when it takes a moment
        let sheet = Task {
            try? await Task.sleep(for: .milliseconds(ids.count > 1 ? 150 : 500))
            if !Task.isCancelled { Self.showProgress(progress) }
        }
        let files = await work.value
        sheet.cancel()
        await hideProgress()
        current = nil
        let cancelled = work.isCancelled
        Task.detached(priority: .utility) { MediaSource.shared.trimOriginals() }
        guard !cancelled, !files.isEmpty else {
            try? FileManager.default.removeItem(at: dir)
            if !cancelled { app.toast(String(localized: "Could not prepare for sharing")) }
            return
        }
        if files.count < ids.count {
            app.toast(String(localized: "\(ids.count - files.count) items could not be prepared"))
        }
        present(files.map(\.url), removing: dir, sharedIDs: files.map(\.id))
    }

    /// All items, `parallel` at a time, in their original order.
    private static func prepareAll(_ ids: [String], _ o: ShareOptions, _ dir: URL, _ progress: ShareProgress) async -> [Prepared] {
        var out = [URL?](repeating: nil, count: ids.count)
        await withTaskGroup(of: (Int, URL?).self) { g in
            var next = 0
            while next < min(Self.parallel, ids.count) {
                let i = next
                g.addTask { let u = await Self.prepareOne(ids[i], i, o, dir, progress); return (i, u) }
                next += 1
            }
            while let r = await g.next() {
                out[r.0] = r.1
                progress.finished(r.0)
                if next < ids.count, !Task.isCancelled {
                    let i = next
                    g.addTask { let u = await Self.prepareOne(ids[i], i, o, dir, progress); return (i, u) }
                    next += 1
                }
            }
        }
        return out.enumerated().compactMap { i, url in url.map { (ids[i], $0) } }
    }

    /// One item as a file in the share folder: the original from Photos (written as a file) or from Drime (the
    /// cached download, cloned), named like the original, rewritten when the options ask for it.
    private static func prepareOne(_ id: String, _ n: Int, _ o: ShareOptions, _ dir: URL, _ progress: ShareProgress) async -> URL? {
        guard !Task.isCancelled else { return nil }
        let report: @Sendable (Double) -> Void = { fraction in
            Task { @MainActor in progress.received(fraction, for: n) }
        }
        guard let (source, name, temporary) = await original(id, edited: !o.unedited, report) else { return nil }
        let fm = FileManager.default
        guard !Task.isCancelled else {
            if temporary { try? fm.removeItem(at: source) }
            return nil
        }
        // the original's name with the extension of the file really written (an edit may be JPEG or HEIC)
        var stem = (safeFilename(name, fallback: id) as NSString).deletingPathExtension
        if stem.isEmpty { stem = id }
        // A Drime cache path retains the original suffix even if an edited rendition changed format.
        let ext = temporary && !source.pathExtension.isEmpty && source.pathExtension != "bin"
            ? source.pathExtension : (name as NSString).pathExtension
        let base = ext.isEmpty ? stem : "\(stem).\(ext)"
        // Two selected photos can share a name, even after format conversion.
        // Keep separate paths, preserving the original display names for the share sheet.
        let folder = dir.appendingPathComponent(String(n), isDirectory: true)
        let file = folder.appendingPathComponent(base)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            // a copy written for this share is moved; the Drime cache keeps its file (APFS clone, no extra space)
            if temporary { try fm.moveItem(at: source, to: file) } else { try fm.copyItem(at: source, to: file) }
        } catch {
            if temporary { try? fm.removeItem(at: source) }
            return nil
        }
        guard !Task.isCancelled else { return nil }   // the folder is removed by `share`
        if o.needsProcessing {
            await Self.rewriteGate.enter()
            let done = Task.isCancelled ? nil : await Self.prepare(file, o)
            await Self.rewriteGate.leave()
            // Never fall back to the unfiltered original when metadata removal fails.
            return done
        }
        return file
    }

    /// The original, however long it takes. A connection that breaks, or an app that was in the background for a while,
    /// is no reason to leave a photo out: it waits and goes on (big files where they stopped).
    private static func original(_ id: String, edited: Bool, _ report: @escaping @Sendable (Double) -> Void) async -> (url: URL, name: String, temporary: Bool)? {
        var tries = 0
        while !Task.isCancelled {
            do { return try await MediaSource.shared.namedOriginal(id, edited: edited, progress: report) } catch {
                let away = UIApplication.shared.applicationState != .active || Connectivity.shared.serverOffline
                if !away {
                    tries += 1
                    switch error {
                    case DrimeError.http(429, _), DrimeError.http(408, _): break
                    case DrimeError.http(let c, _) where c < 500: return nil
                    case DrimeError.invalidResponse, DrimeError.notConnected: return nil
                    case let e as CocoaError where e.code == .fileWriteOutOfSpace: return nil
                    default: break
                    }
                    if tries >= 5 { return nil }
                }
                if !away { try? await Task.sleep(for: .seconds(min(10, 1 << tries))) }
                await Connectivity.shared.untilBack()
            }
        }
        return nil
    }

    /// Rewriting decodes the whole picture: one at a time
    private static let rewriteGate = ShareGate()

    /// The file as the options ask for it, in place of the one given (with the extension of the new format).
    /// Off the main thread. nil: it could not be done, and the file as it was must not go out instead.
    nonisolated static func prepare(_ file: URL, _ o: ShareOptions) async -> URL? {
        let kind = UTType(filenameExtension: file.pathExtension.lowercased())
        let isMovie = kind.map { $0.conforms(to: .movie) || $0.conforms(to: .video) } ?? false
        let new: URL?
        if isMovie { new = await rewriteMovie(file, o) } else { new = autoreleasepool { rewritePicture(file, o) } }
        return new.flatMap { replace(file, with: $0) }
    }

    /// Temporary output next to the input
    nonisolated private static func scratch(_ file: URL, ext: String) -> URL {
        file.deletingLastPathComponent().appendingPathComponent(".out-\(UUID().uuidString).\(ext)")
    }

    /// The rewritten file takes the input's place and name (extension of the new format).
    nonisolated private static func replace(_ input: URL, with out: URL) -> URL? {
        let fm = FileManager.default
        try? fm.removeItem(at: input)
        var final = input.deletingPathExtension().appendingPathExtension(out.pathExtension)
        if fm.fileExists(atPath: final.path) {
            final = input.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString.prefix(4))-\(final.lastPathComponent)")
        }
        do { try fm.moveItem(at: out, to: final); return final } catch { try? fm.removeItem(at: out); return nil }
    }

    /// Where a caption can stand in a picture's data
    private nonisolated static let captionFields: [(block: CFString, field: CFString)] = [
        (kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCCaptionAbstract),
        (kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFImageDescription),
        (kCGImagePropertyExifDictionary, kCGImagePropertyExifUserComment)]

    /// The place in words, which other apps write beside the coordinates (in IPTC; XMP's fields are read as these, too)
    nonisolated static let placeNames: [CFString] = [
        kCGImagePropertyIPTCCity, kCGImagePropertyIPTCSubLocation, kCGImagePropertyIPTCProvinceState,
        kCGImagePropertyIPTCCountryPrimaryLocationName, kCGImagePropertyIPTCCountryPrimaryLocationCode,
        kCGImagePropertyIPTCContentLocationName, kCGImagePropertyIPTCContentLocationCode]

    /// Decoded and written anew with only the data that may go along. (XMP is not taken over: a place or a caption could be in it, too.)
    nonisolated private static func rewritePicture(_ file: URL, _ o: ShareOptions) -> URL? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil), let format = CGImageSourceGetType(source),
              let picture = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        var data = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        if !o.location {
            data.removeValue(forKey: kCGImagePropertyGPSDictionary)
            if var words = data[kCGImagePropertyIPTCDictionary] as? [CFString: Any] {
                for field in placeNames { words.removeValue(forKey: field) }
                data[kCGImagePropertyIPTCDictionary] = words
            }
        }
        if !o.captions {
            for (block, field) in captionFields {
                guard var fields = data[block] as? [CFString: Any] else { continue }
                fields.removeValue(forKey: field)
                data[block] = fields
            }
        }
        data[kCGImageDestinationLossyCompressionQuality] = 0.92
        let new = scratch(file, ext: o.compatible ? "jpg" : file.pathExtension)
        if let target = CGImageDestinationCreateWithURL(new as CFURL, o.compatible ? UTType.jpeg.identifier as CFString : format, 1, nil) {
            CGImageDestinationAddImage(target, picture, data as CFDictionary)
            if CGImageDestinationFinalize(target) { return new }
        }
        try? FileManager.default.removeItem(at: new)
        return nil
    }

    /// Only the data around the video changes, unless it has to become H.264.
    nonisolated private static func rewriteMovie(_ file: URL, _ o: ShareOptions) async -> URL? {
        let movie = AVURLAsset(url: file)
        let quality = o.compatible ? AVAssetExportPresetHighestQuality : AVAssetExportPresetPassthrough
        guard let export = AVAssetExportSession(asset: movie, presetName: quality) else { return nil }
        export.metadata = ((try? await movie.load(.metadata)) ?? []).filter { item in
            let isPlace = item.commonKey == .commonKeyLocation || item.identifier == .commonIdentifierLocation
                || item.identifier == .quickTimeMetadataLocationISO6709
            let isCaption = item.commonKey == .commonKeyDescription
            return !(isPlace && !o.location) && !(isCaption && !o.captions)
        }
        let same = UTType(filenameExtension: file.pathExtension).map { AVFileType($0.identifier) } ?? .mov
        let new = scratch(file, ext: o.compatible ? "mp4" : file.pathExtension)
        do {
            try await export.export(to: new, as: o.compatible ? .mp4 : same)
            return new
        } catch {
            try? FileManager.default.removeItem(at: new)
            return nil
        }
    }

    /// Teilen-Fenster für fertige Dateien (z. B. Rückblick-Video). `removing`: folder deleted once the sheet has
    /// closed (it can stay open after an activity such as AirDrop; extensions get a few seconds more to read).
    static func present(_ files: [URL], removing dir: URL? = nil, sharedIDs: [String] = []) {
        guard !files.isEmpty, let top = topController() else {
            if let dir { try? FileManager.default.removeItem(at: dir) }
            return
        }
        let vc = UIActivityViewController(activityItems: files, applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = top.view
        if let dir {
            vc.completionWithItemsHandler = { [weak vc] _, completed, _, error in
                if completed, error == nil { RecentStore.add(sharedIDs, to: .recentlyShared) }
                Self.removeWhenClosed(vc, dir)
            }
        }
        top.present(vc, animated: true)
    }

    /// Deletes a share folder once its share sheet is gone (checked every 2 s; leftovers go with `removeStaleFiles`).
    private static func removeWhenClosed(_ vc: UIViewController?, _ dir: URL) {
        if let vc, vc.presentingViewController != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak vc] in Self.removeWhenClosed(vc, dir) }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { try? FileManager.default.removeItem(at: dir) }
    }

    static func topController() -> UIViewController? { AppWindow.key?.rootViewController?.inFront }

    // MARK: Progress

    private static var progressSheet: UIViewController?
    private static var progressAppearing = false

    /// Centred progress dialog with Cancel (stays responsive: the work runs off the main thread).
    static func showProgress(_ p: ShareProgress) {
        guard progressSheet == nil, let top = topController() else { return }
        let host = UIHostingController(rootView: ShareProgressView(progress: p))
        host.isModalInPresentation = true
        host.modalPresentationStyle = .overFullScreen
        host.modalTransitionStyle = .crossDissolve
        host.view.backgroundColor = .clear
        progressSheet = host
        progressAppearing = true
        top.present(host, animated: true) { Self.progressAppearing = false }
    }

    static func close() { Task { await hideProgress() } }
    static func hideProgress() async {
        // dismissing while it is still sliding in would fail
        var waited = 0
        while progressAppearing, waited < 40 { try? await Task.sleep(for: .milliseconds(50)); waited += 1 }
        progressAppearing = false
        guard let vc = progressSheet else { return }
        progressSheet = nil
        guard vc.presentingViewController != nil else { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in vc.dismiss(animated: true) { c.resume() } }
    }
}

private struct ShareProgressView: View {
    let progress: ShareProgress

    var body: some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 0) {
                Text(progress.cancelling ? String(localized: "Cancelling…") : progress.title)
                    .font(.headline)
                    .padding(.horizontal, 14).padding(.top, 28)
                LoadingIndicator(value: progress.value, total: Double(progress.total))
                    .accessibilityIdentifier("share.progress")
                    .accessibilityLabel(String(localized: "Preparing files"))
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40).padding(.bottom, 49)
                Button(role: .cancel) {
                    progress.cancelling = true
                    progress.cancel()
                } label: {
                    Text(String(localized: "Cancel")).lineLimit(1).minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass).controlSize(.large)
                .disabled(progress.cancelling)
                .accessibilityIdentifier("share.cancel")
            }
            .padding([.horizontal, .bottom], 16)
            .frame(maxWidth: 320)
            .glassEffect(.regular, in: .rect(cornerRadius: 34))
            .padding(.horizontal, 20)
        }
    }
}

/// Counts concurrent rewrites (one at a time)
private actor ShareGate {
    private var free = 1
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func enter() async {
        if free > 0 { free -= 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func leave() {
        if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() }
    }
}
