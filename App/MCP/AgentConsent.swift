import Foundation

/// The user's "Allow" at Drime for their own server (docs/mcp-format.md, section 7). Foundation only: checked by
/// scripts/check-mcp.swift. The app does not redeem it: only the server ever has the tokens, and the app's own sign-in is
/// another authorization of another Drime application.
struct AgentConsent: Sendable, Equatable {
    var code: String
    var verifier: String
    var redirect: String
    var client: String

    /// `consent` in the body of /api/connect
    var body: [String: String] { ["code": code, "code_verifier": verifier, "redirect_uri": redirect, "client_id": client] }

    /// What the server calls: list a folder, read a file, add one (Drime's scope table: `drive/…`, `file-entries…`, `uploads…`)
    static let scopes = ["files.write"]
}

/// How the server gets into the user's Drime
enum AgentDrimeAccess: Sendable {
    /// Made by hand in Drime
    case token(String)
    /// Asks the user, as late as possible: what Drime gives is good for a minute
    case allow(@MainActor @Sendable () async throws -> AgentConsent)
}

enum AgentAccess {
    /// Once a day the app lets the server look after its sign-in: it renews one that is a week old, because an unused one
    /// ends after 90 days. That also tells the app when Drime has ended it.
    static func due(last: Date?, now: Date) -> Bool {
        guard let last, last <= now else { return true }
        return now.timeIntervalSince(last) >= 86_400
    }

    /// What is left to do in Drime after the server has gone. `revoked`: the server ended its sign-in itself.
    static func rest(signIn: Bool, revoked: Bool?) -> String? {
        if !signIn { return "Now delete the token you made for this server in Drime under Settings, Developers." }
        return revoked == true ? nil : "If Drime still lists the server under Settings, Devices & apps, disconnect it there."
    }

    /// A server that is set up anew forgets the sign-in it had, without ending it.
    static let forgotten = "If Drime still lists the server’s earlier sign-in under Settings, Devices & apps, disconnect it there."

    /// The server did not answer when it should have let go.
    static func unreachable(signIn: Bool) -> String {
        signIn ? "The server could not be reached and still has its access. End it in Drime under Settings, Devices & apps."
            : "The server could not be reached and still has its token. Delete the token in Drime under Settings, Developers."
    }
}
