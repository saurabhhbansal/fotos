import Foundation

// The log a user can send: nothing personal in it, and iOS' reports readable. Everything here is made up.
nonisolated(unsafe) var failed = 0
func check(_ ok: Bool, _ what: String) { if !ok { failed += 1; print("FAILED:", what) } }

@main enum Check {
    static func main() {
        let bad = [
            "The file “Anna in Rome.HEIC” couldn’t be opened because there is no such file.": ["Anna", "Rome"],
            "hide: not all files in Drime – IMG_1234.MOV is missing": ["IMG_1234"],
            "Drime 404: https://app.drime.cloud/api/v1/file-entries/9981?token=abcDEF": ["9981", "abcDEF", "api/v1"],
            "signed in as anna.example+x@mail.example.org": ["anna", "mail.example"],
            "Authorization: Bearer 12|kd8fjsk39dkslf": ["kd8fjsk39dkslf"],
            "/var/mobile/Containers/Data/Application/AB/Library/x.db: disk I/O error": ["Containers", "x.db"],
            "asset 9F1C2D3E-1111-2222-3333-444455556666/L0/001 failed": ["9F1C2D3E", "L0"],
            "hash 9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08": ["9f86d081"],
            "export: Passport scan Maria.pdf could not be read": ["Passport", "scan", "Maria"],
            "/private/var/tmp/Anna in Rome 2.HEIC: no such file": ["Anna", "Rome"],
            "upload failed – Tax 2026 (Maria Example).docx, 3 tries": ["Example"],
            "album \"Birthday Ben\" not refreshed": ["Birthday", "Ben"],
        ]
        for (text, secrets) in bad {
            let c = LogText.clean(text)
            for s in secrets { check(!c.contains(s), "\(s) stays in: \(c)") }
        }
        check(LogText.clean("https://app.drime.cloud/api/v1/x timed out") == "<app.drime.cloud> timed out", "the host stays")
        for keep in ["backup: item failed – network", "index built: auth=3 canRead=true items=48213 months=71", "people (Apple): 812 photos, 1204 faces in 3310 ms",
                     "Drime 503: busy", "HANG 1240 ms (busy 1100 ms) · Library, 5 columns"] { check(LogText.clean(keep) == keep, "unchanged: \(keep)") }
        check(LogText.clean(String(repeating: "word ", count: 400)).count < 610, "long texts are cut")
        check(!LogText.clean("a\nb").contains("\n"), "one line")

        let frame: [String: Any] = ["binaryName": "Fotos", "binaryUUID": "70B89F27", "offsetIntoBinaryTextSegment": 74565,
                                    "subFrames": [["binaryName": "UIKitCore", "binaryUUID": "1", "offsetIntoBinaryTextSegment": 16] as [String: Any]]]
        let payload: [String: Any] = ["crashDiagnostics": [["diagnosticMetaData": ["exceptionType": 6, "signal": 5, "osVersion": "iPhone OS 27.0 (24A1)",
                                                                                  "terminationReason": "Namespace SIGNAL, Code 5"],
                                                            "callStackTree": ["callStackPerThread": true, "callStacks": [
                                                                ["threadAttributed": false, "callStackRootFrames": [["binaryName": "wrong"]]],
                                                                ["threadAttributed": true, "callStackRootFrames": [frame]]]]] as [String: Any]]]
        let lines = LogText.report(try! JSONSerialization.data(withJSONObject: payload))
        check(lines.count == 3 && lines[0].hasPrefix("CRASH") && lines[0].contains("signal 5") && lines[0].contains("SIGNAL, Code 5"), "what happened: \(lines)")
        check(lines.count == 3 && lines[1].contains("Fotos + 0x12345 (70B89F27)") && lines[2].contains("UIKitCore + 0x10"), "where: \(lines)")
        check(LogText.report(Data("no json".utf8)).isEmpty, "unreadable reports are left out")

        check(LogText.energy(.init()) == nil, "a day without the app is no line")
        check(LogText.energy(.init(front: 1260, background: 45, cpu: 88, gpu: 30, wifi: 512.4, cellular: 0, light: 41.6))
              == "Energy: used 21 min · in the background 45 s · CPU 88 s · GPU 30 s · Wi-Fi 512 MB · cellular 0 MB · light 42 of 100", "a day in one line")
        check(LogText.energy(.init(background: 300, cpu: 3)) == "Energy: in the background 5 min · CPU 3 s", "what iOS did not say is left out")

        print(failed == 0 ? "Log: ok" : "Log: \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
