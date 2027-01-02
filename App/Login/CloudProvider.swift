/// The places a library can be backed up to, in the order they are shown and to be built (fotos#233). Only Drime can be
/// connected so far: the others are greyed out.
enum CloudProvider: String, CaseIterable, Identifiable, Hashable {
    case drime, pCloud, koofr, oneDrive, dropbox, googleDrive, s3, usb

    var id: Self { self }

    var name: String {
        switch self {
        case .drime: "Drime"
        case .pCloud: "pCloud"
        case .koofr: "Koofr"
        case .oneDrive: "OneDrive"
        case .dropbox: "Dropbox"
        case .googleDrive: "Google Drive"
        case .s3: "S3-Compatible Storage"
        case .usb: "USB Drive"
        }
    }

    /// The company's logo in the asset catalog. Where there is none, `symbol` stands for it: Microsoft allows its logos only
    /// with a licence, and the rest have no file here yet.
    var logo: String { "CloudLogo-\(rawValue)" }

    var symbol: String {
        switch self {
        case .s3: "server.rack"
        case .usb: "externaldrive.fill"
        default: "cloud.fill"
        }
    }

    var isAvailable: Bool { self == .drime }

    /// Apple rejects an app with things in it that don't work yet (guideline 2.1), so the App Store build lists only what does.
    static var listed: [CloudProvider] {
        #if APPSTORE
        allCases.filter(\.isAvailable)
        #else
        allCases
        #endif
    }
}
