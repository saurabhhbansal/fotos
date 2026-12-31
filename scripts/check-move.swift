// What goes from one install to another (App/Backup/MoveFile.swift).
// swiftc -parse-as-library App/Backup/MoveFile.swift scripts/check-move.swift -o /tmp/check-move && /tmp/check-move
import Foundation

@main enum CheckMove {
    static func main() throws {
        typealias S = MoveSettings
        func check(_ ok: Bool, _ what: String) { if !ok { print("FAILED: \(what)"); exit(1) } }
        let device = "0b7c1c0e-6f0e-4a53-9a55-6c1f0e6f5a11", a = "0B7C1C0E-6F0E-4A53-9A55-6C1F0E6F5A11", b = "1B7C1C0E-6F0E-4A53-9A55-6C1F0E6F5A12"

        for people in [true, false] {
            let n = MoveFile.name(device, people: people), p = MoveFile.parse(n), twin = MoveFile.parse(n.replacingOccurrences(of: ".deflate", with: " (1).deflate"))
            check(p?.device == device && p?.people == people && twin?.device == device && twin?.people == people, "name and back")
        }
        for bad in ["move-v1-.deflate", "move-v1-x.deflate", "analysis-v2-\(device)-0001.deflate", "move-v1-\(device).json"] { check(MoveFile.parse(bad) == nil, "not one: \(bad)") }

        // sign-ins, keys, consents and what an install notes about itself stay behind
        for k in ["drime.account", "devices.id", "devices.list", "agents.link", "agents.setup.secret", "ai.allowed", "ai.custom.address", "people.allowed", "people.inDrime", "backup.consented",
                  "backup.enabled", "backup.location", "backup.deviceFolder", "backup.lastListing", "backup.pending", "hidden.listRead", "analysis.exported", "account.photo", "recentQueries"] {
            check(!S.goes(k, people: true), "stays: \(k)")
        }
        for k in ["pinned", "album.cover.x", "albumFolders.drime-1", "smartAlbums.drime-1", "backup.scope", "lib.columns"] { check(S.goes(k, people: false), "goes: \(k)") }
        check(S.goes("contactLinks", people: true) && !S.goes("contactLinks", people: false), "people only when asked to")
        check(S.keys.isDisjoint(with: S.people) && S.items.allSatisfy { S.goes($0, people: true) } && S.itemPrefixes.allSatisfy(S.prefixes.contains), "the lists agree")

        let json = try JSONEncoder().encode(["added": ["x": [a, "drime-12"]]])
        let all: [String: Any] = ["pinned": "favorites,a.\(b)", "liveModes": [a: "loop"], "backup.wifiOnly": false, "freeup.days": 30, "memoryPrefs": json,
                                  "backup.importCutoff": Date(timeIntervalSince1970: 5), "drime.account": Data([1])]
        let packed = S.pack(all, people: false)
        check(Set(packed.keys) == Set(all.keys).subtracting(["drime.account"]), "what is packed")
        check(S.unpack(packed["backup.wifiOnly"]!) as? Bool == false && S.unpack(packed["freeup.days"]!) as? Int == 30 && S.unpack(packed["backup.importCutoff"]!) as? Date == Date(timeIntervalSince1970: 5)
              && S.unpack(packed["memoryPrefs"]!) as? Data == json && (S.unpack(packed["liveModes"]!) as? [String: String]) == [a: "loop"], "values come back as they were")
        check(S.unpack(Data([1, 2, 3])) == nil, "a broken value is left out")

        let now = [a: "drime-7", "drime-12": b]
        check((S.translate([a: "loop", b: "off"], now) as? [String: String]) == ["drime-7": "loop", b: "off"], "keys of a dictionary")
        check((S.translate(json, now) as? Data).flatMap { try? JSONDecoder().decode([String: [String: [String]]].self, from: $0) } == ["added": ["x": ["drime-7", b]]], "inside of stored JSON")
        check(S.translate("p|\(a),q|drime-123", now) as? String == "p|drime-7,q|drime-123", "in text, only whole IDs")
        check(S.translate("person-\(a)", now) as? String == "person-\(a)" && S.translate(Data([0xff, 0]), now) as? Data == Data([0xff, 0]) && S.translate(3, now) as? Int == 3, "nothing else is touched")
        check(S.ids(of: ["m": [a, "drime-12"], b: 1] as [String: Any]) == [a, b, "drime-12"] && S.ids(of: json) == [a, "drime-12"], "which are named")

        let r = S.now([a, b, "drime-12", "drime-13", "gone"], files: [a: 7, b: 8, "drime-12": 12, "drime-13": 13], there: { $0 == b }, owner: { [7: "drime-7", 12: "drime-12", 13: a][$0] })
        check(r.same == [b, "drime-12"] && r.new == [a: "drime-7", "drime-13": a], "in Photos, only in Drime now, back in Photos, and gone")

        var f = MoveFile(device: device, account: 1, saved: 2, backup: true, settings: packed, extras: [a: .init(caption: "x")], files: [a: 7])
        check(try MoveFile.read(f.packed()) == f && f.name == MoveFile.name(device, people: false), "read as written")
        f.apple = true; f.people = [.init(id: "person-1", name: "Ada", created: Date(timeIntervalSince1970: 0))]
        f.faces = [a: [.init(x: 0.1, y: 0.2, w: 0.3, h: 0.4, p: "person-1", m: true)]]
        check(try MoveFile.read(f.packed()) == f && MoveFile.parse(f.name)?.people == true, "with people, and the name says so")
        let small = Data(#"{"version":2,"device":"d","account":1,"saved":0,"backup":false,"settings":{},"extras":{},"files":{},"later":1}"#.utf8)
        check(try MoveFile.read((small as NSData).compressed(using: .zlib) as Data).people == nil, "fields of later versions are no trouble")
        print("move: ok")
    }
}
