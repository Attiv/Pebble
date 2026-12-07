import Foundation
import Security

/// Shared bootstrap used by BOTH the main Pebble iOS App and the
/// `PebbleNotificationService` extension target.
///
/// Uses `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so the 32-byte DEK
/// remains readable when an APNs wakeup arrives while the iPhone is locked.
public enum PebbleMobileShared {
    public static let appGroupId = "group.com.vitta.pebble"
    public static let keychainService = "com.pebble.email"
    public static let keychainAccount = "master-dek"
    // Replace $(AppIdentifierPrefix) with your Apple Team ID prefix if querying outside default access group.
    public static let keychainAccessGroupSuffix = "com.vitta.pebble.shared"

    public static func appGroupDataDir() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupId)
    }

    /// Call early in `application(_:didFinishLaunchingWithOptions:)` BEFORE the engine starts.
    public static func configureEnvironmentForTauri() {
        if let dir = appGroupDataDir() {
            setenv("PEBBLE_APP_GROUP_DIR", dir.path, 1)
        }
        if let dekHex = try? getOrCreateDekHex() {
            setenv("PEBBLE_MOBILE_DEK_HEX", dekHex, 1)
        }
    }

    public static func getOrCreateDekHex(accessGroup: String? = nil) throws -> String {
        if let existing = readDekHex(accessGroup: accessGroup) {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        try storeDekHex(hex, accessGroup: accessGroup)
        return hex
    }

    public static func readDekHex(accessGroup: String? = nil) -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let group = accessGroup {
            query[kSecAttrAccessGroup as String] = group
        }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let hex = String(data: data, encoding: .utf8), hex.count == 64 else {
            return nil
        }
        return hex
    }

    private static func storeDekHex(_ hex: String, accessGroup: String?) throws {
        guard let data = hex.data(using: .utf8) else { return }
        var attrs: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if let group = accessGroup {
            attrs[kSecAttrAccessGroup as String] = group
        }
        let status = SecItemAdd(attrs as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
