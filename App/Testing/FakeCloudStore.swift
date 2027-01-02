#if DEBUG && targetEnvironment(simulator)
import Foundation

/// A cloud for tests, in memory: what `Clouds` copies to in the place of Koofr or pCloud. Like them it never replaces a file.
actor FakeCloudStore: CloudStore {
    nonisolated let hasTrash = false
    private var kept: [String: (id: String, data: Data)] = [:]   // by path
    private var next = 0

    var paths: [String] { kept.keys.sorted() }

    private func listed(_ path: String) -> CloudFile? { kept[path].map { CloudFile(id: $0.id, path: path, size: Int64($0.data.count)) } }
    private func data(_ file: CloudFile) throws -> Data {
        guard let k = kept[file.path], k.id == file.id else { throw CloudError.notFound }
        return k.data
    }

    func files() async throws -> [CloudFile] { paths.compactMap(listed) }
    func file(at path: String) async throws -> CloudFile? { listed(path) }
    func create(_ source: URL, at path: String) async throws -> CloudFile {
        guard kept[path] == nil else { throw CloudError.nameTaken }
        next += 1
        kept[path] = ("\(next)", try Data(contentsOf: source))
        return listed(path)!
    }
    func digest(of file: CloudFile) async throws -> FileDigest {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fake-cloud-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try data(file).write(to: tmp)
        return try FileDigest.of(tmp)
    }
    func download(_ file: CloudFile, to url: URL) async throws { try data(file).write(to: url) }
    func move(_ file: CloudFile, to path: String) async throws -> CloudFile {
        let d = try data(file)
        guard kept[path] == nil else { throw CloudError.nameTaken }
        kept[file.path] = nil
        kept[path] = (file.id, d)
        return listed(path)!
    }
    func purge(_ file: CloudFile) async throws { _ = try data(file); kept[file.path] = nil }
    func trashed() async throws -> [CloudTrashed] { [] }
    func trash(_ file: CloudFile) async throws { throw CloudError.failed(0) }
    func restore(_ file: CloudFile) async throws { throw CloudError.failed(0) }
}
#endif
