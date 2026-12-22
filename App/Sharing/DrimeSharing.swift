import Foundation

// Drime's sharing endpoints. Documented (docs.drime.cloud/api-reference, read 21 Dec 2026):
//   POST file-entries/{id}/share {emails, permissions}            → {status, users: [{id, email, display_name}]}
//   PUT  file-entries/{id}/change-permissions {userId, permissions} → {status, users}
//   POST file-entries/{id}/unshare {userId | "me"}                → {status, users}
//   POST file-entries/duplicate {entryIds, destinationId}         → {status, entries}
//   PUT  file-entries/{id} {name}                                 → {status, fileEntry}
//   GET  drive/file-entries?sharedOnly=true                       → entries shared with you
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

extension DrimeAPI {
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
