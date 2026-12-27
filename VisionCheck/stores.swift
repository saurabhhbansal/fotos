// What the analysis stores (`FaceStore`, `VisionStore`) write while several parts of the app write at once: nothing is lost,
// SQLite refuses nothing, and the files say the same as the memory. No Vision, no model, runs anywhere.
import Foundation
import SQLite3

func storeChecks() {
    let faces = FaceStore.shared, vision = VisionStore.shared
    faces.reset(); vision.reset()
    final class Problems: @unchecked Sendable {
        private let lock = NSLock(); private var list: [String] = []
        func add(_ s: String) { lock.withLock { list.append(s) } }
        var all: [String] { lock.withLock { list } }
    }
    let problems = Problems()
    StoreDisk.onProblem = { problems.add($0) }
    defer { StoreDisk.onProblem = nil; faces.reset(); vision.reset() }

    func face(_ x: Float) -> DetectedFace { DetectedFace(x: x, y: 0.3, w: 0.2, h: 0.2, quality: 0.9) }
    let seen = FaceStore.Seen(token: "t", edge: 1000), counter = faces.createPerson("Counter")
    let rounds = 8, each = 40
    // the analysis, the copy from Drime, the person using the app and an assistant
    DispatchQueue.concurrentPerform(iterations: rounds) { n in
        for i in 0..<each {
            let a = "s\(n)-\(i)"
            switch n % 4 {
            case 0: faces.put([(a, seen, [face(0.1), face(0.6)])])
            case 1: _ = faces.adopt(asset: a, [FaceRecord(id: a + "#0", asset: a, face: face(0.1))])
            case 2:
                faces.put(asset: a, [face(0.1)])
                faces.update(faces.faces(of: a).map { var f = $0; f.person = counter.id; return f })
            default:
                faces.put([(a, seen, [face(0.1)])]); faces.forget([a], faces: true)
                let p = faces.createPerson(a); faces.removePeople([p.id])
            }
            faces.updatePerson(counter.id) { $0.notPeople = ($0.notPeople ?? []) + [a] }
        }
    }
    check("stores: faces written at once are all there", faces.faceCount == 2 * each * (2 + 1 + 1), "\(faces.faceCount)")
    check("stores: no change undoes another one", faces.person(counter.id)?.notPeople?.count == rounds * each, "\(faces.person(counter.id)?.notPeople?.count ?? 0)")
    let file = FaceStore.usesApple ? "faces-apple.sqlite" : "faces.sqlite"
    let onDisk = storedRows(file, "SELECT id, value FROM face").compactMapValues { try? JSONDecoder().decode(FaceRecord.self, from: $0) }
    check("stores: the file has the same faces", onDisk == Dictionary(uniqueKeysWithValues: faces.allFaces().map { ($0.id, $0) }), "\(onDisk.count)")
    let people = storedRows(file, "SELECT id, value FROM person").compactMapValues { try? JSONDecoder().decode(PersonRecord.self, from: $0) }
    check("stores: and the same people", Set(people.keys) == [counter.id] && people[counter.id]?.notPeople == faces.person(counter.id)?.notPeople)

    // an older analysis from Drime comes in while this iPhone makes newer ones
    var old = ContentAnalysis(), new = ContentAnalysis()
    old.version = 1; new.version = 2
    let ids = (0..<400).map { "v\($0)" }, older = old, newer = new
    DispatchQueue.concurrentPerform(iterations: 4) { n in
        if n == 0 { for id in ids { vision.put(id, sha: nil, newer) } }
        else { for k in 0..<20 { _ = vision.merge(ids[(k * 20)..<(k * 20 + 20)].map { (id: $0, sha: "sha-" + $0, analysis: older) }) } }
    }
    check("stores: an older analysis never replaces a newer one", ids.allSatisfy { vision.analysis($0)?.version == 2 })
    let kept = storedRows("analysis.sqlite", "SELECT asset_id, value FROM analysis").compactMapValues { try? JSONDecoder().decode(ContentAnalysis.self, from: $0) }
    check("stores: nor in the file", kept.count == ids.count && kept.values.allSatisfy { $0.version == 2 }, "\(kept.count)")
    check("stores: SQLite refused nothing", problems.all.isEmpty, "\(problems.all.count) \(problems.all.first ?? "")")
}

private func storedRows(_ file: String, _ sql: String) -> [String: Data] {
    let path = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Drime/\(file)").path
    var db: OpaquePointer?, st: OpaquePointer?, out: [String: Data] = [:]
    defer { sqlite3_finalize(st); sqlite3_close(db) }
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [:] }
    while sqlite3_step(st) == SQLITE_ROW {
        guard let k = sqlite3_column_text(st, 0), let v = sqlite3_column_blob(st, 1) else { continue }
        out[String(cString: k)] = Data(bytes: v, count: Int(sqlite3_column_bytes(st, 1)))
    }
    return out
}
