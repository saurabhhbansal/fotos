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

        print(failed == 0 ? "Version: ok" : "Version: \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
