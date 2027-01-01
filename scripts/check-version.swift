import Foundation

// Which release counts as an update
nonisolated(unsafe) var failed = 0
func check(_ ok: Bool, _ what: String) { if !ok { failed += 1; print("FAILED:", what) } }

@main enum Check {
    static func main() {
        func v(_ s: String) -> AppVersion { AppVersion(s)! }

        check(v("v1.0") < v("1.0.1") && v("1.0.1") < v("1.1") && v("1.9") < v("1.10"), "numbers, not letters")
        check(v("1.1-beta.2") < v("v1.1") && v("1.1-beta.2") < v("1.1-beta.10") && v("1.0") < v("1.1-beta.1"), "a beta comes before its version")
        check(v("1.0") == v("v1.0.0"), "1.0 is 1.0.0")
        check(v("v1.0.0").name == "1.0" && v("1.1.2").name == "1.1.2" && v("v1.2-beta.3").name == "1.2 beta 3", "names")
        for no in ["", "v", "1", "homeroll-audited", "1.0-rc.1", "1..2", "1.0-beta", "1.0-beta.0", "1.2.3.4", "1.0-beta.2-x"] {
            check(no == "1" ? AppVersion(no) != nil : AppVersion(no) == nil, "no version: \(no)")
        }

        func release(_ tag: String, _ at: String = "2027-01-05T10:00:00Z", beta: Bool = false, draft: Bool = false, file: String = "Fotos.ipa") -> String {
            #"{"tag_name":"\#(tag)","prerelease":\#(beta),"draft":\#(draft),"published_at":\#(draft ? "null" : "\"\(at)\""),"assets":[{"name":"\#(file)"}],"body":"x"}"#
        }
        func newest(_ all: [String], betas: Bool) -> String? {
            AppRelease.newest(AppRelease.decode(Data(("[" + all.joined(separator: ",") + "]").utf8)), betas: betas)?.name
        }
        let old = [release("v2.1.0-beta.8", "2026-12-25T11:58:27Z", beta: true), release("v2.0.11", "2026-12-19T10:00:00Z", beta: true)]
        check(newest(old, betas: true) == nil, "the versions before 1.0 are not newer")
        check(newest([release("v1.0")] + old, betas: false) == "1.0", "the finished one")
        check(newest([release("v1.1-beta.2", beta: true), release("v1.0")] + old, betas: false) == "1.0", "no beta for a finished version")
        check(newest([release("v1.1-beta.2", beta: true), release("v1.0")] + old, betas: true) == "1.1 beta 2", "a beta hears of betas")
        check(newest([release("v1.1-beta.2", beta: true), release("v1.1")], betas: true) == "1.1", "and of the finished version after them")
        check(newest([release("v1.2", file: "notes.txt"), release("v1.3", draft: true), release("v1.1")], betas: false) == "1.1", "only what can be installed")
        check(newest(["{}"], betas: false) == nil, "nothing readable")

        check(v("v1.2-beta.3").tag == "1.2-beta.3" && v("1.4.0").tag == "1.4", "as in a release's name")

        // The file the app may fetch itself
        func file(_ tag: String, _ name: String = "Fotos.ipa", digest: String? = "sha256:" + String(repeating: "ab", count: 32), host: String = "github.com/saurabhhbansal") -> UpdateFile? {
            let all = #"[{"tag_name":"\#(tag)","prerelease":false,"draft":false,"published_at":"2027-01-05T10:00:00Z","assets":[{"name":"\#(name)","size":5,"digest":\#(digest.map { "\"\($0)\"" } ?? "null"),"browser_download_url":"https://\#(host)/fotos/releases/download/\#(tag)/\#(name)"}]}]"#
            return AppRelease.file(AppRelease.decode(Data(all.utf8)), betas: false, from: "https://github.com/saurabhhbansal/fotos")
        }
        check(file("v1.4")?.version == "1.4" && file("v1.4")?.sha256.count == 64, "the app file with its checksum")
        check(file("v1.4", digest: nil) == nil && file("v1.4", digest: "sha256:12") == nil, "never without a checksum")
        check(file("v1.4", "Other.ipa") == nil && file("v1.4", host: "example.com") == nil, "only the project's own file")

        print(failed == 0 ? "Version: ok" : "Version: \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
