import Foundation

/// Addresses of the services around AI Assistants. Empty: not there yet – the page says "Coming Soon" and the app
/// makes no request. HTTPS only.
enum AgentConfig {
    /// Website with the donation and the redeem code, e.g. "https://…"
    static let website = ""
    /// The Worker run by the maker of the app, e.g. "https://mcp.…"
    static let hosted = ""
    /// "Deploy to Cloudflare" link for the user's own account
    static let deploy = ""

    static let port: UInt16 = 8765

    static func url(_ s: String) -> URL? { s.isEmpty ? nil : AgentWorker.address(s) }
}
