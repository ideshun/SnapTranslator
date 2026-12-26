import Foundation
import Security

/// Keychain 读写：仅存 API Key，失败记录日志不中断流程
public enum KeychainStore {
    private static let service = "com.deshun.snaptranslator"

    @discardableResult
    public static func set(_ value: String, forKey key: String) -> Bool {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        guard !value.isEmpty else {
            SecItemDelete(baseQuery as CFDictionary)
            return true
        }
        let encoded = Data(value.utf8)
        let updateAttributes: [String: Any] = [
            kSecValueData as String: encoded,
        ]
        var status = SecItemUpdate(baseQuery as CFDictionary, updateAttributes as CFDictionary)
        if status == errSecItemNotFound {
            var addAttributes = baseQuery
            addAttributes[kSecValueData as String] = encoded
            status = SecItemAdd(addAttributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            AppLogger.persistence.error("Keychain 写入失败 key=\(key, privacy: .public) status=\(status)")
            return false
        }
        return true
    }

    public static func get(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func delete(_ key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
