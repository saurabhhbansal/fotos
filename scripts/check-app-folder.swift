// Which folder in Drime the app takes for its own (App/Drime/AppFolder.swift).
// swiftc -parse-as-library App/Drime/AppFolder.swift scripts/check-app-folder.swift -o /tmp/check-app-folder && /tmp/check-app-folder
@main enum CheckAppFolder {
    static func main() {
        typealias F = AppFolder.Found
        func check(_ l: [F], _ want: AppFolder.Choice, _ what: String) {
            let got = AppFolder.choose(l)
            precondition(got == want, "\(what): \(got)")
        }
        check([], .make("Fotos"), "a new account")
        check([F(id: 1, name: "Fotos", content: ["analysis-v1.lzfse"])], .use(1), "ours, with the analysis")
        check([F(id: 1, name: "Fotos", content: ["Shared"])], .use(1), "ours, with shared albums")
        check([F(id: 1, name: "Fotos", content: [])], .use(1), "made a moment ago")
        check([F(id: 1, name: "Fotos", content: ["Summer", "IMG_1.HEIC"])], .make("Fotos App"), "somebody's own photos are left alone")
        check([F(id: 1, name: "Fotos", content: ["Summer"]), F(id: 2, name: "Fotos App", content: ["AI Assistants"])], .use(2), "and the next time ours is found")
        check([F(id: 1, name: "Fotos", content: []), F(id: 2, name: "Fotos", content: ["Shared"])], .use(2), "the one in use, not the empty one")
        check([F(id: 1, name: "Fotos", content: [], foreign: true)], .make("Fotos App"), "one that somebody else shared is not ours")
        check([F(id: 1, name: "My Fotos", content: ["Shared"])], .make("Fotos"), "a similar name is another folder")
        print("app folder: ok")
    }
}
