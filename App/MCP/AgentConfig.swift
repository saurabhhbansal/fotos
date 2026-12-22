import Foundation

/// Addresses around AI Assistants and donations. Empty: what would need it is not shown. HTTPS only.
enum AgentConfig {
    /// "Deploy to Cloudflare" link: puts the Worker (folder `worker/` on main) into the user's own account
    static let deploy = "https://deploy.workers.cloudflare.com/?url=https://github.com/saurabhhbansal/homeroll-drime/tree/main/worker"
    /// "Set Up with Cloudflare": the client ID of the OAuth client registered at Cloudflare (public client, no secret; the
    /// fields are in HANDOVER.md). Empty: the app asks for a Cloudflare token instead.
    static let cloudflareClientID = "9a7d3ae522a79402731d8a38b2a47072"
    /// Is that client open to everyone? Until Cloudflare has verified a domain for it, only members of the developer's own
    /// Cloudflare account can sign in; everybody else gets an error page there and uses a token.
    static let cloudflareForEveryone = false
    /// "Allow Access to Drime" for the user's own server: the client ID of a second app registered at Drime (public client, no
    /// secret; HANDOVER.md). Never the app's own (`DrimeOAuth.registeredClientID`): a fault on the server could end the app's
    /// sign-in. Empty: only a pasted Drime token is offered.
    static let registeredDrimeServerClientID = "foto_86a06ef1c60a99d5"
    static var drimeServerClientID: String {
        #if DEBUG
        if let id = ProcessInfo.processInfo.environment["DRIME_SERVER_OAUTH_CLIENT_ID"] { return id }
        #endif
        return registeredDrimeServerClientID
    }
    /// "Support the Developer" at the end of the settings
    static let donate = ""

    static let port: UInt16 = 8765

    /// The link as it is, query included. nil: empty or not HTTPS.
    static func url(_ s: String) -> URL? {
        guard let u = URL(string: s), u.scheme == "https", u.host != nil else { return nil }
        return u
    }
}
