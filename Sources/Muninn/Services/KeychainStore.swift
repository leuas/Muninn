import Foundation
import Security

/// Small wrapper around the login keychain for secrets such as the AI API key.
///
/// Muninn is ad-hoc signed, so it uses the classic login keychain (the data-protection keychain needs a signing
/// team). macOS ties access to the app's signature: after installing a new build, the first read asks
/// "Muninn wants to use your confidential information" once; choosing Always Allow stops the prompts.
enum KeychainStore {
    private static let service = "com.muninn.app"

    static func string(forAccount account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// Stores `value`, or deletes the item when `value` is empty. Returns false if the keychain refused.
    @discardableResult
    static func set(_ value: String, forAccount account: String) -> Bool {
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        guard !value.isEmpty else {
            let status = SecItemDelete(match as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }

        let data = Data(value.utf8)
        let updateStatus = SecItemUpdate(match as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else {
            NSLog("Muninn: Keychain update failed (OSStatus %d)", updateStatus)
            return false
        }

        var add = match
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = "Muninn AI API key"
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        if addStatus != errSecSuccess {
            NSLog("Muninn: Keychain add failed (OSStatus %d)", addStatus)
        }
        return addStatus == errSecSuccess
    }
}
