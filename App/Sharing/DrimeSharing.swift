import Foundation

// Drime's sharing endpoints. Documented (docs.drime.cloud/api-reference, read 21 Dec 2026):
//   POST file-entries/{id}/share {emails, permissions}            → {status, users: [{id, email, display_name}]}
//   PUT  file-entries/{id}/change-permissions {userId, permissions} → {status, users}
//   POST file-entries/{id}/unshare {userId | "me"}                → {status, users}
//   POST file-entries/duplicate {entryIds, destinationId}         → {status, entries}
//   PUT  file-entries/{id} {name}                                 → {status, fileEntry}
//   GET  drive/file-entries?sharedOnly=true                       → entries shared with you
//   GET / POST / PUT / DELETE file-entries/{id}/shareable-link    → {status, link: {hash, allow_download, expires_at}};
//        POST takes snake_case, PUT camelCase and replaces everything (live check, 22 Dec 2026); page: https://dri.me/<hash>
// Not documented, so every use is optional: `users` and `permissions` on a listed entry, who of `users` owns it, and
// whether a member may duplicate into somebody else's folder.

/// Somebody with access to a shared folder.
struct DrimeUser: Decodable, Sendable, Hashable {
    let id: Int64?
    let email: String
    let name: String?
    let owns: Bool?
    let permissions: [String: Bool]?

    enum CodingKeys: String, CodingKey {
        case id, email, name, display_name, owns_entry, entry_permissions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let i = try? c.decode(Int64.self, forKey: .id) { id = i }
        else { id = (try? c.decode(String.self, forKey: .id)).flatMap(Int64.init) }
        email = (try? c.decode(String.self, forKey: .email)) ?? ""
        name = (try? c.decode(String.self, forKey: .display_name)) ?? (try? c.decode(String.self, forKey: .name))
        owns = try? c.decode(Bool.self, forKey: .owns_entry)
        permissions = try? c.decode([String: Bool].self, forKey: .entry_permissions)
    }

    /// nil = Drime did not say
    var canEdit: Bool? {
        guard let permissions else { return nil }
        return permissions["edit"] ?? permissions["files.update"] ?? permissions["files.create"]
    }
}

/// A folder with what Drime says about its sharing, if anything.
struct DrimeSharedFolder: Decodable, Sendable {
    let entry: DrimeEntry
    let users: [DrimeUser]?
    let permissions: [String: Bool]?

    enum CodingKeys: String, CodingKey { case users, permissions }

    init(from decoder: Decoder) throws {
        entry = try DrimeEntry(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        users = try? c.decode([DrimeUser].self, forKey: .users)
        permissions = try? c.decode([String: Bool].self, forKey: .permissions)
    }

    /// May the token's account add files? nil = Drime did not say (then Drime decides when it is tried).
    var canAdd: Bool? { permissions.flatMap { $0["files.create"] ?? $0["files.update"] ?? $0["edit"] } }
}

/// A public link to a file or folder: whoever has the address can open it in a browser.
struct DrimeLink: Codable, Hashable, Sendable {
    var hash: String
    var download: Bool?
    var expires: Date?
    var locked: Bool?

    var url: URL? { hash.isEmpty || hash.contains("/") ? nil : URL(string: "https://dri.me/\(hash)") }

    fileprivate struct Reply: Decodable {
        struct Link: Decodable {
            let hash: String?; let allow_download: Bool?; let expires_at: String?; let password: String?
        }
        let link: Link?
        var value: DrimeLink? {
            guard let l = link, let h = l.hash, !h.isEmpty else { return nil }
            let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return DrimeLink(hash: h, download: l.allow_download,
                             expires: l.expires_at.flatMap { f.date(from: $0) ?? ISO8601DateFormatter().date(from: $0) },
                             locked: l.password.map { !$0.isEmpty })
        }
    }
}

extension DrimeAPI {
    /// The entry's public link; nil: it has none.
    func link(of entry: Int64) async throws -> DrimeLink? {
        do { let r: DrimeLink.Reply = try await json("file-entries/\(entry)/shareable-link"); return r.value } catch DrimeError.http(404, _) { return nil }
    }

    /// Makes the public link of an entry, or changes the one it has (its address stays). `password` nil: none.
    func setLink(of entry: Int64, exists: Bool, password: String?, expires: Date?, download: Bool) async throws -> DrimeLink {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let until: Any = expires.map { f.string(from: $0) as Any } ?? NSNull(), word: Any = password.map { $0 as Any } ?? NSNull()
        let body: [String: Any] = exists ? ["password": word, "expiresAt": until, "allowDownload": download, "allowEdit": false]
                                         : ["password": word, "expires_at": until, "allow_download": download, "allow_edit": false]
        let r: DrimeLink.Reply = try await json("file-entries/\(entry)/shareable-link", method: exists ? "PUT" : "POST", body: body, retries: 0)
        guard var l = r.value else { throw DrimeError.invalidResponse }
        l.download = download; l.expires = expires; l.locked = password != nil
        return l
    }

    func removeLink(of entry: Int64) async throws {
        do { let _: AnyDecodable = try await json("file-entries/\(entry)/shareable-link", method: "DELETE") } catch DrimeError.http(404, _) {}
    }

    private struct Users: Decodable { let status: String?; let users: [DrimeUser]? }

    private static func rights(_ canEdit: Bool) -> [String] {
        canEdit ? ["view", "edit", "download"] : ["view", "download"]
    }

    /// Changes who has access. Never repeated on its own after an unclear failure (`retries: 0`): Drime sends mail.
    private func access(_ folder: Int64, _ action: String, method: String, _ body: [String: Any]) async throws -> [DrimeUser] {
        let r: Users = try await json("file-entries/\(folder)/\(action)", method: method, body: body, retries: 0)
        guard r.status == nil || r.status == "success", let users = r.users else { throw DrimeError.invalidResponse }
        return users
    }

    /// Shares a folder with one person. Drime tells them itself. Only call this after the user confirmed the address.
    func share(_ folder: Int64, email: String, canEdit: Bool) async throws -> [DrimeUser] {
        try await access(folder, "share", method: "POST", ["emails": [email], "permissions": Self.rights(canEdit)])
    }

    func changePermission(_ folder: Int64, user: Int64, canEdit: Bool) async throws -> [DrimeUser] {
        try await access(folder, "change-permissions", method: "PUT", ["userId": user, "permissions": Self.rights(canEdit)])
    }

    func unshare(_ folder: Int64, user: Int64) async throws -> [DrimeUser] {
        try await access(folder, "unshare", method: "POST", ["userId": user])
    }

    /// Gives up the own access to somebody else's folder. The reply's list may be missing here.
    func leaveShare(_ folder: Int64) async throws {
        let r: Users = try await json("file-entries/\(folder)/unshare", method: "POST", body: ["userId": "me"], retries: 0)
        guard r.status == "success" else { throw DrimeError.invalidResponse }
    }

    /// Folders other people share with this account.
    func foldersSharedWithMe() async throws -> [DrimeSharedFolder] {
        struct Page: Decodable {
            let data: [DrimeSharedFolder]; let last: Int?
            enum CodingKeys: String, CodingKey { case data; case last = "last_page" }
        }
        var out: [Int64: DrimeSharedFolder] = [:]
        var page = 1
        while page <= 10 {
            try Task.checkCancellation()
            let p: Page = try await json("drive/file-entries", query: [
                "workspaceId": "0", "sharedOnly": "true", "type": "folder", "perPage": "200", "page": String(page)])
            for f in p.data where f.entry.isFolder { out[f.entry.id] = f }
            if page >= (p.last ?? 1) || p.data.isEmpty { break }
            page += 1
        }
        return out.values.sorted { $0.entry.id < $1.entry.id }
    }

    /// One folder with its people, as far as Drime tells.
    func sharedFolder(_ id: Int64) async throws -> DrimeSharedFolder {
        struct R: Decodable { let fileEntry: DrimeSharedFolder }
        let r: R = try await json("file-entries/\(id)/model")
        return r.fileEntry
    }

    /// Server-side copies in another folder; the originals stay where they are. Not repeated after an unclear failure.
    func duplicate(_ ids: [Int64], into folder: Int64) async throws -> [DrimeEntry] {
        struct R: Decodable { let status: String?; let entries: [DrimeEntry] }
        var waits = [2.0, 8, 20]
        while true {
            do {
                let r: R = try await json("file-entries/duplicate", query: ["workspaceId": "0"], method: "POST",
                                          body: ["entryIds": ids, "destinationId": folder], retries: 0)
                guard r.status == nil || r.status == "success" else { throw DrimeError.invalidResponse }
                return r.entries
            } catch DrimeError.http(429, let m) {   // refused before anything was copied: safe to ask again
                guard !waits.isEmpty else { throw DrimeError.http(429, m) }
                try await Task.sleep(for: .seconds(waits.removeFirst()))
            }
        }
    }

    func rename(_ id: Int64, to name: String) async throws {
        struct R: Decodable { let status: String? }
        let r: R = try await json("file-entries/\(id)", method: "PUT", body: ["name": name])
        guard r.status == nil || r.status == "success" else { throw DrimeError.invalidResponse }
    }
}

// MARK: The app's own folder

extension DrimeAPI {
    /// nil: there is none and it is not to be made. Shared albums, synced albums and the assistants are of the account: they use the one in the
    /// personal workspace. The analysis is of the library (`home`).
    func appFolder(create: Bool = true, workspace: Int64 = 0) async throws -> DrimeEntry? {
        let old = try await children(of: nil, type: "folder", query: AppFolder.before, workspace: workspace).filter { $0.isFolder && $0.name == AppFolder.before }
        let l = try await children(of: nil, type: "folder", query: AppFolder.name, workspace: workspace).filter { $0.isFolder && [AppFolder.name, AppFolder.spare].contains($0.name) }
        let others: Set<Int64> = (old.isEmpty && l.isEmpty) ? [] : Set(try await foldersSharedWithMe().map(\.entry.id))
        if let f = old.first(where: { !others.contains($0.id) }) { return f }
        var found: [AppFolder.Found] = []
        for f in l {
            let foreign = others.contains(f.id)
            found.append(.init(id: f.id, name: f.name, content: foreign ? [] : try await children(of: f).map(\.name), foreign: foreign))
        }
        switch AppFolder.choose(found) {
        case .use(let id): return l.first { $0.id == id }
        case .make(let n): return create ? try await createFolder(n, in: nil, workspace: workspace) : nil
        }
    }

    func ownAppFolder() async throws -> DrimeEntry {
        guard let f = try await appFolder() else { throw DrimeError.invalidResponse }
        return f
    }
}
