import Foundation

// Live check of the Koofr, pCloud and S3 connections against real test accounts (docs/cloud-checks.md). Prints only yes/no and counts
// (public logs): no names, addresses or tokens. Writes only inside a folder of this run and removes its files at the end.

var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print("CHECK \(name): \(ok ? "ok" : "FAILED")\(detail.isEmpty ? "" : " – \(detail)")")
    if !ok { failures += 1 }
}
/// Without the server's own words, which can name files
func short(_ e: Error) -> String { (e as? CloudError).map { "\($0)" } ?? String(describing: type(of: e)) }

let environment = ProcessInfo.processInfo.environment
func secret(_ name: String) -> String? { environment[name].flatMap { $0.isEmpty ? nil : $0 } }

let folder = "Fotos live check \(Int(Date().timeIntervalSince1970))"
let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
let hash: FileHasher = { try FileDigest.of($0) }

func source(_ bytes: Int) throws -> (URL, FileDigest) {
    let url = temp.appendingPathComponent(UUID().uuidString)
    var g = SystemRandomNumberGenerator()
    try Data((0..<bytes).map { _ in UInt8.random(in: 0...255, using: &g) }).write(to: url)
    return (url, try hash(url))
}

func run(_ who: String, _ store: any CloudStore) async {
    var step = "sign in and list an empty folder"
    do {
        check("\(who): \(step)", try await store.files().isEmpty)
        let path = "Camera uploads/iPhone 17 Pro/Trip & sea + “sun” é 📷.jpg"

        step = "upload, proven by the cloud"
        let (a, da) = try source(200_000)
        let first = try await CloudFiles.put(a, is: da, at: path, in: store, hash: hash)
        check("\(who): \(step)", first.path == path)
        let told = try await store.digest(of: first)
        check("\(who): it tells a checksum", told.sha256 != nil || told.sha1 != nil || told.md5 != nil,
              [told.sha256 != nil ? "sha256" : nil, told.sha1 != nil ? "sha1" : nil, told.md5 != nil ? "md5" : nil].compactMap { $0 }.joined(separator: " "))
        check("\(who): the checksum is the file's", told.same(as: da) == true)

        step = "a taken name is never replaced"
        let (b, db) = try source(1_000)
        var refused = false
        do { _ = try await store.create(b, at: path) } catch CloudError.nameTaken { refused = true }
        check("\(who): \(step)", refused)
        check("\(who): the first file is unchanged", try await CloudFiles.proves(first, is: da, in: store, hash: hash))
        check("\(who): nothing was left beside it", try await store.files().count == 1)
        let second = try await CloudFiles.put(b, is: db, at: path, in: store, hash: hash)
        check("\(who): it is stored beside", second.path != path)

        step = "download"
        let back = temp.appendingPathComponent(UUID().uuidString)
        try await store.download(first, to: back)
        check("\(who): \(step)", try hash(back) == da)

        step = "trash and restore"
        try await CloudFiles.trash(first, in: store, now: 500)
        let trashed = try await store.files().compactMap(CloudFiles.inOwnTrash)
        check("\(who): in Fotos' trash", trashed.count == 1 && trashed.first?.path == path)
        if let t = trashed.first { try await CloudFiles.restore(t, in: store) }
        check("\(who): restored", try await store.file(at: path) != nil)
        check("\(who): a missing file is nothing", try await store.file(at: "Camera uploads/none.jpg") == nil)

        step = "a large file"
        let (big, dbig) = try source(30_000_000)
        let large = try await CloudFiles.put(big, is: dbig, at: "Camera uploads/large.mov", in: store, hash: hash)
        check("\(who): \(step)", large.size == dbig.size)
    } catch {
        check("\(who): \(step)", false, short(error))
    }
    // remove what this run made
    do {
        for f in try await store.files() { try await store.purge(f) }
        check("\(who): cleaned up", try await store.files().isEmpty)
    } catch { check("\(who): cleaned up", false, short(error)) }
}

var ran = false
if let email = secret("TEST_KOOFR_EMAIL"), let password = secret("TEST_KOOFR_APP_PASSWORD") {
    await run("Koofr", KoofrStore(email: email, appPassword: password, folder: folder, http: URLSessionHTTP()))
    ran = true
} else { print("INFO Koofr: no test account yet") }
if let token = secret("TEST_TOKEN_PCLOUD"), let host = secret("TEST_PCLOUD_HOST") {
    await run("pCloud", PCloudStore(token: token, host: host, folder: folder, http: URLSessionHTTP()))
    ran = true
} else { print("INFO pCloud: no test account yet") }
if let key = secret("TEST_S3_KEY_ID"), let password = secret("TEST_S3_SECRET"), let bucket = secret("TEST_S3_BUCKET"),
   let endpoint = secret("TEST_S3_ENDPOINT").flatMap({ URL(string: $0.contains("://") ? $0 : "https://\($0)") }), let region = secret("TEST_S3_REGION") {
    await run("S3", S3Store(endpoint: endpoint, bucket: bucket, signer: S3Signer(keyID: key, secret: password, region: region), folder: folder, http: URLSessionHTTP()))
    ran = true
} else { print("INFO S3: no test bucket yet") }
try? FileManager.default.removeItem(at: temp)
print(failures == 0 ? (ran ? "ALL CHECKS PASSED" : "NOTHING CHECKED: add the test accounts (docs/cloud-checks.md)") : "\(failures) CHECK(S) FAILED")
exit(failures == 0 ? 0 : 1)
