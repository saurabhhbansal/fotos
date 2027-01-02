import Photos
import SwiftUI

/// The first start, one question per page: what the app does, which cloud, and the backup to it. Nothing is uploaded before
/// the last answer, and the page can't be swiped away.
struct OnboardingView: View {
    /// The page about what the app does; nil: shown before (after disconnecting, or the app was moved)
    let welcome: WhatsNew?
    @Environment(\.dismiss) private var dismiss
    @State private var path: [Step] = []

    private enum Step: Hashable { case clouds, backup }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let welcome { WelcomePage(news: welcome) { path.append(.clouds) } } else { clouds }
            }
            .navigationDestination(for: Step.self) { step in
                switch step {
                case .clouds: clouds
                case .backup: BackupConsentView(done: { dismiss() })
                }
            }
        }
        .interactiveDismissDisabled()
        .presentationDetents([.large])
    }

    private var clouds: some View {
        CloudsStep(next: { path.append(.backup) }) { BackupEngine.shared.consent(false); dismiss() }
    }
}

private struct WelcomePage: View {
    let news: WhatsNew
    let next: () -> Void

    var body: some View {
        SetupPage(art: .image("FotosIcon"), title: "Welcome to Fotos", titleID: "whatsnew.title") {
            Section { WhatsNewItems(items: news.items) }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        } answers: {
            AnswerButton(title: "Continue", action: next).accessibilityIdentifier("whatsnew.continue")
        }
        .onAppear { WhatsNew.markSeen() }
    }
}

/// Connect one cloud or several, then go on
private struct CloudsStep: View {
    let next: () -> Void
    /// Without a cloud: the library of this iPhone only
    let skip: () -> Void
    @State private var drime = DrimeConnection.shared
    @State private var connecting: CloudProvider?
    /// Everything is read from the old app, but this one has to start once more
    @State private var restart = MoveArchive.ready

    var body: some View {
        if restart { MoveReady() } else { list }
    }

    private var list: some View {
        SetupPage(art: .symbol("icloud.and.arrow.up"), title: "Choose Your Cloud",
                  message: "Your originals are backed up to the cloud you connect. Small previews stay on this \(Devices.kind).",
                  titleID: "clouds.title") {
            if MoveArchive.mayImport {
                Section { MoveImport { restart = true } }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
            }
            CloudList { connecting = $0 }
        } answers: {
            AnswerButton(title: "Next", action: next).disabled(!drime.shownAsConnected).accessibilityIdentifier("clouds.next")
            if !drime.shownAsConnected {
                AnswerButton(title: "Not Now", prominent: false, action: skip).accessibilityIdentifier("consent.later")
            }
        }
        .navigationDestination(item: $connecting) { _ in ConnectDrimePage() }
        .task { await askForPhotos() }
    }

    private func askForPhotos() async {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined else { return }
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        PhotoIndex.shared.rebuild()
        PhotosWatch.shared.start()   // new photos count from now on
    }
}
