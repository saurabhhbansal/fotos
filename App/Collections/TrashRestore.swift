import Foundation

/// Files go back into the folder they were deleted from. If another file has the name there by now, one of the two gets another name first:
/// nobody knows if Drime would otherwise put the restored file in the other one's place, as it does with an upload.
extension DrimeAPI {
    func restoreWithFreeNames(_ items: [DrimeEntry]) async throws {
        for (parent, files) in Dictionary(grouping: items, by: \.parentId).sorted(by: { ($0.key ?? 0) < ($1.key ?? 0) }) {
            let there: [DrimeEntry]
            if let parent {
                // (the folder itself may be in the trash, or gone: where the files go then is up to Drime)
                do {
                    let folder = try await entry(parent, workspace: files[0].workspaceId ?? 0)
                    there = folder.isFolder && folder.deletedAt == nil ? try await children(of: folder) : []
                } catch let e where Self.closed(e) { there = [] }
            } else {
                // the listing of the top is the whole Drive: only the names are looked for
                var found: [DrimeEntry] = []
                for name in Set(files.map(\.name)) { found += try await children(of: nil, query: name, workspace: files[0].workspaceId ?? 0) }
                there = found
            }
            let going = Set(files.map(\.id))
            var here = Dictionary(there.filter { !going.contains($0.id) }.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
            for f in files.sorted(by: { $0.id < $1.id }) {
                if let other = here[f.name.lowercased()] {
                    func free(_ n: String) -> Bool { here[n.lowercased()] == nil }
                    let new = FileNames.numbered(f.name, free: free)
                    do {
                        try await rename(f.id, to: new)
                        here[new.lowercased()] = f
                    } catch DrimeError.http(let c, _) where c < 500 {
                        // not in the trash: then the one that took the name
                        try await rename(other.id, to: new)
                        here[new.lowercased()] = other
                        here[f.name.lowercased()] = f
                    }
                } else { here[f.name.lowercased()] = f }
                try await restoreFromTrash(f)
            }
        }
    }
}
