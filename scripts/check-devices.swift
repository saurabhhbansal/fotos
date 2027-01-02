import Foundation

// swiftc -parse-as-library Shared/FileNames.swift App/Drime/BackupLocation.swift App/Drime/DeviceList.swift App/Drime/Reliance.swift scripts/check-devices.swift -o /tmp/check-devices && /tmp/check-devices

nonisolated(unsafe) var failed = 0
func expect(_ ok: Bool, _ what: String) { if !ok { failed += 1; print("FAILED: \(what)") } }

@main struct Check {
    static func device(_ id: String, folder: Int64? = nil, path: String? = nil, at: Double = 100, changed: Double = 100) -> DeviceEntry {
        var e = DeviceEntry(id: id, platform: "ios", name: id, model: "m", now: changed)
        if let folder { e.take(folder: folder, path: path ?? "Camera uploads/\(folder)", workspace: nil, now: at) }
        else if let path { e.folderPath = path; e.claimedAt = at }
        return e
    }
    static func reliance() {
        // what the devices need in Drime
        var l = RelianceList(device: "b"); l.freed = [3, 1]; l.uses = [7]; l.unused = ["c": 150]; l.at = 200
        let back = RelianceList.read((try? l.data()) ?? Data())
        expect(back?.same(as: l) == true && back?.device == "b" && back?.at == 200, "written and read")
        func relied(_ s: String) -> RelianceList? { RelianceList.read(Data(s.utf8)) }
        let newer = relied(#"{"version":2,"deviceId":"b","at":1,"freed":[1],"uses":[],"colour":"red"}"#)
        expect(newer.flatMap { try? $0.data() }.flatMap { String(data: $0, encoding: .utf8) }?.contains(#""colour":"red""#) == true, "fields of newer versions stay")
        expect(relied(#"{"deviceId":"b","at":1,"freed":[1,"x"],"uses":[]}"#) == nil, "an entry it can't read: no list to rely on")
        expect(relied(#"{"deviceId":"b","at":1,"freed":[1,1],"uses":[]}"#)?.freed == [1], "listed twice")
        expect(relied(#"{"deviceId":"b","at":1,"freed":[1]}"#) == nil && relied("[]") == nil && relied("") == nil, "not such a file")
        expect(RelianceList.matches(RelianceList.name("B-1")) && RelianceList.matches("Fotos-Relied-x.JSON") && !RelianceList.matches("fotos-devices.json"), "its name")

        // deleted in the phone's own gallery
        let all = list(device("a"), device("b"), device("c"))
        func names(_ e: [DeviceEntry]) -> Set<String> { Set(e.map(\.id)) }
        expect(names(GalleryRules.others(all, lists: [], me: "a")) == ["b", "c"], "the others")
        expect(names(GalleryRules.others(all, lists: [l], me: "a")) == ["b"], "one that is no longer used has no say")
        var later = l; later.unused = ["c": 50]
        expect(names(GalleryRules.others(all, lists: [later], me: "a")) == ["b", "c"], "used again since")
        var b2 = device("d"); b2.replaces = ["b"]
        expect(names(GalleryRules.others(list(device("a"), device("b"), b2), lists: [], me: "a")) == ["d"], "another one took its place")
        let others = GalleryRules.others(all, lists: [l], me: "a")
        expect(GalleryRules.allKnown(others, lists: [l]) && !GalleryRules.allKnown(others, lists: []) && GalleryRules.allKnown([], lists: []), "has everybody said it")
        let heard = GalleryRules.heard(all, lists: [l], me: "a")
        func verdict(_ f: Set<Int64>, small: Bool = false, twin: Bool = false, now: Double = 300) -> GalleryRules.Verdict {
            GalleryRules.verdict(f, smallCopy: small, twin: twin, heard: heard, now: now)
        }
        expect(verdict([5]) == .trash && verdict([5], small: true) == .trash, "nobody needs it")
        expect(verdict([5, 3]) == .freedElsewhere && verdict([3], small: true) == .wait, "freed on the other one")
        expect(verdict([7]) == .wait && verdict([5], twin: true) == .wait, "needed there, or perhaps the same photo here")
        let month: Double = 31 * 86_400
        expect(verdict([7], now: 200 + month) == .trash && verdict([3], now: 200 + month) == .freedElsewhere, "an old list: only what was freed counts")
        var gone = l; gone.unused = ["b": 500]
        expect(GalleryRules.heard(all, lists: [gone], me: "a").isEmpty && GalleryRules.heard(list(device("a"), b2), lists: [l], me: "a").isEmpty
               && GalleryRules.heard(all, lists: [l], me: "b").isEmpty, "the list of a device nobody uses, of one that was replaced, and one's own")
        expect(GalleryRules.heard(list(device("a")), lists: [l], me: "a") == [l], "a device that is missing in the list of devices still counts")
        expect(GalleryRules.verdict([8], smallCopy: false, twin: false, heard: [], own: [8], now: 300) == .freedElsewhere
               && GalleryRules.verdict([8], smallCopy: true, twin: false, heard: [], own: [8], now: 300) == .trash, "freed by the other app on this iPhone")
        expect(GalleryRules.carried([1, 2, 3], known: [2]) == [1, 3], "what an earlier installation freed stays said")
        expect(GalleryRules.uses([1], before: [1, 2], seesAll: true) == [1] && GalleryRules.uses([1, 3], before: [1, 2], seesAll: false) == [1, 2, 3],
               "nothing is taken out while not all photos can be seen")
        expect(!GalleryRules.asks(9, of: 9) && GalleryRules.asks(10, of: 39) && !GalleryRules.asks(10, of: 40) && !GalleryRules.asks(100, of: 9999) && GalleryRules.asks(101, of: 99999), "how many are many")
    }
    static func list(_ l: DeviceEntry...) -> DeviceList { var d = DeviceList(); l.forEach { d.add($0) }; return d }

    static func main() throws {
        // the file: what a newer version (or Android) wrote stays
        let text = """
        {"version": 1, "later": {"a": [1, 2.5, null, true]}, "devices": [
          {"deviceId": "b", "platform": "android", "displayName": "Pixel", "folderId": 7, "folderPath": "Camera uploads/Pixel", "claimedAt": 5, "changedAt": 6.5, "new": "x"},
          {"platform": "ios"}, 3]}
        """
        guard var l = DeviceList.read(Data(text.utf8)) else { print("FAILED: read"); exit(1) }
        expect(l.devices.count == 1 && l["b"]?.folderID == 7 && l["b"]?.claimedAt == 5 && l["b"]?.changedAt == 6.5, "read")
        l.add(device("a"))
        let again = String(data: try l.data(), encoding: .utf8)!
        expect(again.contains("\"later\"") && again.contains("\"new\"") && again.contains("2.5"), "unknown fields stay")
        let once = DeviceList.read(try l.data())
        let twice = try once.flatMap { DeviceList.read(try $0.data()) }
        expect(once != nil && twice == once && once?["a"]?.changedAt == 100, "the same after writing")
        let raw = (try JSONSerialization.jsonObject(with: l.data()) as! [String: Any])["devices"] as! [Any]
        expect(raw.count == 4, "entries nobody understands stay")
        for bad in ["", "[]", "{}", "{\"devices\": 1}", "x"] { expect(DeviceList.read(Data(bad.utf8)) == nil, "no list: \(bad)") }
        expect(DeviceList.matches("fotos-devices.json") && DeviceList.matches("fotos-devices (1).json") && !DeviceList.matches("fotos-devices-old.json"), "names")

        // copies: per device the later entry
        var one = list(device("a", changed: 10), device("b", folder: 1, changed: 30)), two = list(device("a", folder: 2, changed: 20), device("b", changed: 20))
        one.add(two); two.add(list(device("a", changed: 10), device("b", folder: 1, changed: 30)))
        expect(one["a"]?.folderID == 2 && one["b"]?.folderID == 1 && one == two, "copies combined, in any order")

        // whose folder
        var d = list(device("a", folder: 1, at: 20), device("b", folder: 1, at: 10))
        expect(d.owner(of: d["a"]!)?.id == "b" && d.owner(folder: 1)?.id == "b", "who came first")
        d = list(device("b", folder: 1, at: 10), device("a", folder: 1, at: 10))
        expect(d.owner(of: d["b"]!)?.id == "a", "at the same time: the smaller ID")
        var n = device("c", folder: 1, at: 50); n.replaces = ["a", "b"]
        d.add(n)
        expect(d.owner(folder: 1)?.id == "c", "took their place")
        var back = device("a", folder: 1, at: 60, changed: 200); back.replaces = ["c"]
        d.add(back)
        expect(d.owner(folder: 1)?.id == "a" || d.owner(folder: 1)?.id == "b", "not c any more")
        var x = device("x", folder: 9, at: 1), y = device("y", folder: 9, at: 2)
        x.replaces = ["y"]; y.replaces = ["x"]
        expect(list(x, y).owner(folder: 9)?.id == "y", "both say so: the later one")
        d = list(device("a", folder: 3, path: "Camera uploads/iPhone"), device("b", path: "camera uploads/IPHONE", at: 200))
        expect(d.owner(of: d["b"]!)?.id == "a", "by path where an ID is missing")
        d = list(device("a", folder: 3, path: "Camera uploads/iPhone"), device("b", folder: 4, path: "Camera uploads/iPhone"))
        expect(d.owner(of: d["b"]!)?.id == "b", "two IDs are two folders")
        expect(d.owner(folder: 99) == nil && d.owner(of: device("q")) == nil, "nobody's")
        var other = device("b", folder: 3); other.workspace = 5; other.folderID = nil; other.folderPath = "P"
        var same = device("a"); same.folderPath = "P"
        expect(list(other, same).owner(of: same)?.id == "a", "the same path in another workspace is another folder")

        // leaving and taking
        var e = device("a", folder: 1, at: 5)
        e.take(folder: 1, path: "New name", workspace: nil, now: 50)
        expect(e.claimedAt == 5 && e.folderPath == "New name", "renamed: still the same claim")
        e.take(folder: 2, path: "Other", workspace: nil, now: 50)
        expect(e.claimedAt == 50 && e.earlierFolders == [1], "another folder")
        e.take(folder: 1, path: "New name", workspace: nil, now: 60)
        expect(e.earlierFolders == [2], "and back")
        e.leaveFolder()
        expect(!e.hasFolder && e.earlierFolders == [2, 1] && e.claimedAt == 0, "left")

        // only ever one device's
        expect(list(device("a", folder: 1), device("b", folder: 2)).alone("a"), "alone")
        var was = device("b", folder: 2); was.earlierFolders = [1]
        expect(!list(device("a", folder: 1), was).alone("a"), "another one was here")
        expect(!list(device("a"), was).alone("a"), "no folder")

        // names
        expect(DeviceList.free("iPhone", taken: ["iPad"]) == "iPhone", "free")
        expect(DeviceList.free("iPhone", taken: ["iphone", "iPhone (2)"]) == "iPhone (3)", "taken")

        // the update: the iPad that had taken over the iPhone's folder lets go of it
        expect(!DeviceList.keeps("iPhone 17 Pro", kind: "iPad", enabled: true, sent: true), "iPad in the iPhone's folder")
        expect(DeviceList.keeps("iPhone 17 Pro", kind: "iPhone", enabled: true, sent: false), "the iPhone itself")
        expect(!DeviceList.keeps("iPhone 17 Pro", kind: "iPhone", enabled: false, sent: false), "never used")
        expect(DeviceList.keeps("Anna", kind: "iPad", enabled: false, sent: true) && !DeviceList.keeps("", kind: "iPad", enabled: true, sent: true), "any other name")
        expect(DeviceList.keeps("iPad next to the iPhone", kind: "iPad", enabled: true, sent: false), "both words")

        // what a device is called: like its folder, until the owner names it
        func name(_ given: String?, _ path: String) -> String { DeviceList.name(given: given, path: path, fallback: "iPhone") }
        expect(name(nil, "Camera uploads/iPhone 17 Pro") == "iPhone 17 Pro", "called like its folder")
        expect(name("Anna", "Camera uploads/iPhone 17 Pro") == "Anna", "the owner's word counts")
        expect(name(nil, "Camera uploads/") == "iPhone" && name(nil, "Family Photos/2025") == "iPhone", "no folder of its own")
        expect(name(nil, "Camera uploads/iPhone/Trips") == "iPhone", "a folder deeper down is not the device's name")

        // which device a file is of
        let f = DeviceFolders([.init(device: "a", folder: "iPhone", mine: true), .init(device: "b", folder: "iPhone/iPad", mine: false), .init(device: "c", folder: "iPad", mine: false), .init(device: "d", folder: "", mine: false)])
        expect(f.foreign("iPhone/2026/01") == nil && f.foreign("iPhone/iPad/x") == "b" && f.foreign("iPad") == "c", "folders")
        expect(f.foreign("iPad 2") == nil && f.place("") == nil && f.place("iPhone 2/x") == nil, "nobody's folder")

        reliance()

        print(failed == 0 ? "devices: all checks passed" : "devices: \(failed) FAILED")
        exit(failed == 0 ? 0 : 1)
    }
}
