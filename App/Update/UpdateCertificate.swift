#if !APPSTORE
import Foundation
import Security

/// The owner's signing certificate. It is read once; its password is not kept. What signs (the private key and the certificates) lies in the Keychain
/// of this device only: in no backup, no export, no log and not in Drime. A profile is kept only if the owner added a newer one than the app has.
struct UpdateCertificate: Codable {
    enum Problem: LocalizedError, Equatable {
        case password, unreadable, noKey
        var errorDescription: String? {
            switch self {
            case .password: "Wrong password. It came with your certificate."
            case .unreadable: "This file isn’t a certificate. Choose the one that ends in .p12."
            case .noKey: "This certificate can’t sign apps."
            }
        }
    }

    let key: Data
    let elliptic: Bool
    /// Its own first, then Apple's
    var chain: [Data]
    var profile: Data?

    var certificate: Certificate? { chain.first.flatMap(Certificate.init) }

    private static let item = "update.certificate"
    static func load() -> UpdateCertificate? {
        Keychain.get(item).flatMap { Data(base64Encoded: $0) }.flatMap { try? JSONDecoder().decode(UpdateCertificate.self, from: $0) }
    }
    func save() { Keychain.set((try? JSONEncoder().encode(self))?.base64EncodedString(), for: Self.item) }
    static func remove() { Keychain.set(nil, for: item) }

    /// `others`: certificates that are known already (out of the app's own signature)
    static func read(_ p12: Data, password: String, others: [Data]) async throws -> UpdateCertificate {
        var out: CFArray?
        let status = SecPKCS12Import(p12 as CFData, [kSecImportExportPassphrase as String: password] as CFDictionary, &out)
        if status == errSecAuthFailed || status == errSecPkcs12VerifyFailure { throw Problem.password }
        guard status == errSecSuccess, let first = (out as? [[String: Any]])?.first(where: { $0[kSecImportItemIdentity as String] != nil }),
              let any = first[kSecImportItemIdentity as String], CFGetTypeID(any as CFTypeRef) == SecIdentityGetTypeID() else { throw Problem.unreadable }
        let identity = any as! SecIdentity
        var key: SecKey?, leaf: SecCertificate?
        guard SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, SecIdentityCopyCertificate(identity, &leaf) == errSecSuccess, let key, let leaf,
              let about = SecKeyCopyAttributes(key) as? [String: Any], let secret = SecKeyCopyExternalRepresentation(key, nil) as Data? else { throw Problem.noKey }
        let rsa = about[kSecAttrKeyType as String] as? String == kSecAttrKeyTypeRSA as String
        let own = SecCertificateCopyData(leaf) as Data
        guard let c = Certificate(own) else { throw Problem.unreadable }
        let came = (first[kSecImportItemCertChain as String] as? [SecCertificate] ?? []).map { SecCertificateCopyData($0) as Data }
        var chain = c.chain(came + others)
        if chain == nil { chain = await fetched(leaf, c) }
        guard let chain else { throw AppRepack.Problem.chain }
        let made = UpdateCertificate(key: secret, elliptic: !rsa, chain: chain, profile: nil)
        _ = try made.signer().sign(Data("Fotos".utf8))       // it can do what it is for
        return made
    }

    /// iOS knows where Apple keeps the certificates above this one
    private static func fetched(_ leaf: SecCertificate, _ c: Certificate) async -> [Data]? {
        await Task.detached(priority: .userInitiated) {
            var trust: SecTrust?
            guard SecTrustCreateWithCertificates(leaf, SecPolicyCreateBasicX509(), &trust) == errSecSuccess, let trust else { return nil }
            SecTrustSetNetworkFetchAllowed(trust, true)
            _ = SecTrustEvaluateWithError(trust, nil)
            let all = (SecTrustCopyCertificateChain(trust) as? [SecCertificate] ?? []).map { SecCertificateCopyData($0) as Data }
            return c.chain(all)
        }.value
    }

    func signer() throws -> CodeSign.Signer {
        let about: [String: Any] = [kSecAttrKeyType as String: elliptic ? kSecAttrKeyTypeECSECPrimeRandom : kSecAttrKeyTypeRSA,
                                    kSecAttrKeyClass as String: kSecAttrKeyClassPrivate]
        guard let k = SecKeyCreateWithData(key as CFData, about as CFDictionary, nil) else { throw Problem.noKey }
        let how: SecKeyAlgorithm = elliptic ? .ecdsaSignatureMessageX962SHA256 : .rsaSignatureMessagePKCS1v15SHA256
        guard SecKeyIsAlgorithmSupported(k, .sign, how) else { throw Problem.noKey }
        nonisolated(unsafe) let safe = k
        return CodeSign.Signer(chain: chain, sign: { d in
            guard let s = SecKeyCreateSignature(safe, how, d as CFData, nil) else { throw Problem.noKey }
            return s as Data
        }, elliptic: elliptic, team: certificate?.unit)
    }
}
#endif
