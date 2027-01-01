import SwiftUI
import Photos
import UserNotifications

/// "Optimize iPhone Storage", the way a third-party app can do it. iOS lets an app delete photos only after its own
/// confirmation ("Allow … to delete N photos?") while the app is open – it never happens silently. So the slow part
/// runs ahead of time in the background (Drime proves it holds each original, the previews are stored), and once
/// enough is ready the app offers it – a card in the app, a notification, or both. Free Up → a short review →
/// iOS' prompt, once for the whole batch. Later snoozes it.
@MainActor @Observable
final class OptimizeStorage {
    static let shared = OptimizeStorage()

    enum Reminder: String, CaseIterable, Identifiable {
        case inApp, notification, both
        var id: String { rawValue }
        var title: String {
            switch self {
            case .inApp: String(localized: "In the App")
            case .notification: String(localized: "Notification")
            case .both: String(localized: "Both")
            }
        }
    }

    var auto = UserDefaults.standard.bool(forKey: "optimize.auto") {
        didSet {
            UserDefaults.standard.set(auto, forKey: "optimize.auto")
            if auto { Task { await prepare(limit: 100) } } else { clear() }
        }
    }
    var reminder = Reminder(rawValue: UserDefaults.standard.string(forKey: "optimize.reminder") ?? "") ?? .inApp {
        didSet {
            UserDefaults.standard.set(reminder.rawValue, forKey: "optimize.reminder")
            if reminder != .inApp { Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) } }
        }
    }
    /// Offered from this much on (a handful of photos is not worth a prompt).
    var minimumMB = UserDefaults.standard.object(forKey: "optimize.minimumMB") as? Int ?? 500 {
        didSet { UserDefaults.standard.set(minimumMB, forKey: "optimize.minimumMB") }
    }

    /// Proven in Drime, still on the iPhone (localIdentifiers).
    private(set) var ready: [String] = UserDefaults.standard.stringArray(forKey: "optimize.ready") ?? [] {
        didSet { UserDefaults.standard.set(ready, forKey: "optimize.ready") }
    }
    private(set) var readyBytes = Int64(UserDefaults.standard.integer(forKey: "optimize.readyBytes")) {
        didSet { UserDefaults.standard.set(Int(readyBytes), forKey: "optimize.readyBytes") }
    }
    private(set) var snoozedUntil = UserDefaults.standard.object(forKey: "optimize.snoozed") as? Date {
        didSet { UserDefaults.standard.set(snoozedUntil, forKey: "optimize.snoozed") }
    }
    private(set) var preparing = false
    /// The review sheet (from the card or a tapped notification).
    var reviewing = false

    private var days: Int { UserDefaults.standard.object(forKey: "freeup.days") as? Int ?? 30 }
    private var keepFavorites: Bool { UserDefaults.standard.object(forKey: "freeup.keepFavorites") as? Bool ?? true }

    private init() {
        #if DEBUG && targetEnvironment(simulator)
        // Smoke test: a batch to review without a Drime account (nothing is stored, nothing removed)
        if ProcessInfo.processInfo.environment["HR_REVIEW_SAMPLE"] != nil {
            var lids: [String] = []
            PHAsset.fetchAssets(with: PhotoIndex.fetchOptions(hidden: false)).enumerateObjects { a, _, _ in lids.append(a.localIdentifier) }
            auto = true; ready = lids; readyBytes = Int64(lids.count) * 3_000_000
        }
        #endif
    }

    /// Would Optimize free this item (original in Drime, compressed copy in Photos)? Used for unhidden items, so
    /// they end up where any other photo of that age would be.
    func wouldFree(taken: Date, favorite: Bool) -> Bool {
        guard auto else { return false }
        if keepFavorites && favorite { return false }
        guard days > 0 else { return true }
        return taken < (Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date())
    }

    var due: Bool {
        auto && PhotoAccess.full && !RestoreOriginals.shared.active && !ready.isEmpty && readyBytes >= Int64(minimumMB) * 1_000_000 && (snoozedUntil ?? .distantPast) < Date()
    }
    /// The card in the library.
    var showsCard: Bool { due && reminder != .notification && FreeUp.shared.phase != .checking }

    // MARK: Preparing (background)

    /// Verifies the next candidates in Drime. Their previews are only made when they are removed (`FreeUp.remove`):
    /// until then the originals are here, and previews of thousands of waiting items would take the space to be freed.
    /// `limit` keeps a run short on battery.
    @ObservationIgnored private var failed: Set<String> = []
    func prepare(limit: Int) async {
        guard auto, !preparing, PhotoAccess.full, !RestoreOriginals.shared.active, DrimeAPI.shared.token != nil else { return }
        preparing = true
        defer { preparing = false }
        guard let plan = await FreeUp.shared.plan(olderThan: days, keepFavorites: keepFavorites, quiet: true) else { return }
        // drop what no longer qualifies (deleted, edited since, made a favorite …)
        let qualifying = Set(plan.assets.map(\.localIdentifier))
        var list = ready.filter { qualifying.contains($0) && Ledger.shared.record(local: $0)?.verified == true }
        let have = Set(list)
        // those that failed before come last, or they would use up the limit of every run
        let open = plan.assets.filter { !have.contains($0.localIdentifier) }
        let turn = Array((open.filter { !failed.contains($0.localIdentifier) } + open.filter { failed.contains($0.localIdentifier) }).prefix(limit))
        let ok = await FreeUp.shared.proven(turn) { _ in }
        guard auto, !RestoreOriginals.shared.active, !Task.isCancelled else { return }
        list += ok.map(\.localIdentifier)
        failed.formUnion(turn.map(\.localIdentifier))
        failed.subtract(ok.map(\.localIdentifier))
        let set = Set(list)
        let assets = plan.assets.filter { set.contains($0.localIdentifier) }
        ready = assets.map(\.localIdentifier)
        readyBytes = await FreeUp.total(of: assets)
        if due, UIApplication.shared.applicationState != .active { notify() }
    }

    // MARK: Asking

    private func notify() {
        guard reminder != .inApp else { return }
        // once per batch: not again until it grew by half or the snooze ended
        let last = UserDefaults.standard.integer(forKey: "optimize.notifiedBytes")
        guard readyBytes > Int64(last) * 3 / 2 else { return }
        UserDefaults.standard.set(Int(readyBytes), forKey: "optimize.notifiedBytes")
        let c = UNMutableNotificationContent()
        c.title = String(localized: "Free Up \(ByteCountFormatter.string(fromByteCount: readyBytes, countStyle: .file)) on This iPhone")
        c.body = String(localized: "\(ready.count.formatted()) photos and videos are safe in Drime. Their previews stay on the iPhone.")
        c.userInfo = ["optimize": true]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "optimize-ready", content: c, trigger: nil))
    }

    func later(days: Int) {
        snoozedUntil = Calendar.current.date(byAdding: .day, value: days, to: Date())
        UserDefaults.standard.set(0, forKey: "optimize.notifiedBytes")
    }

    /// What the review shows, and exactly what its button removes: `ready` goes on changing in the background meanwhile.
    struct Batch {
        /// localIdentifiers
        let locals: [String]
        /// the same items for the grid, each once
        let ids: [String]
        let bytes: Int64
    }

    /// Not those hidden since they were checked: they are not freed either.
    func batch() async -> Batch {
        let index = PhotoIndex.shared, ledger = Ledger.shared
        if !index.ready { await index.settled() }
        let all = ready, total = readyBytes
        var locals: [String] = [], ids: [String] = [], seen = Set<String>()
        for lid in all {
            guard let id = index.id(forLocal: lid), index.item(id)?.asset.isHidden == false,
                  ledger.record(local: lid).map({ !ledger.isHidden($0) }) ?? true else { continue }
            locals.append(lid)
            if seen.insert(id).inserted { ids.append(id) }
        }
        guard locals.count < all.count else { return Batch(locals: locals, ids: ids, bytes: total) }
        let bytes = await Self.size(locals)
        // the card and the row under Storage say the same (an empty list is left to the next check: its row leads here)
        if !locals.isEmpty, ready == all { ready = locals; readyBytes = bytes }
        return Batch(locals: locals, ids: ids, bytes: bytes)
    }

    private static func size(_ locals: [String]) async -> Int64 { await FreeUp.total(of: await PhotoIndex.assets(locals)) }

    /// Review → iOS' prompt, for what was reviewed. Everything is checked again right before (still unchanged, still in Drime).
    func freeUp(_ batch: Batch) async {
        reviewing = false
        let ids = batch.locals
        guard !ids.isEmpty else { return }
        var assets: [PHAsset] = []
        let age = days, protectFavorites = keepFavorites
        let cutoff = Calendar.current.date(byAdding: .day, value: -age, to: Date()) ?? Date()
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
            guard !protectFavorites || !a.isFavorite, age == 0 || (a.creationDate ?? Date()) <= cutoff else { return }
            // hidden since: Hide removes it without a copy (which would show it in Photos)
            guard BackupEngine.shared.currentVersionBackedUp(a), let r = Ledger.shared.record(local: a.localIdentifier), r.verified,
                  !a.isHidden, !Ledger.shared.isHidden(r), r.alternateOnly != true, !SaveToDevice.isResting(r) else { return }
            assets.append(a)
        }
        let removed = await FreeUp.shared.remove(assets)
        if removed > 0 {
            // what was not reviewed, and what the removal did not get to ("Don't Allow" at a later part), stays ready
            let done = Set(ids).subtracting(FreeUp.shared.left), rest = ready.filter { !done.contains($0) }
            clear()
            if !rest.isEmpty {
                ready = rest
                readyBytes = await Self.size(rest)
            }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["optimize-ready"])
        }
    }

    private func clear() {
        ready = []; readyBytes = 0
        UserDefaults.standard.set(0, forKey: "optimize.notifiedBytes")
    }
}

/// Opens the review when the "ready to free up" notification is tapped.
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationRouter()

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if response.notification.request.content.userInfo["optimize"] != nil {
            await MainActor.run { OptimizeStorage.shared.reviewing = true }
        } else if let id = response.notification.request.content.userInfo["albumSync"] as? String {
            await MainActor.run { AlbumSync.shared.reviewing = .init(id: id) }
        }
        #if !APPSTORE
        if response.notification.request.content.userInfo["update"] != nil { await MainActor.run { AppUpdate.shared.asked = true } }
        #endif
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        // in the app the card does the asking
        notification.request.content.userInfo["optimize"] != nil ? [] : [.banner, .list]
    }
}

// MARK: - Interface

/// The card above the tab bar: "2.1 GB can be freed".
struct OptimizeCard: View {
    @State private var store = OptimizeStorage.shared

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "externaldrive.badge.checkmark")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(String(localized: "Free Up \(ByteCountFormatter.string(fromByteCount: store.readyBytes, countStyle: .file))"))
                    .font(.system(size: 15, weight: .semibold))
                Text(String(localized: "\(store.ready.count.formatted()) items are safe in Drime"))
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button(String(localized: "Review")) { store.reviewing = true }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
            Menu {
                Button(String(localized: "Remind Me Tomorrow"), systemImage: "clock") { withAnimation(.snappy) { store.later(days: 1) } }
                Button(String(localized: "Remind Me Next Week"), systemImage: "calendar") { withAnimation(.snappy) { store.later(days: 7) } }
                Button(String(localized: "Turn Off"), systemImage: "xmark.circle") { withAnimation(.snappy) { store.auto = false } }
            } label: {
                Image(systemName: "xmark").font(.system(size: 13, weight: .bold)).foregroundStyle(.secondary)
                    .frame(width: 30, height: 30).contentShape(.circle)
            }
            .accessibilityLabel(String(localized: "Later"))
        }
        .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .padding(.horizontal, 16)
    }
}

/// The review as a sheet (from the card in the library or a tapped notification).
struct OptimizeReview: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            OptimizeReviewPage()
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() } } }
        }
    }
}

/// What will be removed, then iOS' prompt. Under Storage it is pushed like any other page.
struct OptimizeReviewPage: View {
    @State private var store = OptimizeStorage.shared
    /// Taken once when the page opens: the background check goes on replacing `ready`, and a lazy grid must not
    /// change under its own layout (nor get an ID twice).
    @State private var batch: OptimizeStorage.Batch?
    @Environment(\.dismiss) private var dismiss
    private static let shown = 60

    var body: some View {
        ScrollView {
            if let batch {
                if batch.locals.isEmpty {
                    ContentUnavailableView(String(localized: "Nothing to Remove"), systemImage: "checkmark.icloud").padding(.top, 60)
                    PhotoAccessNote(text: "Free Up Space needs access to all photos: without it a photo’s albums can’t be seen, and its compressed copy would be missing there.").padding(.horizontal, 30)
                } else { summary(batch) }
            }
        }
        .safeAreaInset(edge: .bottom) { buttons }
        .navigationTitle(String(localized: "Free Up Space"))
        .navigationBarTitleDisplayMode(.inline)
        .task { if batch == nil { batch = await store.batch() } }
    }

    private func summary(_ batch: OptimizeStorage.Batch) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "externaldrive.badge.checkmark").font(.system(size: 44)).foregroundStyle(.tint).padding(.top, 8)
            Text(ByteCountFormatter.string(fromByteCount: batch.bytes, countStyle: .file))
                .font(.system(size: 34, weight: .bold)).monospacedDigit()
            Text(String(localized: "\(batch.locals.count.formatted()) photos and videos are stored in Drime, checked byte for byte. They stay in your library as previews; opening, zooming, sharing or editing loads the original from Drime. iOS asks once more, and Recently Deleted keeps them for 30 days."))
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 24)
            FitGrid(columns: 5) {
                ForEach(batch.ids.prefix(Self.shown), id: \.self) { id in
                    Color.clear.aspectRatio(1, contentMode: .fit).overlay { AssetThumb(id: id) }.clipped()
                }
            }
            if batch.locals.count > Self.shown {
                Text(String(localized: "and \((batch.locals.count - Self.shown).formatted()) more")).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.bottom, 24)
    }

    private var buttons: some View {
        VStack(spacing: 8) {
            Button {
                guard let batch else { return }
                dismiss()
                Task { await store.freeUp(batch) }
            } label: {
                Text(String(localized: "Remove from iPhone")).font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.glassProminent)
            // while originals are being restored nothing leaves the iPhone
            .disabled(batch?.locals.isEmpty != false || RestoreOriginals.shared.active)
            .accessibilityIdentifier("optimize.remove")
            Button(String(localized: "Not Now")) { store.later(days: 1); dismiss() }
                .font(.subheadline).buttonStyle(.glass)   // photos scroll below it
        }
        .padding(.horizontal, 20).padding(.bottom, 8)
    }
}
