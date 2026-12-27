import CoreSpotlight
import Photos
import SwiftUI

@main
struct FotosApp: App {
    @UIApplicationDelegateAdaptor(FotosAppDelegate.self) private var delegate
    @State private var app = AppModel()
    @State private var timeline = TimelineStore()

    init() {
        DrimeConnection.install()   // before anything talks to Drime
        SharedAlbums.install()   // before any backup: copies in shared albums never count as a backup
        #if DEBUG && targetEnvironment(simulator)
        HiddenSelfTest.begin()
        StressReport.begin()
        #endif
        StoreDisk.onProblem = { Log.note($0) }
        FaceStore.onMerge = { others, target in Task { @MainActor in PeopleGroups.shared.merged(others, into: target) } }
        BackupEngine.registerBackgroundTask()
        VisionIndexer.registerBackgroundTask()
        LongWork.register()
        AppGroup.saveTheme(AppTheme.saved.rawValue)   // Teilen-Erweiterung zeigt dasselbe Erscheinungsbild wie die App
        BackgroundUploader.shared.reconnect()   // Ergebnisse von Übertragungen aus früheren Sitzungen abholen
        DrimeAPI.shared.allowsCellular = !(UserDefaults.standard.object(forKey: "backup.wifiOnly") as? Bool ?? true)
        PerfLog.start()
        // iOS' reports about freezes and crashes. Loading MetricKit took up to a second of the first start: not on the main thread
        DispatchQueue.global(qos: .utility).async { Diagnostics.shared.start() }
        #if DEBUG
        // Simulator-Test „lokale Kopie bevorzugen“: simctl kann vollen Fotozugriff nicht setzen → Systemdialog
        if ProcessInfo.processInfo.environment["FOTOS_TEST_ASK_PHOTOS"] != nil { PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in } }
        // Simulator-Test „verwaiste Zwischenkopien“: Aufräumen ohne Backup-Lauf auslösen
        if ProcessInfo.processInfo.environment["FOTOS_TEST_SWEEP"] != nil { Task { await BackupEngine.sweepLeftovers() } }
        #endif
    }

    /// „Search in Photos“ said to Siri or run as a shortcut
    private func searchAsked() {
        guard let q = SearchPhotosIntent.waiting else { return }
        SearchPhotosIntent.waiting = nil
        app.pendingQuery = q
        app.viewer = nil; app.showSearch = true
    }

    @ViewBuilder private var start: some View {
        if app.loggedIn { RootView().id(app.signOuts) } else { LoginView() }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG && targetEnvironment(simulator)
                if HiddenSelfTest.active { HiddenSelfTest.Page() } else { start }
                #else
                start
                #endif
            }
            .environment(app)
            .environment(timeline)
            .appTheme(app.theme)
            // Tippen auf einen Treffer in der iPhone-Suche → wie ein fotos://-Link
            .onContinueUserActivity(CSSearchableItemActionType) { act in
                if let s = act.userInfo?[CSSearchableItemActivityIdentifier] as? String, let url = URL(string: s) {
                    NotificationCenter.default.post(name: .openFotosURL, object: url)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openSearch)) { _ in searchAsked() }
            .onReceive(NotificationCenter.default.publisher(for: .drimeAccountChanged)) { _ in Task { await app.followAccount(timeline) } }
            .onAppear { searchAsked() }
        }
    }
}

/// Which version this is, and where the app is at home
enum AppInfo {
    private static func info(_ key: String) -> String { Bundle.main.infoDictionary?[key] as? String ?? "" }
    /// "1.0", in a beta "1.1 beta 2"
    static var version: String { current?.name ?? info("CFBundleShortVersionString") }
    static var build: String { info("CFBundleVersion") }
    /// The number of a beta; nil in a finished version (project.yml, `FotosBeta`)
    static var beta: Int? { Int(info("FotosBeta")) }
    static var current: AppVersion? { AppVersion(info("CFBundleShortVersionString") + (beta.map { "-beta.\($0)" } ?? "")) }

    static let repo = "https://github.com/saurabhhbansal/fotos"
    static let author = "https://github.com/saurabhhbansal"
    static let releases = "https://api.github.com/repos/saurabhhbansal/fotos/releases?per_page=20"
    /// How to get and update the app
    static let getPage = "https://fotos.saurabhbansal.dev/setup/"
    static let privacy = "https://fotos.saurabhbansal.dev/privacy/"

    /// Installed by Apple (TestFlight, App Store): there Apple brings the updates, and an app may not link to a donation page. Such an install
    /// has Apple's receipt and no profile. Signed with a certificate, by SideStore, AltStore or a signer app, it is never both.
    static let fromApple: Bool = {
        guard Bundle.main.path(forResource: "embedded", ofType: "mobileprovision") == nil, let receipt = Bundle.main.appStoreReceiptURL else { return false }
        return FileManager.default.fileExists(atPath: receipt.path)
    }()
}

enum Tab: Hashable { case library, collections }
enum LibraryScale: String, CaseIterable, Identifiable {
    case years = "Jahre", months = "Monate", all = "Alle"
    var id: String { rawValue }
}

/// Filter/Sortierung der Mediathek – wie das Menü neben „Auswählen“ in Fotos.
enum LibraryFilter: String, CaseIterable, Identifiable {
    case all, favorites, edited, photos, videos, livePhotos, portrait, screenshots, shared, notInAlbum, capturedByMe
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: String(localized: "Alle Objekte"); case .favorites: String(localized: "Favoriten"); case .edited: String(localized: "Bearbeitet"); case .photos: String(localized: "Fotos")
        case .videos: "Videos"; case .livePhotos: "Live Photos"; case .portrait: "Porträt"
        case .screenshots: "Bildschirmfotos"; case .shared: "Geteilt mit dir"; case .notInAlbum: "Not in an Album"; case .capturedByMe: "Captured by Me"
        }
    }
    /// Photos' own list in its order; under Media Types the last two are this app's own
    static let main: [LibraryFilter] = [.all, .favorites, .edited, .shared, .capturedByMe, .notInAlbum]
    static let media: [LibraryFilter] = [.photos, .videos, .screenshots, .livePhotos, .portrait]

    /// Taken with the camera, as far as the file tells (Photos doesn't tell apps): the camera's own name, and its own
    /// format or a place. Saved pictures get such a name too, but are JPEG or PNG without a place.
    @MainActor static func fromCamera(_ a: Asset) -> Bool {
        guard let i = PhotoIndex.shared.anyItem(a.id), let name = i.filename?.uppercased(), name.hasPrefix("IMG_") else { return false }
        return a.isLivePhoto || i.latitude != nil || ["HEIC", "HEIF", "DNG", "MOV"].contains((name as NSString).pathExtension)
    }
    var icon: String {
        switch self {
        case .all: "square.grid.3x3"; case .favorites: "heart"; case .edited: "slider.horizontal.3"; case .photos: "photo"
        case .videos: "video"; case .livePhotos: "livephoto"; case .portrait: "cube"; case .screenshots: "camera.viewfinder"; case .shared: "shared.with.you"; case .notInAlbum: "rectangle.stack.slash"; case .capturedByMe: "person.crop.rectangle"
        }
    }
}

struct ViewerRequest: Identifiable {
    let id = UUID()
    let assets: [Asset]
    let index: Int
    /// Kachel-Rahmen, aus der das Foto selbst herausfliegt (sonst Apples Zoom-Übergang, der das Raster dahinter
    /// verkleinert und weiße Ränder zeigt, GitHub #63)
    var from: CGRect? = nil
}

@MainActor @Observable
final class AppModel {
    var loggedIn = ImmichClient.shared.isLoggedIn
    /// Makes the screens start afresh after everything of the account was erased. The app goes on with the iPhone's
    /// library, as after a plain Disconnect.
    private(set) var signOuts = 0
    /// Abmelden (Konto-Menü, oder „Server nicht erreichbar“ in der Mediathek → anderen Server wählen)
    func signOut(_ timeline: TimelineStore) {
        ImmichClient.shared.logout(); timeline.clearCache(); MemoryCenter.shared.reset(); LocalCopy.reset()
        // alles vom Konto vom Gerät löschen: Offline-Vorschauen, Bild-Speicher (GitHub-Issue #8); Widgets, Suche und Ordner macht logout()
        OfflineSync.shared.stop(); OfflineStore.shared.clear(); ImageCache.shared.purge()
        for k in UserDefaults.standard.dictionaryRepresentation().keys where k.hasPrefix("featured.cache.") {
            UserDefaults.standard.removeObject(forKey: k)
        }
        // Liste heikler Fotos (IDs) des Kontos
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        for f in (try? FileManager.default.contentsOfDirectory(atPath: support.path)) ?? [] where f.hasPrefix("heikel-") {
            try? FileManager.default.removeItem(at: support.appendingPathComponent(f))
        }
        DrimeLayout.shared.reset()
        userID = ""; userName = ""
        signOuts += 1
    }
    var tab: Tab = .library { didSet { if tab == .library { side = nil } } }
    /// The page chosen in the sidebar of a wide iPad window; nil = Collections itself (or the Library)
    var side: SideItem.Key?
    /// The window is wide enough for the sidebar and the tab bar at the top (iPad)
    var sidebar = false
    /// How much of the window's left side the sidebar takes: what lies over the whole window is centred beside it
    var sideWidth: CGFloat = 0
    /// iPhone Duo puts its bars at the side of the screen in this position
    var barsAtSide = false
    /// The system's bars stay where they are; Years · Months · All is a control of its own over the photos
    var freeScale: Bool { sidebar || barsAtSide }
    /// The settings sheet (Hidden offers it when the album can't be opened)
    var showSettings = false
    /// Erscheinungsbild: Automatisch (wie das iPhone), Hell oder Dunkel – bleibt gespeichert (Einstellungen)
    var theme = AppTheme.saved { didSet {
        UserDefaults.standard.set(theme.rawValue, forKey: AppTheme.key)
        AppGroup.saveTheme(theme.rawValue)
    } }
    /// Signed in or disconnected while the app is open: what is kept per account (timeline, album folders, memories) follows now,
    /// not with the next start.
    func followAccount(_ timeline: TimelineStore) async {
        guard let me = try? await ImmichClient.shared.me() else { return }
        await timeline.setUser(me.id)
        guard timeline.account == me.id else { return }   // changed again meanwhile, that call does it
        userID = me.id; userName = me.name
    }

    /// Backup-Fenster (aus der Mediathek-Fußzeile)
    var showBackup = false
    var scale: LibraryScale = .all
    var showSearch = false
    /// Suchbegriff aus Siri/Kurzbefehlen (wird von der Suche übernommen)
    var pendingQuery: String?
    /// Aus Spotlight/Link: diese Sammlung öffnen (CollectionsView übernimmt sie in den Navigationspfad)
    var pendingRoute: CollectionRoute? { didSet { if pendingRoute != nil { side = nil } } }
    var viewer: ViewerRequest?
    /// The open editor's light or dark; nil = no editor, the viewer is dark
    var editorScheme: ColorScheme?
    /// Rückblick, der gerade abgespielt wird (Vollbild)
    var memory: Memory?
    /// Ziel für „springe zu“ zwischen Jahre → Monate → Alle (timeBucket-ID).
    var scrollTarget: String?
    /// „In ‚Alle Fotos‘ anzeigen“: Mediathek springt zu diesem Objekt.
    var revealID: String?
    func reveal(_ id: String) {
        endSelection(); scale = .all; tab = .library; revealID = id
    }
    /// „In Mediathek zeigen“ (REA: PXPhotoKitShowInLibraryActionPerformer) aus Einzelansicht, Sammlung oder Suche:
    /// erst Einzelansicht/Suche schließen, dann in der Mediathek hinspringen.
    func showInLibrary(_ id: String) {
        let covered = viewer != nil || showSearch
        viewer = nil; showSearch = false; memory = nil
        if covered { Task { try? await Task.sleep(for: .milliseconds(450)); reveal(id) } } else { reveal(id) }
    }
    /// Gilt das Objekt außerhalb der Mediathek (Sammlung, Suche)? Dann bietet das Menü „In Mediathek zeigen“ an.
    var outsideLibrary: Bool { tab != .library || showSearch }
    var userName = ""
    var userID = ""

    // Mediathek-Menü (bleibt gespeichert)
    var sortByAdded = UserDefaults.standard.bool(forKey: "lib.sortByAdded") { didSet { save() } }
    var filter = LibraryFilter(rawValue: UserDefaults.standard.string(forKey: "lib.filter") ?? "") ?? .all { didSet { save() } }
    var aspectGrid = UserDefaults.standard.bool(forKey: "lib.aspect") { didSet { save() } }
    var autoplay = UserDefaults.standard.object(forKey: "lib.autoplay") as? Bool ?? true { didSet { UserDefaults.standard.set(autoplay, forKey: "lib.autoplay") } }
    /// Einzelansicht: Original (HDR/Gain-Map, volle Auflösung) gleich laden statt nur Immichs SDR-Vorschau (GitHub #36);
    /// aus = Original erst beim Hineinzoomen (spart Daten)
    var alwaysOriginal = UserDefaults.standard.object(forKey: "viewer.alwaysOriginal") as? Bool ?? true { didSet { UserDefaults.standard.set(alwaysOriginal, forKey: "viewer.alwaysOriginal") } }
    var showScreenshots = UserDefaults.standard.object(forKey: "lib.showShots") as? Bool ?? true { didSet { save() } }
    var showShared = UserDefaults.standard.object(forKey: "lib.showShared") as? Bool ?? true { didSet { save() } }
    var columns = GridZoom.normalized(UserDefaults.standard.object(forKey: "lib.columns") as? Int ?? 3) { didSet { save() } }
    var libraryCustomized: Bool { sortByAdded || filter != .all || !showScreenshots || !showShared }
    private func save() {
        let d = UserDefaults.standard
        d.set(sortByAdded, forKey: "lib.sortByAdded"); d.set(filter.rawValue, forKey: "lib.filter"); d.set(aspectGrid, forKey: "lib.aspect")
        d.set(showScreenshots, forKey: "lib.showShots"); d.set(showShared, forKey: "lib.showShared"); d.set(columns, forKey: "lib.columns")
    }

    // Auswahl
    var selecting = false
    var selected: Set<String> = []
    /// Noch nicht gesicherte iPhone-Fotos lassen sich nicht auswählen (Aktionen laufen über den Server)
    func toggle(_ id: String) { if selected.contains(id) { selected.remove(id) } else { selected.insert(id) } }
    func endSelection() { selecting = false; selected = [] }

    /// Kurze Statusanzeige (z. B. „Wird vorbereitet …“ beim Teilen).
    var busy: String?
    /// Bogen aus Menüs (Album, Datum, Ort, Diashow)
    var sheet: ActionSheet?
    /// „Ausgeblendet“ / „Zuletzt gelöscht“ entsperrt (bis die App in den Hintergrund geht)
    var privateUnlocked = false
    var toastText: String?
    func toast(_ t: String) {
        withAnimation(.snappy) { toastText = t }
        Task { try? await Task.sleep(for: .seconds(1.8)); withAnimation(.snappy) { if toastText == t { toastText = nil } } }
    }
    func goToNewest() {
        scrollTarget = nil
        scale = .all
        NotificationCenter.default.post(name: .scrollToNewest, object: nil)
    }

    /// The selected scale tapped again: to its newest end, like Photos.
    func reselect(_ s: LibraryScale) {
        if s == .all { goToNewest() } else { NotificationCenter.default.post(name: .scaleReselected, object: s) }
    }

    /// The grid keeps the full tabs through small drags near the newest end.
    var libraryShowsTabs = true
    /// Collections is being reordered in place: Photos hides the bottom tab bar meanwhile (RootView honours this).
    var hideTabBar = false

    /// Kachel, in die die Einzelansicht beim Schließen zurückzoomt.
    var zoomID = ""
    /// Bildschirm-Rahmen der Kachel, zu der das Foto beim Wischen nach unten zurückfliegt (nur die Mediathek kennt ihn;
    /// sonst nil → Apples Zoom-Übergang). Eigener Rückflug, weil Apples Übergang das Raster dabei verkleinert (GitHub #63).
    var zoomRect: CGRect?

    func open(_ assets: [Asset], at index: Int, from rect: CGRect? = nil) {
        guard !assets.isEmpty else { return }
        var i = min(max(index, 0), assets.count - 1)
        zoomRect = rect
        zoomID = assets[i].id
        // Einzelansicht baut je Objekt Seite + Vorschauleiste → bei 80 000 Objekten Sekunden zum Auf-/Abbauen.
        // Ein Fenster von 1 000 um das angetippte Foto reicht zum Wischen.
        var list = assets
        if assets.count > 1001 {
            let lo = max(0, i - 500), hi = min(assets.count, lo + 1001)
            list = Array(assets[max(0, hi - 1001)..<hi]); i -= max(0, hi - 1001)
        }
        // ohne System-Animation einblenden: die Einzelansicht fliegt selbst aus der Kachel (nur mit schon geladenem
        // Kachelbild) oder blendet sich ein
        let from = rect.flatMap { r in ImageCache.shared.get("\(list[i].id)-thumbnail") != nil ? r : nil }
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) { viewer = ViewerRequest(assets: list, index: i, from: from) }
    }
}
