import Foundation
import UniformTypeIdentifiers

/// Sends what the share extension left for the app (`ShareInbox`): when the app opens or iOS wakes it for a backup, and
/// after signing in. A file leaves the iPhone's inbox only once Drime has it.
@MainActor @Observable
final class ShareInboxSender {
    static let shared = ShareInboxSender()

    private(set) var waiting = 0
    private(set) var sending = false
    @ObservationIgnored private var again = false

    func count() {
        guard let dir = AppGroup.shareInbox else { return }
        waiting = ShareInbox.list(in: dir).count
    }

    func send() async {
        if let dir = AppGroup.shareInbox { ShareInbox.sweep(in: dir) }
        count()
        guard waiting > 0 else { return }
        if sending { again = true; return }
        sending = true
        let awake = BackgroundTime.begin("shared items")
        defer { sending = false; awake.end(); count() }
        repeat { again = false; await pass() } while again && !Task.isCancelled
    }

    private func pass() async {
        guard let dir = AppGroup.shareInbox, !BackupEngine.shared.needsConsent else { return }     // which library is not known yet
        var added = false
        for i in ShareInbox.list(in: dir) {
            let api = DrimeAPI.shared
            // meant for another account: stays here, and never goes to this one
            guard api.isConnected, let mine = DrimeAccountStore.account?.id, i.account == nil || i.account == mine else { continue }
            let session = api.accountSession
            do {
                guard let item = try await upload(i, ShareInbox.file(i, in: dir)) else { continue }
                guard api.accountSession == session else { return }
                Ledger.shared.addCloud(item)
                ShareInbox.remove(i, in: dir)
                added = true
            } catch {
                Log.note("share: an item left for the app could not be sent, it waits")
                if error is URLError || error is CancellationError || BackupEngine.stops(error) { break }
            }
        }
        if added { PhotoIndex.shared.ledgerChanged() }
    }

    /// nil: waits for Wi-Fi
    private func upload(_ i: ShareInbox.Item, _ file: URL) async throws -> CloudItem? {
        let api = DrimeAPI.shared
        let (sha, size) = try await Task.detached(priority: .utility) { try BackupEngine.sha256(of: file) }.value
        let taken = Date(timeIntervalSince1970: Double(i.created) / 1000)
        let mime = UTType(filenameExtension: (i.name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        func item(_ e: DrimeEntry, _ folder: String) -> CloudItem {
            CloudItem(entryID: e.id, hash: e.hash, name: e.name, size: size, fileHash: sha, parentID: e.parentId, folder: folder,
                      mime: e.mime ?? mime, captured: nil, modified: taken, thumbnail: nil,
                      workspace: e.workspaceId == 0 ? nil : e.workspaceId)
        }
        if let e = try await api.existing(sha256: sha), try await BackupEngine.shared.inDrime(e) {
            // known already with its real folder and dates: leave that as it is
            return Ledger.shared.cloud[e.id] ?? item(e, LocationRules.shown(i.folder.split(separator: "/").map(String.init)))
        }
        let big = size >= DrimeAPI.multipartCutoff
        // Small ones go over mobile data too, as they did from the extension.
        if big, BackupEngine.shared.wifiOnly, !Connectivity.shared.previewNetworkOK { return nil }
        // (this device's folder as it is now: when the file was left here it may not have had one)
        let folder = try await DrimeLayout.shared.sharedFolder()
        let u = DrimeAPI.Upload(file: file, name: FileNames.own(safeFilename(i.name), sha: sha), size: size, mime: mime, parentID: folder.entry.id, sha256: sha, lastModified: i.created, workspace: folder.entry.workspaceId ?? 0)
        if big { return item(try await api.multipartUpload(u) { _ in }, folder.path) }
        let body = FileManager.default.temporaryDirectory.appendingPathComponent("shared-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: body) }
        var r = try api.directUploadRequest(u, body: body)
        r.allowsCellularAccess = true; r.allowsExpensiveNetworkAccess = true
        let (d, resp) = try await api.upload(r, body: body, on: .shared)
        return item(try DrimeAPI.uploadResult(d, resp), folder.path)
    }
}
