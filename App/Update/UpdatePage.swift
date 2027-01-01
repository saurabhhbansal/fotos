#if !APPSTORE
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

/// "Software Update", like the page of that name in Settings: the new version, one button, and below it how updates are done.
struct UpdatePage: View {
    @State private var check = UpdateCheck.shared
    @State private var update = AppUpdate.shared
    @Environment(\.openURL) private var openURL
    @State private var choosing = false
    @State private var picked: Picked?
    @State private var password = ""
    @State private var asking = false
    @State private var reading = false
    @State private var wrong: String?
    @State private var removing = false

    private struct Picked { var p12: Data?; var profile: Data? }

    var body: some View {
        List {
            Section { version } footer: { if let p = update.problem { Text(verbatim: p).foregroundStyle(.red).accessibilityIdentifier("update.problem") } }
            if update.way == .certificate {
                if update.certificate != nil {
                    Section {
                        Toggle("Automatic Updates", isOn: Binding { update.auto } set: { on in
                            update.auto = on
                            if on { Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) } }
                        })
                        .disabled(!update.canSign)
                        .accessibilityIdentifier("update.auto")
                    } footer: { Text("Fotos downloads and signs new versions on Wi-Fi by itself and tells you when one is ready. Installing takes one tap, because iOS always asks.") }
                }
                certificate
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Software Update").navigationBarTitleDisplayMode(.inline)
        .onAppear { check.check() }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.pkcs12, UTType(filenameExtension: "mobileprovision") ?? .data, .data], allowsMultipleSelection: true) { r in
            if case .success(let all) = r { take(all) }
        }
        .alert("Certificate Password", isPresented: $asking) {
            SecureField("Password", text: $password).accessibilityIdentifier("update.password")
            Button("Add") { add() }
            Button("Cancel", role: .cancel) { picked = nil; password = "" }
        } message: { Text("It came with your certificate. Fotos uses it once and doesn’t keep it.") }
        .alert("Certificate Not Added", isPresented: Binding { wrong != nil } set: { if !$0 { wrong = nil } }) { Button("OK") {} } message: { Text(verbatim: wrong ?? "") }
        .confirmationDialog("Remove the certificate from Fotos?", isPresented: $removing, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { update.removeCertificate() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Fotos stays installed. You then update it with your signer app.") }
    }

    // MARK: The version

    private func guide() { if let u = AgentConfig.url(AppInfo.getPage) { openURL(u) } }
    private func size(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }

    @ViewBuilder private var version: some View {
        HStack(spacing: 14) {
            Image("FotosIcon").resizable().scaledToFit().frame(width: 60, height: 60).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if let v = check.newer {
                    Text(verbatim: "Fotos \(v.name)").font(.headline)
                    if update.canFetch, let f = update.file { Text(verbatim: size(f.size)).font(.subheadline).foregroundStyle(.secondary) }
                } else {
                    Text(verbatim: "Fotos \(AppInfo.version)").font(.headline)
                    Text("Fotos is up to date").font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine).accessibilityIdentifier("update.version")
        if check.newer != nil { action }
    }

    @ViewBuilder private var action: some View {
        switch update.phase {
        case .downloading(let p):
            ProgressView(value: p) { Text("Downloading…") }.accessibilityIdentifier("update.progress")
            Button("Cancel", role: .cancel) { update.cancel() }
        case .preparing(let p):
            ProgressView(value: p) { Text("Preparing…") }.accessibilityIdentifier("update.progress")
            Button("Cancel", role: .cancel) { update.cancel() }
        case .installing(let step):
            HStack(spacing: 12) {
                ProgressView()
                Text(step == .asking ? "Tap Install when iOS asks. Then go to the Home Screen and wait until the icon is done."
                        : "Fotos closes now and is updated. Open it again in a moment.")
            }
            .accessibilityElement(children: .combine).accessibilityIdentifier("update.installing")
            if step == .asking { Button("Not Now") { update.stopAsking() }.accessibilityIdentifier("update.later") }
        case .ready:
            Button("Install Now") { update.install() }.disabled(!update.canSign).accessibilityIdentifier("update.install")
        case .idle:
            if update.canFetch, update.canSign {
                Button("Download and Install") { update.prepare(install: true) }.accessibilityIdentifier("update.get")
            } else if update.canFetch, update.way == .store {
                Button("Update with SideStore or AltStore") { Task { if !(await update.openStore()) { guide() } } }.accessibilityIdentifier("update.store")
            } else {
                if update.canFetch, update.way == .certificate, update.certificate == nil {
                    Button("Add Certificate…") { choosing = true }.accessibilityIdentifier("update.add")
                }
                Button("Update with Your Signer App") { guide() }.accessibilityIdentifier("update.page")
            }
        }
    }

    // MARK: The certificate

    @ViewBuilder private var certificate: some View {
        Section {
            if let c = update.certificate?.certificate {
                LabeledContent("Certificate") { Text(verbatim: c.name).lineLimit(2).multilineTextAlignment(.trailing) }.accessibilityIdentifier("update.certificate")
                if let d = update.lasts { LabeledContent("Valid Until") { Text(d, format: .dateTime.day().month().year()) } }
                if let p = update.certificateProblem { Text(verbatim: p.localizedDescription).foregroundStyle(.red) }
                Button(update.certificateProblem == nil ? "Replace…" : "Add New Files…") { choosing = true }.disabled(reading || update.busy).accessibilityIdentifier("update.replace")
                Button("Remove Certificate…", role: .destructive) { removing = true }.disabled(update.busy).accessibilityIdentifier("update.remove")
            } else if reading {
                HStack(spacing: 12) { ProgressView(); Text("Checking…") }
            } else {
                Button("Add Certificate…") { choosing = true }.accessibilityIdentifier("update.choose")
            }
        } header: { Text("Your Certificate") } footer: {
            Text("With your own signing certificate Fotos can update itself. Choose the .p12 file you got with it, and its .mobileprovision file if you have a newer one. Both stay in the Keychain of this device. They are never sent, backed up or written to a log.")
        }
    }

    /// After a tap on the notification, over whatever is open
    struct Asked: ViewModifier {
        @State private var update = AppUpdate.shared
        func body(content: Content) -> some View {
            content.sheet(isPresented: $update.asked) {
                NavigationStack { UpdatePage().toolbar { ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { update.asked = false } } } }
            }
        }
    }

    private func take(_ all: [URL]) {
        var p = Picked()
        for u in all {
            let opened = u.startAccessingSecurityScopedResource()
            defer { if opened { u.stopAccessingSecurityScopedResource() } }
            guard let n = try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize, n < 5 << 20, let d = try? Data(contentsOf: u) else { continue }
            if SigningProfile(d) != nil { p.profile = d } else { p.p12 = d }
        }
        picked = p
        if p.p12 != nil { password = ""; asking = true; return }
        guard let d = p.profile else { wrong = UpdateCertificate.Problem.unreadable.localizedDescription; return }
        guard update.certificate != nil else { wrong = UpdateCertificate.Problem.unreadable.localizedDescription; return }
        do { try update.add(profile: d) } catch { wrong = error.localizedDescription }
    }
    private func add() {
        guard let p = picked, let d = p.p12 else { return }
        let word = password
        password = ""; picked = nil; reading = true
        Task {
            do { try await update.add(d, password: word, profile: p.profile) } catch { wrong = error.localizedDescription }
            reading = false
        }
    }
}
#endif
