// People on a labelled public face set (docs/people-quality.md): runs the app's own FaceStore and PeopleClusterer on
// vectors made beforehand with the face model and prints how pure and how complete the people are.
// <vectors.f32>: the faces' vectors in the same order, <dim> little-endian Float32 each.
// Not part of the app or of CI. Usage: bench <faces.txt> <vectors.f32> <dim> [incremental]
import Foundation

let args = CommandLine.arguments
// one line per face: asset, true person ("-": stranger seen once), width share, pixels, strength
let rows = try String(contentsOfFile: args[1], encoding: .utf8).split(separator: "\n").map { $0.split(separator: "\t").map(String.init) }
let raw = try Data(contentsOf: URL(fileURLWithPath: args[2]))
let dim = Int(args[3])!
let numbers = raw.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
let store = FaceStore.shared
store.reset()

var truth: [String: String] = [:]
var byAsset: [(String, [DetectedFace], [String])] = []
for (i, r) in rows.enumerated() {
    let v = Array(numbers[(i * dim)..<((i + 1) * dim)])
    let slot = Float(byAsset.last?.0 == r[0] ? byAsset.last!.1.count : 0)
    var f = DetectedFace(x: 0.05 + slot * 0.3, y: 0.3, w: Float(r[2])!, h: Float(r[2])!, quality: 0.9, embedding: v)
    tag(&f, dim: dim, pixels: Float(r[3])!, strength: Float(r[4])!)
    if byAsset.last?.0 == r[0] { byAsset[byAsset.count - 1].1.append(f); byAsset[byAsset.count - 1].2.append(r[1]) }
    else { byAsset.append((r[0], [f], [r[1]])) }
}
let batches = args.count > 4 ? 6 : 1     // the library arrives in batches, like night after night
let t0 = Date()
var seconds = 0.0
for b in 0..<batches {
    for (i, a) in byAsset.enumerated() where i % batches == b {
        store.put(asset: a.0, a.1)
        for (k, t) in a.2.enumerated() { truth["\(a.0)#\(k)"] = t }
    }
    let t = Date()
    group(store, dim: dim)
    seconds += Date().timeIntervalSince(t)
}

let faces = store.allFaces()
let shown = Set(store.shown(withHidden: true).map(\.id))
func pairs(_ n: Int) -> Double { Double(n * (n - 1) / 2) }
var perTruth: [String: Int] = [:], perPerson: [String: Int] = [:], both: [String: Int] = [:], mix: [String: [String: Int]] = [:]
for f in faces {
    let t = truth[f.id]!
    if t != "-" { perTruth[t, default: 0] += 1 }
    guard let p = f.person, shown.contains(p) else { continue }
    perPerson[p, default: 0] += 1
    if t != "-" { both["\(p)|\(t)", default: 0] += 1 }
    mix[p, default: [:]][t, default: 0] += 1
}
let tp = both.values.reduce(0) { $0 + pairs($1) }
let precision = tp / max(1, perPerson.values.reduce(0) { $0 + pairs($1) })
let recall = tp / max(1, perTruth.values.reduce(0) { $0 + pairs($1) })
let known = perTruth.filter { $0.value >= 3 }
// how much of each true person the best matching person holds
var best: [String: Int] = [:]
for (k, n) in both { let t = String(k.split(separator: "|")[1]); best[t] = max(best[t] ?? 0, n) }
let album = known.map { Double(best[$0.key] ?? 0) / Double($0.value) }.reduce(0, +) / Double(max(1, known.count))
let wrong = mix.values.map { m in m.values.reduce(0, +) - (m.filter { $0.key != "-" }.values.max() ?? 0) }.reduce(0, +)
let mixed = mix.values.filter { m in Double(m.filter { $0.key != "-" }.values.max() ?? 0) < 0.9 * Double(m.values.reduce(0, +)) }.count
print(String(format: "pair precision %.4f  pair recall %.4f  people %d for %d (mixed %d)  best album holds %.1f%%  wrong faces %d of %d  %.1fs",
             precision, recall, shown.count, known.count, mixed, album * 100, wrong, perPerson.values.reduce(0, +), seconds))
