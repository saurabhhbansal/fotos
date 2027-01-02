import SwiftUI

/// A problem report to the developer: a few words if somebody likes, what else goes along, and Send. Nothing leaves before that.
/// Opened from About Fotos, and offered after a crash (`CrashAsk`).
struct ReportPage: View {
    let kind: ReportRequest.Kind
    @Environment(\.dismiss) private var dismiss
    @AppStorage(CrashAsk.setting) private var asksAfterCrash = true
    @State private var note = ""
    @State private var reply = ""
    @State private var made: ProblemReport.Made?
    @State private var sending = false
    @State private var sent = false
    @State private var failure: ReportSender.Failure?

    private var words: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// A report of a crash says enough without words
    private var ready: Bool { made != nil && (kind == .crash || !words.isEmpty) }

    var body: some View {
        NavigationStack {
            Group {
                if sent {
                    ContentUnavailableView("Report Sent", systemImage: "checkmark.circle", description: Text("Thank you. It helps to make Fotos better."))
                        .accessibilityIdentifier("problem.sent")
                } else {
                    form
                }
            }
            .navigationTitle(kind == .crash ? "Fotos Closed Unexpectedly" : "Report a Problem")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if sent {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(kind == .crash ? "Not Now" : "Cancel") { dismiss() }.accessibilityIdentifier("problem.cancel")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if sending { ProgressView() }
                        else { Button("Send", action: send).bold().disabled(!ready).accessibilityIdentifier("problem.send") }
                    }
                }
            }
        }
        .presentationDetents([.large])
        // what was typed is not lost by a swipe
        .interactiveDismissDisabled(!sent && (sending || !words.isEmpty))
        .task { if made == nil { made = await ProblemReport.make(limit: ReportRules.longestReport) } }
    }

    private var form: some View {
        Form {
            if let failure {
                Section {
                    Label(Self.why(failure), systemImage: "exclamationmark.triangle").foregroundStyle(.red).accessibilityIdentifier("problem.failed")
                    if let file = made?.file {
                        ShareLink(item: file, preview: SharePreview("Fotos Log")) { Text("Share It Instead") }
                    }
                }
            }
            Section {
                TextField(kind == .crash ? "What were you doing? (optional)" : "What went wrong?", text: $note, axis: .vertical)
                    .lineLimit(4...10)
                    .accessibilityIdentifier("problem.note")
            } footer: {
                if kind == .crash { Text("Send a report so that it can be fixed. Nothing is sent until you tap Send.") }
            }
            Section {
                TextField("Email, if you want an answer", text: $reply)
                    .keyboardType(.emailAddress).textContentType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("problem.reply")
            }
            Section {
                if let text = made?.text {
                    NavigationLink("See What’s Sent") { ReportText(text: text) }.accessibilityIdentifier("problem.see")
                } else {
                    LabeledContent("See What’s Sent") { ProgressView() }
                }
            } footer: {
                Text("Also sent: how the app stands, what the system reported about crashes, and the app’s log. No photos, names, places or passwords. The developer gets it by email.")
            }
            Section {
                if kind == .crash {
                    Button("Don’t Ask After a Crash") { asksAfterCrash = false; dismiss() }.accessibilityIdentifier("problem.never")
                } else {
                    Toggle("Ask to Report After a Crash", isOn: $asksAfterCrash).accessibilityIdentifier("problem.aftercrash")
                }
            }
        }
        .disabled(sending)
    }

    private static func why(_ failure: ReportSender.Failure) -> LocalizedStringKey {
        switch failure {
        case .offline: "The report could not be sent. Check your connection and try again."
        case .busy: "Too many reports at once. Try again in a minute."
        case .unavailable: "Reports can’t be taken at the moment. Try again later."
        }
    }

    private func send() {
        guard let made else { return }
        // the first line says what a problem is about; a crash is known by where it happened
        let title = kind == .crash ? made.title : String(words.prefix { !$0.isNewline }.prefix(60))
        let report = ReportRequest(kind: kind, app: "\(AppInfo.version) (\(AppInfo.build))", title: title, note: note, reply: reply, report: made.text)
        sending = true
        failure = nil
        Task {
            do {
                try await ReportSender.send(report)
                Haptics.success()
                sent = true
                PerfLog.mark("report: sent")
            } catch {
                failure = error as? ReportSender.Failure ?? .unavailable
                PerfLog.mark("report: not sent, \(failure.map { "\($0)" } ?? "?")")
            }
            sending = false
        }
    }

    /// The text that goes along, line by line: as one text a long log takes seconds to lay out
    private struct ReportText: View {
        let text: String
        var body: some View {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(lines.indices, id: \.self) { i in Text(verbatim: String(lines[i])) }
                }
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("What’s Sent").navigationBarTitleDisplayMode(.inline)
        }
    }

    /// Offers the page after a crash, once nothing else is open
    struct AfterCrash: ViewModifier {
        let free: Bool
        @State private var shown = false

        func body(content: Content) -> some View {
            content
                .task(id: free && CrashAsk.shared.due) {
                    guard free, CrashAsk.shared.due else { return }
                    // after the first look at the library, and with iOS' own report there if it comes at once
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled { shown = true }
                }
                .sheet(isPresented: $shown) { ReportPage(kind: .crash).onAppear { CrashAsk.shared.asked() } }
        }
    }
}
