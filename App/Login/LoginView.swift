import SwiftUI

/// Connect Drime: "Sign in with Drime" once the app is registered there (`DrimeOAuth.registeredClientID`), and a personal
/// access token as the second way. Either is kept in the iPhone's Keychain; there is no account or password in the app –
/// your library works without it, backup needs it.
struct DrimeConnectForm: View {
    static let tokenPage = URL(string: "https://app.drime.cloud/account-settings#developers")!
    var onConnected: () -> Void = {}
    @State private var token = ""
    @State private var busy = false
    @State private var error: String?
    @State private var withToken = false
    @State private var signing = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 12) {
            if DrimeOAuth.available {
                signIn
                if withToken { tokenField }
                message
                if withToken { connectButton.buttonStyle(.glass); tokenHelp } else { tokenChoice }
            } else {
                tokenField
                message
                connectButton.buttonStyle(.glassProminent)
                tokenHelp
            }
        }
    }

    @ViewBuilder private var message: some View {
        if let error { Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center) }
    }

    // MARK: Sign in with Drime

    private var signIn: some View {
        Button { Task { await signInNow() } } label: {
            Group { if signing { LoadingIndicator().tint(.white) } else { Text("Sign in with Drime").font(.headline) } }
                .frame(maxWidth: .infinity, minHeight: 50)
        }
        .buttonStyle(.glassProminent)
        .disabled(busy)
        .accessibilityIdentifier("drime.signin")
    }

    private func signInNow() async {
        guard !busy else { return }
        signing = true; defer { signing = false }
        await attempt { _ = try await DrimeConnection.shared.signIn() }
    }

    private var tokenChoice: some View {
        Button("Use an access token instead") { withAnimation(.smooth) { withToken = true } }
            .font(.footnote)
            .buttonStyle(.borderless)
            .disabled(busy)
            .accessibilityIdentifier("drime.token")
    }

    // MARK: Access token

    private var tokenField: some View {
        HStack {
            Image(systemName: "key.horizontal").frame(width: 24).foregroundStyle(.secondary)
            SecureField(String(localized: "Drime access token"), text: $token)
                .textContentType(.password).textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.go).onSubmit { Task { await connect() } }
            if token.isEmpty {
                Button { if let s = UIPasteboard.general.string { token = s } } label: {
                    Image(systemName: "doc.on.clipboard")
                }
                .accessibilityLabel(String(localized: "Paste"))
            }
        }
        .padding(.horizontal, 18).frame(height: 54)
        .glassEffect(.regular, in: .capsule)
    }

    private var connectButton: some View {
        Button { Task { await connect() } } label: {
            Group { if busy, !signing { LoadingIndicator().tint(.white) } else { Text(String(localized: "Connect Drime")).font(.headline) } }
                .frame(maxWidth: .infinity, minHeight: 50)
        }
        .disabled(busy || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var tokenHelp: some View {
        Button(String(localized: "Create a token in Drime: Settings → Developers")) { openURL(Self.tokenPage) }
            .font(.footnote)
    }

    private func connect() async {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        await attempt {
            do { try await DrimeConnection.shared.use(token: t) } catch DrimeError.http(401, _) { throw Refused() }
        }
    }

    private struct Refused: LocalizedError {
        var errorDescription: String? { String(localized: "Drime did not accept this token.") }
    }

    private func attempt(_ work: () async throws -> Void) async {
        guard !busy else { return }
        busy = true; error = nil; defer { busy = false }
        do {
            try await work()
            token = ""
            Haptics.success()
            onConnected()
        } catch DrimeSignIn.Failure.cancelled {
            // closed by hand: nothing to say
        } catch {
            Haptics.error()
            self.error = error.localizedDescription
        }
    }
}

/// Only shown if the app was disconnected and the library is not available yet (kept for the app's root switch).
struct LoginView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var scheme
    private var dark: Bool { scheme == .dark }
    var body: some View {
        ZStack {
            LinearGradient(colors: [dark ? Color(red: 0.05, green: 0.07, blue: 0.16) : Color(red: 0.86, green: 0.91, blue: 1), .page], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            VStack(spacing: 18) {
                Spacer()
                Image(systemName: "photo.on.rectangle.angled").font(.system(size: 64)).symbolRenderingMode(.multicolor)
                Text(verbatim: "Fotos").font(.system(size: 40, weight: .bold))
                Text(String(localized: "Your library, backed up to Drime")).foregroundStyle(.secondary)
                DrimeConnectForm { app.loggedIn = true }.padding(.top, 20)
                Button(String(localized: "Not now")) { app.loggedIn = true }.padding(.top, 4)
                Spacer(); Spacer()
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, 28)
        }
    }
}
