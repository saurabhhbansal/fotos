import CryptoKit
import Foundation

/// "Allow Access to Drime" for the user's own server: Drime's page (`OAuthSheet`) for a second Drime application. What comes
/// back is handed to the server as it is; nothing about the app's own sign-in is read or changed.
@MainActor
enum ServerSignIn {
    static var available: Bool { !AgentConfig.drimeServerClientID.isEmpty }

    /// `OAuthSheet.Failure.cancelled`: the user closed the page.
    static func run() async throws -> AgentConsent {
        let client = AgentConfig.drimeServerClientID
        let state = DrimeOAuth.random(), verifier = DrimeOAuth.random(48)
        let challenge = DrimeOAuth.challenge(verifier) { Data(SHA256.hash(data: $0)) }
        do {
            return try await OAuthSheet().run(state: state, page: { redirect in
                DrimeOAuth.authorize(client: client, redirect: redirect, state: state, challenge: challenge, scopes: AgentConsent.scopes)
            }, exchange: { code, redirect in
                AgentConsent(code: code, verifier: verifier, redirect: redirect, client: client)
            })
        } catch let e as OAuthSheet.Failure {
            switch e {
            case .cancelled: throw e
            case .refused(let error):
                throw AgentWorker.Failure(text: error == "access_denied"
                    ? String(localized: "Drime did not allow the server in. If you did not decline it yourself, use a Drime token instead: Drime limits how many people can use this before it has reviewed it.")
                    : String(localized: "Drime could not complete this. Try again later or use a Drime token."))
            case .timeout: throw AgentWorker.Failure(text: String(localized: "The sign-in took too long. Please try again."))
            case .interrupted: throw AgentWorker.Failure(text: String(localized: "The sign-in was interrupted. Please try again."))
            }
        }
    }
}
