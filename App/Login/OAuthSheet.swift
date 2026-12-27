import AuthenticationServices
import UIKit

/// A provider's own sign-in page in the system's sheet (never a web view of the app, which could read what is typed), and
/// a listener on 127.0.0.1 for its answer. One object per attempt. Used for Drime and for Cloudflare.
///
/// The sheet belongs to the app, so the app stays in front and can listen. If the user leaves (password manager, a code in
/// Mail), iOS gives it about 30 seconds; then the listener is closed and opened again on the same port when they return.
@MainActor
final class OAuthSheet: NSObject, ASWebAuthenticationPresentationContextProviding {
    /// `refused`: the provider's error word
    enum Failure: Error { case cancelled, refused(String), timeout, interrupted }

    private enum Event: Sendable { case answer(OAuthCallback), closed(done: Bool), timeout, lost }
    private static let patience: Duration = .seconds(600)

    private var web: ASWebAuthenticationSession?
    private var loop: OAuthLoopback?
    private var time: BackgroundTime?
    private var observers: [NSObjectProtocol] = []

    /// `page` makes the address to open from the redirect address; `exchange` gets the code and the same redirect address.
    /// `ports`: the only ones the provider knows; nil: any.
    func run<T: Sendable>(state: String, ports: [UInt16]? = nil, page: (String) -> URL,
                          exchange: @MainActor (_ code: String, _ redirect: String) async throws -> T) async throws -> T {
        let (events, post) = AsyncStream.makeStream(of: Event.self)
        let loop = OAuthLoopback(state: state) { post.yield(.answer($0)) }
        self.loop = loop
        defer { end() }
        let port: UInt16
        do { port = try await loop.open(ports: ports) } catch { throw Failure.interrupted }
        let redirect = DrimeOAuth.redirect(port: port)
        watch { post.yield(.lost) }

        let web = ASWebAuthenticationSession(url: page(redirect), callback: .customScheme(DrimeOAuth.doneScheme)) { @Sendable (_, error) in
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
                return try await exchange(code, redirect)
            case .answer(.refused(let error, _)): throw Failure.refused(error)
            // the listener reports first; a sheet that closes without its answer was closed by hand
            case .closed(let done): throw done ? Failure.interrupted : Failure.cancelled
            case .timeout: throw Failure.timeout
            case .lost: throw Failure.interrupted
            }
        }
        throw CancellationError()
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
                    // closed again before it was ready (left once more): the next return opens it
                    Task { do { try await loop.reopen() } catch is CancellationError {} catch { lost() } }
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
