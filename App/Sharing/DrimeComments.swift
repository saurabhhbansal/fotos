import Foundation

// Drime's own comments on files. Not in Drime's documentation; what Drime's web app uses, found out and tested on 31 Dec 2026 (LiveCheck):
//   GET  comments/getAll/{entry}                       → the comments, answers to one inside it
//   POST comments/add {id: entry, text}                → {status, comment}
//   POST comments/delete {id: comment}                 → {status}
//   GET  file-activities/{folder}?types=commented      → {activities: [{id, entry_id, …}]}, of the files in the folder too, newest first.
//        A comment that was deleted stays in this list.
// There is no like of a file. The permissions the app has (files) are enough.

extension DrimeAPI {
    func comments(of entry: Int64) async throws -> [TalkComment] {
        let r: DrimeComments = try await json("comments/getAll/\(entry)", retries: 1)
        return r.list.map { var c = $0; c.entry = entry; return c }
    }

    private struct Done: Decodable { let status: String? }

    /// Never sent twice on its own: Drime may tell the owner of the file.
    func addComment(_ text: String, to entry: Int64) async throws {
        let r: Done = try await json("comments/add", method: "POST", body: ["id": entry, "text": text], retries: 0)
        guard r.status == nil || r.status == "success" else { throw DrimeError.invalidResponse }
    }

    func deleteComment(_ id: Int64) async throws {
        let r: Done = try await json("comments/delete", method: "POST", body: ["id": id], retries: 0)
        guard r.status == nil || r.status == "success" else { throw DrimeError.invalidResponse }
    }

    /// Which files of a folder were commented on, newest first
    func commentActivity(in folder: Int64) async throws -> [(id: Int64, entry: Int64)] {
        struct Act: Decodable {
            let id: Int64?, entry: Int64?, type: String?
            enum K: String, CodingKey { case id, entry_id, type }
            init(from d: Decoder) throws {
                let c = try d.container(keyedBy: K.self)
                id = try? c.decode(Int64.self, forKey: .id); entry = try? c.decode(Int64.self, forKey: .entry_id); type = try? c.decode(String.self, forKey: .type)
            }
        }
        struct R: Decodable { let activities: [Act] }
        let r: R = try await json("file-activities/\(folder)", query: ["types": "commented"], retries: 1)
        return r.activities.compactMap { a in a.type == "commented" ? a.id.flatMap { i in a.entry.map { (id: i, entry: $0) } } : nil }
    }
}
