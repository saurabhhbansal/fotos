import SwiftUI

/// Work of others that is in the app, with the licence texts it asks to be passed on with: Resources/acknowledgements.json. The names and
/// addresses in it are plain text on purpose: no way from here to a page that offers the app elsewhere.
/// scripts/check-acknowledgements.py looks after it: every model the app is built with has its entry.
struct Acknowledgements: Decodable {
    struct Project: Decodable, Identifiable {
        let name, use, notice, license: String
        /// The model in the app this is about
        let file: String?
        var id: String { name }
    }
    let projects: [Project]
    let texts: [String: String]

    static let all: Acknowledgements? = Bundle.main.url(forResource: "acknowledgements", withExtension: "json")
        .flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(Acknowledgements.self, from: $0) }
}

struct AcknowledgementsPage: View {
    var body: some View {
        List {
            Section {
                ForEach(Acknowledgements.all?.projects ?? []) { p in
                    NavigationLink { LicensePage(project: p) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: p.name)
                            Text(verbatim: p.use).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: {
                // Koofr asks for a link where its logo is used
                Text("Fotos uses the work of these projects. Thank you. The names and logos of cloud services belong to their companies, Koofr’s among them: [koofr.eu](https://koofr.eu).")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Acknowledgements").navigationBarTitleDisplayMode(.inline)
    }
}

private struct LicensePage: View {
    let project: Acknowledgements.Project

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(verbatim: project.license).font(.headline)
                Text(verbatim: project.notice)
                if let t = Acknowledgements.all?.texts[project.license] { Text(verbatim: t).font(.footnote).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(20)
            .textSelection(.enabled)
        }
        .navigationTitle(Text(verbatim: project.name)).navigationBarTitleDisplayMode(.inline)
    }
}
