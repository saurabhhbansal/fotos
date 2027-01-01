import Foundation
import Security

/// Minimaler Keychain-Speicher für Server-Token (nie in UserDefaults).
enum Keychain {
    private static let service = "org.homeroll.app.trial"

    private static let lock = NSLock()

    static func set(_ value: String?, for key: String) {
        lock.withLock { setLocked(value, for: key) }
    }

    private static func setLocked(_ value: String?, for key: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: key]
        guard let value, let data = value.data(using: .utf8) else {
            SecItemDelete(base as CFDictionary)
            return
        }
        // nur auf diesem Gerät: wandert nicht mit iCloud-/Mac-Backups auf ein anderes iPhone (GitHub-Issue #7)
        let update: [String: Any] = [kSecValueData as String: data,
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(base as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            add.merge(update) { $1 }
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func get(_ key: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: key,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data, let value = String(data: data, encoding: .utf8) else { return nil }
        #if os(iOS)
        migrate(key, value)
        #endif
        return value
    }

    /// Einträge aus älteren Fassungen (ohne „ThisDeviceOnly“) einmal neu schreiben.
    private static func migrate(_ key: String, _ value: String) {
        lock.withLock {
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: key,
                                    kSecReturnAttributes as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
            var out: AnyObject?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
                  let attrs = out as? [String: Any],
                  attrs[kSecAttrAccessible as String] as? String != kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
            else { return }
            setLocked(value, for: key)
        }
    }
}
