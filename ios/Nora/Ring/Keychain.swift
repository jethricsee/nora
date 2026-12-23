import Foundation
import Security

/// The ring's 16-byte auth key is the only credential Nora holds. It lives in the
/// Keychain (this device only, available after first unlock so background syncs
/// work), never in the database or defaults.
enum Keychain {
    private static let service = "com.plyght.nora.ring"
    private static let account = "auth-key"

    static func saveKey(_ hex: String) throws {
        let data = Data(hex.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    static func loadKey() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func deleteKey() {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ] as CFDictionary)
    }

    // MARK: Pending key

    /// A new key is stored here BEFORE it is sent to the ring. The ring never reveals
    /// its key, so losing the link mid-install must not lose the only copy.
    private static let pendingAccount = "auth-key-pending"

    private static var pendingQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: pendingAccount,
        ]
    }

    static func loadPendingKey() -> String? {
        var query = pendingQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8).flatMap(normalize)
    }

    static func makePendingKey() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let random = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard random == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(random)) }
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        SecItemDelete(pendingQuery as CFDictionary)
        var add = pendingQuery
        add[kSecValueData as String] = Data(hex.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return hex
    }

    static func deletePendingKey() { SecItemDelete(pendingQuery as CFDictionary) }

    /// Accepts "00112233…", with or without spaces/colons; returns 32 lowercase hex chars.
    static func normalize(_ input: String) -> String? {
        let hex = input.lowercased().filter { "0123456789abcdef".contains($0) }
        return hex.count == 32 ? hex : nil
    }
}
