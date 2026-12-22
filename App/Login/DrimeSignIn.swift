import AuthenticationServices
import CryptoKit
import UIKit

/// The page of "Sign in with Drime": Drime's own site in the system's sign-in sheet (never a web view of the app, which
/// could read what is typed), and a listener on 127.0.0.1 for its answer. One object per attempt.
///
/// The sheet belongs to the app, so the app stays in front and can listen. If the user leaves (password manager, a code in
/// Mail), iOS gives it about 30 seconds; then the listener is closed and opened again on the same port when they return.
@MainActor
final class DrimeSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    enum Failure: LocalizedError {
        case cancelled, declined, timeout, interrupted, page(String)
        var errorDescription: String? {
            switch self {
            case .cancelled: nil
            case .declined:
                String(localized: "Drime did not connect this app. If you did not decline it yourself, the app has probably reached the number of people Drime allows before it has reviewed the app – connect with an access token instead.")
            case .timeout: String(localized: "The sign-in took too long. Please try again.")
            case .interrupted: String(localized: "The sign-in was interrupted. Please try again.")
            case .page(let e): String(localized: "Drime could not complete the sign-in (\(e)). Try again later or connect with an access token.")
            }
        }
    }

    private enum Event: Sendable { case answer(OAuthCallback), closed(done: Bool), timeout, lost }
    private static let patience: Duration = .seconds(600)

    private var web: ASWebAuthenticationSession?
    private var loop: OAuthLoopback?
    private var time: BackgroundTime?
    private var observers: [NSObjectProtocol] = []

    /// The new tokens (nothing is stored yet), or why not.
    func run() async throws -> OAuthTokens {
        let client = DrimeOAuth.clientID
        let state = DrimeOAuth.random(), verifier = DrimeOAuth.random(48)
        let challenge = DrimeOAuth.challenge(verifier) { Data(SHA256.hash(data: $0)) }
        let (events, post) = AsyncStream.makeStream(of: Event.self)
        let loop = OAuthLoopback(state: state) { post.yield(.answer($0)) }
        self.loop = loop
        defer { end() }
        let port: UInt16
        do { port = try await loop.open() } catch { throw Failure.interrupted }
        let redirect = DrimeOAuth.redirect(port: port)
        let url = DrimeOAuth.authorize(client: client, redirect: redirect, state: state, challenge: challenge)
        watch { post.yield(.lost) }

        let web = ASWebAuthenticationSession(url: url, callback: .customScheme(DrimeOAuth.doneScheme)) { @Sendable (_, error) in
            post.yield(.closed(done: error == nil))
        }
        web.presentationContextProvider = self
        self.web = web
        guard web.start() else { throw Failure.interrupted }
        let clock = Task { try? await Task.sleep(for: Self.patience); post.yield(.timeout) }
        defer { clock.cancel() }

        for await e in events {
            switch e {
            case .answer(.code(let code)):
                loop.close()
                return try await exchange(code, verifier: verifier, redirect: redirect, client: client)
            case .answer(.refused(let error, _)):
                // the user said no, or the app is at Drime's limit of 25 people: Drime uses one word for both
                throw error == "access_denied" ? Failure.declined : Failure.page(error)
            // the listener reports first; a sheet that closes without its answer was closed by hand
            case .closed(let done): throw done ? Failure.interrupted : Failure.cancelled
            case .timeout: throw Failure.timeout
            case .lost: throw Failure.interrupted
            }
        }
        throw CancellationError()
    }

    /// The code is good for a minute, once. Repeated only if the connection failed.
    private func exchange(_ code: String, verifier: String, redirect: String, client: String) async throws -> OAuthTokens {
        var tries = 0
        while true {
            do {
                let (status, d) = try await DrimeAPI.form(DrimeOAuth.tokenURL, [
                    ("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirect),
                    ("client_id", client), ("code_verifier", verifier)])
                return try OAuthReply.tokens(status, d, now: Date(), client: client)
            } catch let e as OAuthFailure {
                switch e {
                case .client(let why): throw Failure.page(why)
                default: throw Failure.interrupted
                }
            } catch is URLError where tries < 2 {
                tries += 1
                try await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: The app leaves the screen and comes back

    private func watch(_ lost: @escaping @Sendable () -> Void) {
        time = BackgroundTime.begin("sign-in") { [weak self] in self?.loop?.close() }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    // no time granted: close now, or iOS may take the port away without a word
                    if self?.time?.granted != true { self?.loop?.close() }
                }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let loop = self.loop else { return }
                    self.time?.end()
                    self.time = BackgroundTime.begin("sign-in") { [weak self] in self?.loop?.close() }
                    Task { do { try await loop.reopen() } catch { lost() } }
                }
            }
        ]
    }

    private func end() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        loop?.close(); loop = nil
        web?.cancel(); web = nil
        time?.end(); time = nil
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.keyWindow ?? scene?.windows.first ?? ASPresentationAnchor()
    }
}
