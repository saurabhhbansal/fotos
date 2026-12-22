import CryptoKit
import Foundation

/// "Set Up with Cloudflare": Cloudflare's page (`OAuthSheet`), then an access for this one setup. It is kept in memory
/// only and given back afterwards.
@MainActor
enum CloudflareSignIn {
    static var available: Bool { !AgentConfig.cloudflareClientID.isEmpty }

    /// The access token, or why not. `OAuthSheet.Failure.cancelled`: the user closed the page.
    static func run() async throws -> String {
        let client = AgentConfig.cloudflareClientID, state = DrimeOAuth.random()
        let pkce = Cloudflare.pkce {
            let v = DrimeOAuth.random(48)
            return (v, DrimeOAuth.challenge(v) { Data(SHA256.hash(data: $0)) })
        }
        do {
            return try await OAuthSheet().run(state: state, ports: Cloudflare.ports, page: { redirect in
                Cloudflare.authorize(client: client, redirect: redirect, state: state, challenge: pkce.challenge)
            }, exchange: { code, redirect in
                let (status, d) = try await CloudflareWeb.send(Cloudflare.exchange(client: client, code: code, verifier: pkce.verifier, redirect: redirect))
                return try Cloudflare.accessToken(status, d)
            })
        } catch let e as OAuthSheet.Failure {
            switch e {
            case .cancelled: throw e
            case .refused: throw CloudflareFailure(text: String(localized: "Cloudflare did not connect the app. If you did not decline it yourself, your Cloudflare account may not allow it. Use a Cloudflare token instead."))
            case .timeout: throw CloudflareFailure(text: String(localized: "The sign-in took too long. Please try again."))
            case .interrupted: throw CloudflareFailure(text: String(localized: "The sign-in was interrupted. Please try again."))
            }
        }
    }

    /// Ends the access at Cloudflare. Without a connection it runs out by itself.
    static func giveBack(_ token: String) async {
        let c = Cloudflare.revoke(client: AgentConfig.cloudflareClientID, token: token)
        for _ in 0..<2 { if let (status, _) = try? await CloudflareWeb.send(c), status == 200 { return } }
    }
}

/// Requests to Cloudflare: only its own two hosts, no redirects, nothing on disk.
enum CloudflareWeb {
    private final class Stay: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 60
        c.urlCache = nil; c.httpCookieStorage = nil; c.httpShouldSetCookies = false
        return URLSession(configuration: c, delegate: Stay(), delegateQueue: nil)
    }()

    @Sendable static func send(_ c: CloudflareCall) async throws -> (Int, Data) {
        guard Cloudflare.mayReceive(c.url) else { throw CloudflareFailure(text: "This is not an address of Cloudflare.") }
        var r = URLRequest(url: c.url)
        r.httpMethod = c.method
        r.httpBody = c.body
        r.setValue("HomeRoll", forHTTPHeaderField: "User-Agent")
        for (k, v) in c.headers { r.setValue(v, forHTTPHeaderField: k) }
        let (d, resp) = try await session.data(for: r)
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, d)
    }
}
