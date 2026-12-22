import Foundation

/// Addresses around AI Assistants and donations. Empty: what would need it is not shown. HTTPS only.
enum AgentConfig {
    /// "Deploy to Cloudflare" link: puts the Worker (folder `worker/` on main) into the user's own account
    static let deploy = "https://deploy.workers.cloudflare.com/?url=https://github.com/saurabhhbansal/homeroll-drime/tree/main/worker"
    /// "Set Up with Cloudflare": the client ID of the OAuth client registered at Cloudflare (public client, no secret; the
    /// fields are in HANDOVER.md). Empty: the app asks for a Cloudflare token instead.
    static let cloudflareClientID = ""
    /// "Support the Developer" at the end of the settings
    static let donate = ""

    static let port: UInt16 = 8765

    /// The link as it is, query included. nil: empty or not HTTPS.
    static func url(_ s: String) -> URL? {
        guard let u = URL(string: s), u.scheme == "https", u.host != nil else { return nil }
        return u
    }
}
