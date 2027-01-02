import Foundation

/// Names for files in Drime. Drime does not number a name that is taken: the new file takes the place of the old one, which is then
/// gone for good, not even in the trash. So whoever sends a file picks a name that is free.
/// (Used by the app and the share extension; checked by scripts/check-backup.swift.)
enum FileNames {
    /// A name no other content gets, for folders nobody can look through right before: several people or programs write there.
    /// "IMG_1.HEIC" → "IMG_1-0123abcd.HEIC". A name that has the mark already stays as it is.
    static func own(_ name: String, sha: String) -> String {
        let mark = "-" + sha.prefix(8).lowercased()
        let ext = (name as NSString).pathExtension
        var stem = (name as NSString).deletingPathExtension
        guard !stem.lowercased().hasSuffix(mark) else { return name }
        if stem.isEmpty { stem = "IMG" }
        // (`safeFilename` cuts from 200 characters or 240 bytes on, and the mark must survive that)
        while stem.utf8.count > 180 { stem.removeLast() }
        return stem + mark + (ext.isEmpty ? "" : ".\(ext)")
    }

    /// `name`, or "name (1)", "name (2)" … `free` gets names as they would be written.
    static func numbered(_ name: String, free: (String) -> Bool) -> String {
        if free(name) { return name }
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        let end = ext.isEmpty ? "" : ".\(ext)"
        return (1...999).lazy.map { "\(stem) (\($0))\(end)" }.first(where: free) ?? "\(stem)-\(UUID().uuidString.prefix(6))\(end)"
    }

    /// `name` itself, or as `numbered` writes it beside another file of that name
    static func isCopy(_ n: String, of name: String) -> Bool {
        if n == name { return true }
        let stem = (name as NSString).deletingPathExtension + " (", ext = (name as NSString).pathExtension, end = ")" + (ext.isEmpty ? "" : ".\(ext)")
        guard n.hasPrefix(stem), n.hasSuffix(end), n.count > stem.count + end.count else { return false }
        return n.dropFirst(stem.count).dropLast(end.count).allSatisfy(\.isNumber)
    }

    struct There: Equatable, Sendable {
        var id: Int64, name: String, sha: String?, video = false
        var stem: String { (name as NSString).deletingPathExtension.lowercased() }
    }

    /// A copy made by Drime keeps its name, so files of that name have to step aside first: which files get which new name. Files that
    /// share a stem move together: a picture and the motion of a Live Photo can be known by that alone.
    static func makingRoom(for wanted: Set<String>, among files: [There]) -> [(id: Int64, name: String)] {
        let wanted = Set(wanted.map { $0.lowercased() })
        let stems = Set(files.filter { wanted.contains($0.name.lowercased()) }.map(\.stem))
        var taken = Set(files.filter { !stems.contains($0.stem) }.map { $0.name.lowercased() }).union(wanted)
        var out: [(id: Int64, name: String)] = []
        for stem in stems.sorted() {
            let group = files.filter { $0.stem == stem }.sorted { ($0.video ? 1 : 0, $0.id) < ($1.video ? 1 : 0, $1.id) }
            guard let first = group.first else { continue }
            func named(_ mark: String) -> [(id: Int64, name: String)] {
                group.map { f in
                    let ext = (f.name as NSString).pathExtension
                    return (f.id, (f.name as NSString).deletingPathExtension + "-\(mark)" + (ext.isEmpty ? "" : ".\(ext)"))
                }
            }
            func free(_ n: [(id: Int64, name: String)]) -> Bool { n.allSatisfy { !taken.contains($0.name.lowercased()) } }
            let marked = first.sha.map { named(String($0.prefix(8)).lowercased()) }
            let moved = marked.flatMap { free($0) ? $0 : nil } ?? named("\(first.id)")
            taken.formUnion(moved.map { $0.name.lowercased() })
            out += moved
        }
        return out
    }

    /// Parts in which no name comes twice, each as long as possible: copies of two files of one name can't be asked for together.
    static func rounds<T>(_ list: [T], names: (T) -> [String]) -> [[T]] {
        var out: [(items: [T], names: Set<String>)] = []
        for x in list {
            let n = Set(names(x).map { $0.lowercased() })
            if let i = out.firstIndex(where: { $0.names.isDisjoint(with: n) }) { out[i].items.append(x); out[i].names.formUnion(n) } else { out.append(([x], n)) }
        }
        return out.map(\.items)
    }
}
